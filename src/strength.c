/* stl-strength core (PLAN M12). See strength.h.
 *
 * Element: the cube of side h with eight corners (trilinear shape functions).
 * Stiffness Ke = E * h * K1(nu), where K1 is the unit cube at E = 1 (for a cube,
 * B scales with 1/h and the volume with h^3). K1 is integrated with 2x2x2 Gauss
 * points in a fixed order. Strains and stresses are read at the element centre.
 *
 * Element product, Hadamard form. Let H be the 8-point Walsh-Hadamard matrix
 * (H[m][a] = (-1)^popcount(m & a)) applied to each displacement component. With
 * M = H K H / 64 (K the 24x24 unit stiffness, dofs in corner-major order), the
 * product K u equals H (M (H u)). By the reflection symmetry of the cube, M
 * couples transformed mode (c, m) only to modes (c', m') with m ^ (1<<c) equal
 * to m' ^ (1<<c'): eight independent 3x3 blocks. build_blocks() takes M from the
 * numerical K (K stays the source of truth) and checks that everything outside
 * the blocks is below 1e-12 of the largest entry.
 *
 * Solve: matrix-free preconditioned conjugate gradients (Jacobi). The solid
 * cells are listed once, grouped by z layer, so the product has no division and
 * skips void cells. Threads (pthread, created once per solve) take contiguous
 * blocks of z layers and z node planes. Cell layers of one parity share no
 * nodes, so the even layers run, a barrier, then the odd layers; each layer is
 * done by one thread in index order. Every dot product is one partial sum per z
 * node plane, added in plane order by every thread. So the bits do not depend
 * on the thread count. If a thread cannot be created, the solve runs with fewer. A failing
 * mutex or condition call inside the barrier is reported as an error, but the threads
 * already waiting on it cannot be released: such a failure can hang the solve. These calls
 * do not fail on a live object, so this is a known, unhandled case. */
#include <errno.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "internal.h"
#include "strength.h"

#define NODES_PER_EL 8
#define DOFS_PER_EL 24
#define BLOCKS 8
#define BLOCK_TOL 1e-12

void ss_strength_opts_default(ss_strength_opts *o)
{
    o->threads = 4;
    o->tol = 1e-8;
    o->max_iter = 20000;
    o->mem_max = 0;
    o->layer_dir[0] = 0.0;
    o->layer_dir[1] = 0.0;
    o->layer_dir[2] = 1.0;
    o->progress = 0;
}

/* grid sizes with overflow checks; 0 on success */
static int sizes(const ss_vox *v, size_t *nn, size_t *nc, size_t *sz)
{
    if (v->nx < 1 || v->ny < 1 || v->nz < 1) return -1;
    size_t a = (size_t)v->nx + 1, b = (size_t)v->ny + 1, c = (size_t)v->nz + 1;
    if (a > SIZE_MAX / b) return -1;
    *sz = a * b;
    if (*sz > SIZE_MAX / c) return -1;
    *nn = *sz * c;
    if (*nn > UINT32_MAX) return -1;     /* cell lists hold 32-bit node indices */
    size_t t = (size_t)v->nx * (size_t)v->ny;
    if ((size_t)v->nx > SIZE_MAX / (size_t)v->ny || t > SIZE_MAX / (size_t)v->nz) return -1;
    *nc = t * (size_t)v->nz;
    return 0;
}

size_t ss_strength_bytes(const ss_vox *v)
{
    size_t nn, nc, sz;
    if (!v || sizes(v, &nn, &nc, &sz) != 0) return SIZE_MAX;
    size_t np = (size_t)v->nz + 1;
    /* per node: x r p Ap invd (3 doubles each), cons (3 bytes), wcnt (1 byte);
     * per solid cell (bounded by all cells): cell list (uint32), vm, s1, sn;
     * per node plane: layer offsets and three partial-sum arrays; per thread: its state */
    return nn * (15 * sizeof(double) + 4)
         + nc * (sizeof(uint32_t) + 3 * sizeof(double))
         + np * (sizeof(size_t) + 3 * sizeof(double))
         + (size_t)SS_MAX_THREADS * 128;
}

/* K1: the unit cube at E = 1, nu given. Voigt order xx yy zz yz xz xy (engineering shear). */
static void unit_stiffness(double nu, double K[DOFS_PER_EL][DOFS_PER_EL])
{
    double lam = nu / ((1.0 + nu) * (1.0 - 2.0 * nu));
    double mu = 1.0 / (2.0 * (1.0 + nu));
    double D[6][6];
    memset(D, 0, sizeof D);
    for (int i = 0; i < 3; i++)
        for (int j = 0; j < 3; j++)
            D[i][j] = (i == j) ? lam + 2.0 * mu : lam;
    D[3][3] = D[4][4] = D[5][5] = mu;

    memset(K, 0, sizeof(double) * DOFS_PER_EL * DOFS_PER_EL);
    const double g = 1.0 / sqrt(3.0);
    const double gp[2] = { -g, g };
    for (int qa = 0; qa < 2; qa++)
    for (int qb = 0; qb < 2; qb++)
    for (int qc = 0; qc < 2; qc++) {
        double xi = gp[qa], eta = gp[qb], zeta = gp[qc];
        double B[6][DOFS_PER_EL];
        memset(B, 0, sizeof B);
        for (int a = 0; a < NODES_PER_EL; a++) {
            double si = (a & 1) ? 1.0 : -1.0, sj = (a & 2) ? 1.0 : -1.0, sk = (a & 4) ? 1.0 : -1.0;
            /* shape derivatives on the unit cube (h = 1: d/dx = 2 d/dxi) */
            double dxi = si / 8.0 * (1 + sj * eta) * (1 + sk * zeta);
            double deta = sj / 8.0 * (1 + si * xi) * (1 + sk * zeta);
            double dzeta = sk / 8.0 * (1 + si * xi) * (1 + sj * eta);
            double Nx = 2.0 * dxi, Ny = 2.0 * deta, Nz = 2.0 * dzeta;
            int c = 3 * a;
            B[0][c] = Nx;
            B[1][c + 1] = Ny;
            B[2][c + 2] = Nz;
            B[3][c + 1] = Nz; B[3][c + 2] = Ny;
            B[4][c]     = Nz; B[4][c + 2] = Nx;
            B[5][c]     = Ny; B[5][c + 1] = Nx;
        }
        double w = 0.125; /* detJ = (1/2)^3, weight 1 per Gauss point */
        for (int p = 0; p < DOFS_PER_EL; p++) {
            double DB[6][DOFS_PER_EL];
            for (int r = 0; r < 6; r++)
                for (int q = 0; q < DOFS_PER_EL; q++) {
                    double s = 0.0;
                    for (int t = 0; t < 6; t++) s += D[r][t] * B[t][q];
                    DB[r][q] = s;
                }
            for (int q = 0; q < DOFS_PER_EL; q++) {
                double s = 0.0;
                for (int r = 0; r < 6; r++) s += B[r][p] * DB[r][q];
                K[p][q] += w * s;
            }
        }
    }
}

/* in-place unnormalised Walsh-Hadamard transform of 8 values, natural order:
 * out[m] = sum_a (-1)^popcount(m & a) in[a] */
static void wht8(double *f)
{
    for (int h = 1; h < 8; h <<= 1)
        for (int i = 0; i < 8; i += 2 * h)
            for (int j = i; j < i + h; j++) {
                double a = f[j], b = f[j + h];
                f[j] = a + b;
                f[j + h] = a - b;
            }
}

/* transformed index of (component c, mode m) is 3m + c; block s holds the modes
 * m_c = s ^ (1<<c), so its three indices are 3(s^(1<<c)) + c */
static void block_ids(int s, int id[3])
{
    id[0] = 3 * (s ^ 1) + 0;
    id[1] = 3 * (s ^ 2) + 1;
    id[2] = 3 * (s ^ 4) + 2;
}

static int in_block(int t, int t2)
{
    return ((t / 3) ^ (1 << (t % 3))) == ((t2 / 3) ^ (1 << (t2 % 3)));
}

/* Bs[s][3c + c'] = scale * M[id_s[c]][id_s[c']], M = H K H / 64. 0, or -1 if the blocks do not hold. */
static int build_blocks(const double K[DOFS_PER_EL][DOFS_PER_EL], double scale, double Bs[BLOCKS][9], char *err)
{
    double H[DOFS_PER_EL][DOFS_PER_EL], KH[DOFS_PER_EL][DOFS_PER_EL], M[DOFS_PER_EL][DOFS_PER_EL];
    for (int t = 0; t < DOFS_PER_EL; t++)
        for (int p = 0; p < DOFS_PER_EL; p++) {
            int ct = t % 3, cp = p % 3, m = t / 3, a = p / 3;
            int v = m & a;
            v ^= v >> 2;
            v ^= v >> 1;
            H[t][p] = (ct == cp) ? ((v & 1) ? -1.0 : 1.0) : 0.0;
        }
    for (int t = 0; t < DOFS_PER_EL; t++)
        for (int q = 0; q < DOFS_PER_EL; q++) {
            double s = 0.0;
            for (int p = 0; p < DOFS_PER_EL; p++) s += H[t][p] * K[p][q];
            KH[t][q] = s;
        }
    double maxall = 0.0, maxout = 0.0;
    for (int t = 0; t < DOFS_PER_EL; t++)
        for (int t2 = 0; t2 < DOFS_PER_EL; t2++) {
            double s = 0.0;
            for (int q = 0; q < DOFS_PER_EL; q++) s += KH[t][q] * H[q][t2];
            M[t][t2] = s / 64.0;
            double aa = fabs(M[t][t2]);
            if (aa > maxall) maxall = aa;
            if (!in_block(t, t2) && aa > maxout) maxout = aa;
        }
    if (!(maxout <= BLOCK_TOL * maxall)) {
        snprintf(err, SS_ERRLEN, "element: the Hadamard blocks do not hold (%g outside against %g)", maxout, maxall);
        return -1;
    }
    for (int s = 0; s < BLOCKS; s++) {
        int id[3];
        block_ids(s, id);
        for (int c = 0; c < 3; c++)
            for (int c2 = 0; c2 < 3; c2++) Bs[s][3 * c + c2] = scale * M[id[c]][id[c2]];
    }
    return 0;
}

/* ye = K ue (with the scale in Bs): forward transform, eight 3x3 blocks, backward transform */
static void elem_product(const double Bs[BLOCKS][9], const double ue[DOFS_PER_EL], double ye[DOFS_PER_EL])
{
    double uh[DOFS_PER_EL], yh[DOFS_PER_EL];
    for (int c = 0; c < 3; c++) {
        double f[8];
        for (int a = 0; a < 8; a++) f[a] = ue[3 * a + c];
        wht8(f);
        for (int m = 0; m < 8; m++) uh[3 * m + c] = f[m];
    }
    for (int s = 0; s < BLOCKS; s++) {
        int id[3];
        block_ids(s, id);
        const double *B = Bs[s];
        double i0 = uh[id[0]], i1 = uh[id[1]], i2 = uh[id[2]];
        yh[id[0]] = B[0] * i0 + B[1] * i1 + B[2] * i2;
        yh[id[1]] = B[3] * i0 + B[4] * i1 + B[5] * i2;
        yh[id[2]] = B[6] * i0 + B[7] * i1 + B[8] * i2;
    }
    for (int c = 0; c < 3; c++) {
        double f[8];
        for (int m = 0; m < 8; m++) f[m] = yh[3 * m + c];
        wht8(f);
        for (int a = 0; a < 8; a++) ye[3 * a + c] = f[a];
    }
}

int ss_strength_test_elem(double nu, const double u[DOFS_PER_EL], double yf[DOFS_PER_EL],
                          double yd[DOFS_PER_EL], char *err)
{
    if (!(nu >= 0.0) || !(nu < 0.5)) {
        snprintf(err, SS_ERRLEN, "element: nu must be 0 <= nu < 0.5");
        return -1;
    }
    double K[DOFS_PER_EL][DOFS_PER_EL], Bs[BLOCKS][9];
    unit_stiffness(nu, K);
    if (build_blocks(K, 1.0, Bs, err) != 0) return -1;
    elem_product(Bs, u, yf);
    for (int p = 0; p < DOFS_PER_EL; p++) {
        double s = 0.0;
        for (int q = 0; q < DOFS_PER_EL; q++) s += K[p][q] * u[q];
        yd[p] = s;
    }
    return 0;
}

/* largest principal stress of the symmetric tensor (closed form, fixed order) */
static double max_principal(double sxx, double syy, double szz, double txy, double txz, double tyz)
{
    double p1 = txy * txy + txz * txz + tyz * tyz;
    if (p1 == 0.0) {
        double m = sxx;
        if (syy > m) m = syy;
        if (szz > m) m = szz;
        return m;
    }
    double q = (sxx + syy + szz) / 3.0;
    double d1 = sxx - q, d2 = syy - q, d3 = szz - q;
    double p2 = d1 * d1 + d2 * d2 + d3 * d3 + 2.0 * p1;
    double p = sqrt(p2 / 6.0);
    /* B = (A - qI) / p; r = det(B) / 2 */
    double b11 = d1 / p, b22 = d2 / p, b33 = d3 / p;
    double b12 = txy / p, b13 = txz / p, b23 = tyz / p;
    double det = b11 * (b22 * b33 - b23 * b23) - b12 * (b12 * b33 - b23 * b13) + b13 * (b12 * b23 - b22 * b13);
    double r = det / 2.0;
    if (r < -1.0) r = -1.0;
    if (r > 1.0) r = 1.0;
    double phi = acos(r) / 3.0;
    return q + 2.0 * p * cos(phi);
}

static double von_mises(double sxx, double syy, double szz, double txy, double txz, double tyz)
{
    double a = (sxx - syy) * (sxx - syy) + (syy - szz) * (syy - szz) + (szz - sxx) * (szz - sxx);
    double v = 0.5 * a + 3.0 * (txy * txy + txz * txz + tyz * tyz);
    return sqrt(v);
}

/* node index of corner a of cell (x, y, z) */
static size_t corner_node(const ss_vox *v, int x, int y, int z, int a)
{
    int i = x + (a & 1), j = y + ((a >> 1) & 1), k = z + ((a >> 2) & 1);
    return (size_t)i + (size_t)(v->nx + 1) * ((size_t)j + (size_t)(v->ny + 1) * (size_t)k);
}

static void cell_xyz(const ss_vox *v, size_t c, int *x, int *y, int *z)
{
    *x = (int)(c % (size_t)v->nx);
    *y = (int)((c / (size_t)v->nx) % (size_t)v->ny);
    *z = (int)(c / ((size_t)v->nx * (size_t)v->ny));
}

/* ---- threads: a barrier with a start gate, all built on one mutex and condition ---- */

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int n;              /* threads taking part */
    int waiting;
    unsigned long gen;
    int go;             /* workers may start */
} bar_t;

static int bar_wait(bar_t *b)
{
    if (pthread_mutex_lock(&b->mu) != 0) return -1;
    int rc = 0;
    unsigned long g = b->gen;
    if (++b->waiting == b->n) {
        b->waiting = 0;
        b->gen++;
        if (pthread_cond_broadcast(&b->cv) != 0) rc = -1;
    } else {
        while (g == b->gen)
            if (pthread_cond_wait(&b->cv, &b->mu) != 0) { rc = -1; break; }
    }
    if (pthread_mutex_unlock(&b->mu) != 0) rc = -1;
    return rc;
}

static int bar_open(bar_t *b)
{
    if (pthread_mutex_lock(&b->mu) != 0) return -1;
    b->go = 1;
    int rc = pthread_cond_broadcast(&b->cv) != 0 ? -1 : 0;
    if (pthread_mutex_unlock(&b->mu) != 0) rc = -1;
    return rc;
}

static int bar_go_wait(bar_t *b)
{
    if (pthread_mutex_lock(&b->mu) != 0) return -1;
    int rc = 0;
    while (!b->go)
        if (pthread_cond_wait(&b->cv, &b->mu) != 0) { rc = -1; break; }
    if (pthread_mutex_unlock(&b->mu) != 0) rc = -1;
    return rc;
}

/* ---- the solver state, sized once ---- */

typedef struct shared shared_t;

typedef struct {
    shared_t *sh;
    int tid;
    int rc;             /* 0, or -1 when a barrier failed */
    int code;           /* 1 converged, 2 no convergence, 3 breakdown (same in every thread) */
    int it;
    double rel;
    double pap;
    double umax, vmmax, s1max, snmax;
    size_t pvm, ps1, psn;       /* cell of each maximum in this thread's layers (SIZE_MAX if none) */
    pthread_t th;
} wk_t;

struct shared {
    const ss_vox *v;
    size_t nn, sz, np;          /* nodes, nodes per z plane, z node planes (= nz + 1) */
    uint32_t *cells;            /* first node of each solid cell, grouped by z layer */
    size_t *lstart;             /* np entries: cells of layer z are cells[lstart[z] .. lstart[z+1]) */
    size_t off[NODES_PER_EL];   /* corner offsets from the first node of a cell */
    double Bs[BLOCKS][9];
    double D1[6][6];            /* stress from strain, per unit E */
    double E;
    uint8_t *cons;              /* per dof: 1 = fixed (or in no solid cell) */
    uint8_t *wcnt;              /* per node: solid cells touching it */
    double *invd;               /* per dof: 1 / diagonal (1 for fixed dofs) */
    double *x, *r, *p, *Ap;     /* x is the answer */
    double *pa, *pb, *pc;       /* per node plane: p.Ap, r.r, r.z partial sums */
    double *vm, *s1, *sn;
    double dir[3];              /* unit layer direction */
    int progress;
    double bnorm, rz0, tol;
    int max_iter;
    int nth;
    bar_t bar;
};

#define BAR() do { if (bar_wait(&sh->bar) != 0) return -1; } while (0)

static double plane_sum(const double *part, size_t np)
{
    double s = 0.0;
    for (size_t k = 0; k < np; k++) s += part[k];
    return s;
}

/* Ap = 0 on node planes [k0, k1) */
static void k_zero(shared_t *sh, size_t k0, size_t k1)
{
    size_t d0 = 3 * sh->sz * k0, d1 = 3 * sh->sz * k1;
    memset(sh->Ap + d0, 0, sizeof(double) * (d1 - d0));
}

/* Ap += K p for the solid cells of the z layers [z0, z1) with parity `parity` */
static void k_apply(shared_t *sh, size_t z0, size_t z1, size_t parity)
{
    for (size_t z = z0; z < z1; z++) {
        if ((z & 1) != parity) continue;
        for (size_t i = sh->lstart[z]; i < sh->lstart[z + 1]; i++) {
            size_t n0 = sh->cells[i];
            size_t nd[NODES_PER_EL];
            double ue[DOFS_PER_EL], ye[DOFS_PER_EL];
            for (int a = 0; a < NODES_PER_EL; a++) {
                nd[a] = n0 + sh->off[a];
                for (int k = 0; k < 3; k++) ue[3 * a + k] = sh->p[3 * nd[a] + k];
            }
            elem_product(sh->Bs, ue, ye);
            for (int a = 0; a < NODES_PER_EL; a++)
                for (int k = 0; k < 3; k++) sh->Ap[3 * nd[a] + k] += ye[3 * a + k];
        }
    }
}

/* fixed dofs of Ap set to 0; pa[k] = p.Ap over plane k */
static void k_pap(shared_t *sh, size_t k0, size_t k1)
{
    size_t per = 3 * sh->sz;
    for (size_t k = k0; k < k1; k++) {
        double s = 0.0;
        for (size_t d = k * per; d < (k + 1) * per; d++) {
            if (sh->cons[d]) sh->Ap[d] = 0.0;
            s += sh->p[d] * sh->Ap[d];
        }
        sh->pa[k] = s;
    }
}

/* x += alpha p; r -= alpha Ap; pb[k] = r.r and pc[k] = r.z (z = invd r) over plane k */
static void k_update(shared_t *sh, size_t k0, size_t k1, double alpha)
{
    size_t per = 3 * sh->sz;
    for (size_t k = k0; k < k1; k++) {
        double sb = 0.0, sc = 0.0;
        for (size_t d = k * per; d < (k + 1) * per; d++) {
            sh->x[d] += alpha * sh->p[d];
            sh->r[d] -= alpha * sh->Ap[d];
            double z = sh->r[d] * sh->invd[d];
            sb += sh->r[d] * sh->r[d];
            sc += sh->r[d] * z;
        }
        sh->pb[k] = sb;
        sh->pc[k] = sc;
    }
}

/* p = invd r + beta p */
static void k_precond(shared_t *sh, size_t k0, size_t k1, double beta)
{
    size_t per = 3 * sh->sz;
    for (size_t d = k0 * per; d < k1 * per; d++) sh->p[d] = sh->r[d] * sh->invd[d] + beta * sh->p[d];
}

/* start: p = z = invd r; pa[k] = r.r, pc[k] = r.z over plane k */
static void k_init(shared_t *sh, size_t k0, size_t k1)
{
    size_t per = 3 * sh->sz;
    for (size_t k = k0; k < k1; k++) {
        double sa = 0.0, sc = 0.0;
        for (size_t d = k * per; d < (k + 1) * per; d++) {
            double z = sh->r[d] * sh->invd[d];
            sh->p[d] = z;
            sa += sh->r[d] * sh->r[d];
            sc += sh->r[d] * z;
        }
        sh->pa[k] = sa;
        sh->pc[k] = sc;
    }
}

/* stresses at the element centres of the cells in layers [z0, z1); umax over planes [k0, k1) */
static void stress_range(shared_t *sh, wk_t *w, size_t z0, size_t z1, size_t k0, size_t k1)
{
    const ss_vox *v = sh->v;
    size_t per = (size_t)v->nx * (size_t)v->ny;
    double vmmax = 0.0, s1max = 0.0, snmax = 0.0, umax = 0.0;
    size_t pvm = SIZE_MAX, ps1 = SIZE_MAX, psn = SIZE_MAX;
    for (size_t z = z0; z < z1; z++)
    for (size_t c = z * per; c < (z + 1) * per; c++) {
        if (!v->solid[c]) continue;
        int cx, cy, cz;
        cell_xyz(v, c, &cx, &cy, &cz);
        double ue[DOFS_PER_EL];
        for (int a = 0; a < NODES_PER_EL; a++) {
            size_t n = corner_node(v, cx, cy, cz, a);
            for (int k = 0; k < 3; k++) ue[3 * a + k] = sh->x[3 * n + k];
        }
        /* strain at the centre (xi = eta = zeta = 0): dN/dx = s/(4h) */
        double eps[6] = { 0, 0, 0, 0, 0, 0 };
        for (int a = 0; a < NODES_PER_EL; a++) {
            double si = (a & 1) ? 1.0 : -1.0, sj = (a & 2) ? 1.0 : -1.0, sk = (a & 4) ? 1.0 : -1.0;
            double Nx = si / (4.0 * v->h), Ny = sj / (4.0 * v->h), Nz = sk / (4.0 * v->h);
            double ux = ue[3 * a], uy = ue[3 * a + 1], uz = ue[3 * a + 2];
            eps[0] += Nx * ux;
            eps[1] += Ny * uy;
            eps[2] += Nz * uz;
            eps[3] += Nz * uy + Ny * uz;
            eps[4] += Nz * ux + Nx * uz;
            eps[5] += Ny * ux + Nx * uy;
        }
        double sig[6];
        for (int i = 0; i < 6; i++) {
            double t = 0.0;
            for (int j = 0; j < 6; j++) t += sh->D1[i][j] * eps[j];
            sig[i] = sh->E * t;
        }
        sh->vm[c] = von_mises(sig[0], sig[1], sig[2], sig[5], sig[4], sig[3]);
        sh->s1[c] = max_principal(sig[0], sig[1], sig[2], sig[5], sig[4], sig[3]);
        /* normal stress along the unit layer direction d: d.sigma.d */
        const double *d = sh->dir;
        sh->sn[c] = d[0] * d[0] * sig[0] + d[1] * d[1] * sig[1] + d[2] * d[2] * sig[2]
                  + 2.0 * (d[0] * d[1] * sig[5] + d[0] * d[2] * sig[4] + d[1] * d[2] * sig[3]);
        /* the first solid cell of the range starts each maximum; later cells need a strict excess,
         * so the lowest index wins ties (the ranges are visited in index order) */
        if (pvm == SIZE_MAX || sh->vm[c] > vmmax) { vmmax = sh->vm[c]; pvm = c; }
        if (ps1 == SIZE_MAX || sh->s1[c] > s1max) { s1max = sh->s1[c]; ps1 = c; }
        if (psn == SIZE_MAX || sh->sn[c] > snmax) { snmax = sh->sn[c]; psn = c; }
    }
    size_t per_n = 3 * sh->sz;
    for (size_t k = k0; k < k1; k++)
        for (size_t d = k * per_n; d < (k + 1) * per_n; d += 3) {
            double q = sqrt(sh->x[d] * sh->x[d] + sh->x[d + 1] * sh->x[d + 1] + sh->x[d + 2] * sh->x[d + 2]);
            if (q > umax) umax = q;
        }
    w->vmmax = vmmax;
    w->s1max = s1max;
    w->snmax = snmax;
    w->pvm = pvm;
    w->ps1 = ps1;
    w->psn = psn;
    w->umax = umax;
}

/* the CG loop for one thread; every thread runs it and takes the same decisions */
static int run_cg(shared_t *sh, wk_t *w)
{
    size_t np = sh->np, nz = np - 1, nth = (size_t)sh->nth, t = (size_t)w->tid;
    size_t k0 = t * np / nth, k1 = (t + 1) * np / nth;
    size_t z0 = t * nz / nth, z1 = (t + 1) * nz / nth;
    double rz = sh->rz0;
    int it = 0, code = 0;
    double rel = 1.0;
    for (;;) {
        if (it >= sh->max_iter) { code = 2; break; }
        k_zero(sh, k0, k1);                    BAR();
        k_apply(sh, z0, z1, 0);                BAR();
        k_apply(sh, z0, z1, 1);                BAR();
        k_pap(sh, k0, k1);                     BAR();
        double pAp = plane_sum(sh->pa, np);
        w->pap = pAp;
        if (!(pAp > 0.0)) { code = 3; break; }
        double alpha = rz / pAp;
        k_update(sh, k0, k1, alpha);           BAR();
        it++;
        rel = sqrt(plane_sum(sh->pb, np)) / sh->bnorm;
        if (sh->progress && w->tid == 0 && it % 200 == 0)
            fprintf(stderr, "progress: solve, iteration %d, residual %.3e\n", it, rel);
        if (rel <= sh->tol) { code = 1; break; }
        double rzn = plane_sum(sh->pc, np);
        double beta = rzn / rz;
        rz = rzn;
        k_precond(sh, k0, k1, beta);           /* read by the next zero + barrier */
    }
    w->code = code;
    w->it = it;
    w->rel = rel;
    if (code == 1) stress_range(sh, w, z0, z1, k0, k1);
    return 0;
}

static void *worker(void *arg)
{
    wk_t *w = arg;
    if (bar_go_wait(&w->sh->bar) != 0) { w->rc = -1; return NULL; }
    w->rc = run_cg(w->sh, w);
    return NULL;
}

static int box_ok(const ss_vox *v, const ss_box *b, char *err, const char *what)
{
    int n[3] = { v->nx, v->ny, v->nz };
    for (int k = 0; k < 3; k++) {
        if (b->lo[k] < 0 || b->hi[k] > n[k] || b->lo[k] > b->hi[k]) {
            snprintf(err, SS_ERRLEN, "%s box: node range %d..%d on axis %d is outside 0..%d",
                     what, b->lo[k], b->hi[k], k, n[k]);
            return -1;
        }
    }
    return 0;
}

static int opts_ok(const ss_strength_opts *o, char *err)
{
    if (o->threads < 1 || o->threads > SS_MAX_THREADS) {
        snprintf(err, SS_ERRLEN, "threads: %d is outside 1..%d", o->threads, SS_MAX_THREADS);
        return 0;
    }
    if (!(o->tol > 0.0) || !(o->tol <= 1e-2)) {
        snprintf(err, SS_ERRLEN, "tol: %g is outside (0, 1e-2]", o->tol);
        return 0;
    }
    if (o->max_iter < 1) {
        snprintf(err, SS_ERRLEN, "max_iter: %d must be at least 1", o->max_iter);
        return 0;
    }
    const double *d = o->layer_dir;
    double L2 = d[0] * d[0] + d[1] * d[1] + d[2] * d[2];
    if (!isfinite(d[0]) || !isfinite(d[1]) || !isfinite(d[2]) || !(L2 > 0.0) || !isfinite(L2)) {
        snprintf(err, SS_ERRLEN, "layer_dir: (%g, %g, %g) must be a finite, non-zero vector", d[0], d[1], d[2]);
        return 0;
    }
    return 1;
}

static void release(shared_t *sh, wk_t *wk, int keep)
{
    free(wk);
    free(sh->cells);
    free(sh->lstart);
    free(sh->cons);
    free(sh->wcnt);
    free(sh->invd);
    free(sh->r);
    free(sh->p);
    free(sh->Ap);
    free(sh->pa);
    free(sh->pb);
    free(sh->pc);
    if (!keep) {
        free(sh->x);
        free(sh->vm);
        free(sh->s1);
        free(sh->sn);
    }
}

int ss_strength_solve(const ss_vox *v, const ss_material *m,
                      const ss_box *fix, size_t nfix,
                      const ss_box *load, size_t nload,
                      const ss_strength_opts *opts, ss_strength_result *out, char *err)
{
    if (!v || !m || !out || !err) return -1;
    memset(out, 0, sizeof *out);
    ss_strength_opts def;
    ss_strength_opts_default(&def);
    const ss_strength_opts *o = opts ? opts : &def;
    if (!opts_ok(o, err)) return -1;
    if (v->nx < 1 || v->ny < 1 || v->nz < 1 || !(v->h > 0.0) || !isfinite(v->h) || !v->solid) {
        snprintf(err, SS_ERRLEN, "grid: sizes must be at least 1 and the cell size above 0");
        return -1;
    }
    if (!(m->E > 0.0) || !isfinite(m->E) || !(m->nu >= 0.0) || !(m->nu < 0.5)) {
        snprintf(err, SS_ERRLEN, "material: E must be above 0 and 0 <= nu < 0.5");
        return -1;
    }
    size_t nn, nc, sz;
    if (sizes(v, &nn, &nc, &sz) != 0) {
        snprintf(err, SS_ERRLEN, "grid: too large (nodes must stay below 2^32)");
        return -1;
    }
    size_t mem = ss_strength_bytes(v);
    if (o->mem_max && mem > o->mem_max) {
        snprintf(err, SS_ERRLEN, "grid needs about %zu MB, over the memory cap of %zu MB (coarser cells or a smaller box)",
                 mem >> 20, o->mem_max >> 20);
        return -1;
    }
    size_t nc_solid = 0;
    for (size_t c = 0; c < nc; c++) if (v->solid[c]) nc_solid++;
    if (!nc_solid) {
        snprintf(err, SS_ERRLEN, "no solid cell in the grid");
        return -1;
    }

    shared_t sh;
    memset(&sh, 0, sizeof sh);
    sh.v = v;
    sh.nn = nn;
    sh.sz = sz;
    sh.np = (size_t)v->nz + 1;
    sh.E = m->E;
    sh.tol = o->tol;
    sh.max_iter = o->max_iter;
    sh.progress = o->progress != 0;
    {
        double L = sqrt(o->layer_dir[0] * o->layer_dir[0] + o->layer_dir[1] * o->layer_dir[1]
                        + o->layer_dir[2] * o->layer_dir[2]);
        for (int k = 0; k < 3; k++) sh.dir[k] = o->layer_dir[k] / L;
    }

    double K[DOFS_PER_EL][DOFS_PER_EL];
    unit_stiffness(m->nu, K);
    double scale = m->E * v->h;
    if (build_blocks(K, scale, sh.Bs, err) != 0) return -1;
    {
        double lam = m->nu / ((1.0 + m->nu) * (1.0 - 2.0 * m->nu));
        double mu = 1.0 / (2.0 * (1.0 + m->nu));
        memset(sh.D1, 0, sizeof sh.D1);
        for (int i = 0; i < 3; i++)
            for (int j = 0; j < 3; j++) sh.D1[i][j] = (i == j) ? lam + 2.0 * mu : lam;
        sh.D1[3][3] = sh.D1[4][4] = sh.D1[5][5] = mu;
    }
    size_t ny1 = (size_t)v->ny + 1;
    sh.off[0] = 0;
    for (int a = 1; a < NODES_PER_EL; a++)
        sh.off[a] = (size_t)(a & 1) + (size_t)((a >> 1) & 1) * (size_t)(v->nx + 1) + (size_t)((a >> 2) & 1) * sz;

    wk_t *wk = NULL;
    int threads = o->threads;
    sh.cons = calloc(3 * nn, 1);
    sh.wcnt = calloc(nn, 1);
    sh.invd = calloc(3 * nn, sizeof(double));
    sh.x = calloc(3 * nn, sizeof(double));
    sh.r = calloc(3 * nn, sizeof(double));
    sh.p = calloc(3 * nn, sizeof(double));
    sh.Ap = calloc(3 * nn, sizeof(double));
    sh.cells = calloc(nc_solid, sizeof(uint32_t));
    sh.lstart = calloc(sh.np, sizeof(size_t));
    sh.vm = calloc(nc, sizeof(double));
    sh.s1 = calloc(nc, sizeof(double));
    sh.sn = calloc(nc, sizeof(double));
    sh.pa = calloc(sh.np, sizeof(double));
    sh.pb = calloc(sh.np, sizeof(double));
    sh.pc = calloc(sh.np, sizeof(double));
    wk = calloc((size_t)threads, sizeof *wk);
    if (!sh.cons || !sh.wcnt || !sh.invd || !sh.x || !sh.r || !sh.p || !sh.Ap || !sh.cells || !sh.lstart ||
        !sh.vm || !sh.s1 || !sh.sn || !sh.pa || !sh.pb || !sh.pc || !wk) {
        snprintf(err, SS_ERRLEN, "out of memory for %zu nodes", nn);
        release(&sh, wk, 0);
        return -1;
    }

    /* solid cells in z order: first node, tributary counts, the diagonal */
    size_t lcount = 0;
    int nx = v->nx, ny = v->ny, nz = v->nz;
    for (int z = 0; z < nz; z++) {
        sh.lstart[z] = lcount;
        for (int y = 0; y < ny; y++)
        for (int x = 0; x < nx; x++) {
            size_t c = (size_t)x + (size_t)nx * ((size_t)y + (size_t)ny * (size_t)z);
            if (!v->solid[c]) continue;
            size_t n0 = (size_t)x + (size_t)(nx + 1) * ((size_t)y + ny1 * (size_t)z);
            sh.cells[lcount++] = (uint32_t)n0;
            for (int a = 0; a < NODES_PER_EL; a++) {
                size_t n = n0 + sh.off[a];
                sh.wcnt[n]++;
                for (int k = 0; k < 3; k++) sh.invd[3 * n + k] += scale * K[3 * a + k][3 * a + k];
            }
        }
    }
    sh.lstart[nz] = lcount;

    /* constraints: fixed boxes, plus every dof of a node no solid cell uses */
    size_t nfixed_nodes = 0;
    for (size_t i = 0; i < nfix; i++) {
        if (box_ok(v, &fix[i], err, "fix") != 0) goto fail;
        if (fix[i].dofs < 1 || fix[i].dofs > 7) {
            snprintf(err, SS_ERRLEN, "fix box %zu: dofs must be 1..7 (bit 0 x, bit 1 y, bit 2 z)", i);
            goto fail;
        }
        for (int zz = fix[i].lo[2]; zz <= fix[i].hi[2]; zz++)
        for (int yy = fix[i].lo[1]; yy <= fix[i].hi[1]; yy++)
        for (int xx = fix[i].lo[0]; xx <= fix[i].hi[0]; xx++) {
            size_t n = (size_t)xx + (size_t)(nx + 1) * ((size_t)yy + ny1 * (size_t)zz);
            if (!sh.wcnt[n]) continue;
            nfixed_nodes++;
            for (int k = 0; k < 3; k++) if (fix[i].dofs & (1 << k)) sh.cons[3 * n + k] = 1;
        }
    }
    if (!nfixed_nodes) {
        snprintf(err, SS_ERRLEN, "nothing is fixed: a fix box must touch the solid");
        goto fail;
    }
    for (size_t n = 0; n < nn; n++)
        if (!sh.wcnt[n]) for (int k = 0; k < 3; k++) sh.cons[3 * n + k] = 1;

    /* loads: each box's total force, split by tributary weight over its solid nodes */
    double *b = sh.r;   /* the right-hand side starts in r (x = 0) */
    for (size_t i = 0; i < nload; i++) {
        if (box_ok(v, &load[i], err, "load") != 0) goto fail;
        for (int k = 0; k < 3; k++)
            if (!isfinite(load[i].f[k])) { snprintf(err, SS_ERRLEN, "load box %zu: force is not finite", i); goto fail; }
        double W = 0.0;
        for (int zz = load[i].lo[2]; zz <= load[i].hi[2]; zz++)
        for (int yy = load[i].lo[1]; yy <= load[i].hi[1]; yy++)
        for (int xx = load[i].lo[0]; xx <= load[i].hi[0]; xx++) {
            size_t n = (size_t)xx + (size_t)(nx + 1) * ((size_t)yy + ny1 * (size_t)zz);
            W += (double)sh.wcnt[n];
        }
        if (!(W > 0.0)) {
            snprintf(err, SS_ERRLEN, "load box %zu touches no solid", i);
            goto fail;
        }
        for (int zz = load[i].lo[2]; zz <= load[i].hi[2]; zz++)
        for (int yy = load[i].lo[1]; yy <= load[i].hi[1]; yy++)
        for (int xx = load[i].lo[0]; xx <= load[i].hi[0]; xx++) {
            size_t n = (size_t)xx + (size_t)(nx + 1) * ((size_t)yy + ny1 * (size_t)zz);
            if (!sh.wcnt[n]) continue;
            for (int k = 0; k < 3; k++) b[3 * n + k] += load[i].f[k] * (double)sh.wcnt[n] / W;
        }
    }
    for (size_t d = 0; d < 3 * nn; d++) if (sh.cons[d]) b[d] = 0.0;
    for (size_t k = 0; k < sh.np; k++) {
        double s = 0.0;
        for (size_t d = 3 * sz * k; d < 3 * sz * (k + 1); d++) s += b[d] * b[d];
        sh.pa[k] = s;
    }
    sh.bnorm = sqrt(plane_sum(sh.pa, sh.np));
    if (!(sh.bnorm > 0.0)) {
        snprintf(err, SS_ERRLEN, "no load: the load boxes give zero force");
        goto fail;
    }

    /* Jacobi: the inverse diagonal; fixed dofs get 1 */
    for (size_t d = 0; d < 3 * nn; d++) {
        if (sh.cons[d]) { sh.invd[d] = 1.0; continue; }
        if (!(sh.invd[d] > 0.0)) { snprintf(err, SS_ERRLEN, "singular stiffness at dof %zu", d); goto fail; }
        sh.invd[d] = 1.0 / sh.invd[d];
    }
    k_init(&sh, 0, sh.np);
    sh.rz0 = plane_sum(sh.pc, sh.np);

    /* threads: create them once; a failed create leaves fewer, with the same numbers */
    if (pthread_mutex_init(&sh.bar.mu, NULL) != 0) { snprintf(err, SS_ERRLEN, "mutex init failed"); goto fail; }
    if (pthread_cond_init(&sh.bar.cv, NULL) != 0) {
        pthread_mutex_destroy(&sh.bar.mu);
        snprintf(err, SS_ERRLEN, "condition init failed");
        goto fail;
    }
    sh.bar.n = 1; sh.bar.waiting = 0; sh.bar.gen = 0; sh.bar.go = 0;
    int started = 0;
    for (int t = 1; t < threads; t++) {
        wk[t].sh = &sh;
        wk[t].tid = t;
        if (pthread_create(&wk[t].th, NULL, worker, &wk[t]) != 0) break;
        started = t;
    }
    sh.nth = started + 1;
    sh.bar.n = sh.nth;
    wk[0].sh = &sh;
    wk[0].tid = 0;
    int gate_bad = bar_open(&sh.bar) != 0;

    int run_bad = 0;
    if (!gate_bad) run_bad = run_cg(&sh, &wk[0]) != 0;
    int join_bad = 0;
    for (int t = 1; t <= started; t++) {
        if (pthread_join(wk[t].th, NULL) != 0) join_bad = 1;
        if (wk[t].rc != 0) run_bad = 1;
    }
    if (pthread_cond_destroy(&sh.bar.cv) != 0) join_bad = 1;
    if (pthread_mutex_destroy(&sh.bar.mu) != 0) join_bad = 1;
    if (gate_bad || run_bad || join_bad) {
        snprintf(err, SS_ERRLEN, "thread failure in the solve (barrier, start or join)");
        goto fail;
    }
    if (wk[0].code == 2) {
        snprintf(err, SS_ERRLEN, "no convergence after %d iterations (relative residual %g)", wk[0].it, wk[0].rel);
        goto fail;
    }
    if (wk[0].code == 3) {
        snprintf(err, SS_ERRLEN, "the stiffness is not positive (pAp %g)", wk[0].pap);
        goto fail;
    }
    /* maxima in thread order: the ranges ascend in cell index, so a strict excess keeps the lowest index */
    double umax = 0.0, vmmax = 0.0, s1max = 0.0, snmax = 0.0;
    size_t pvm = SIZE_MAX, ps1 = SIZE_MAX, psn = SIZE_MAX;
    for (int t = 0; t < sh.nth; t++) {
        if (wk[t].umax > umax) umax = wk[t].umax;
        if (wk[t].pvm != SIZE_MAX && (pvm == SIZE_MAX || wk[t].vmmax > vmmax)) { vmmax = wk[t].vmmax; pvm = wk[t].pvm; }
        if (wk[t].ps1 != SIZE_MAX && (ps1 == SIZE_MAX || wk[t].s1max > s1max)) { s1max = wk[t].s1max; ps1 = wk[t].ps1; }
        if (wk[t].psn != SIZE_MAX && (psn == SIZE_MAX || wk[t].snmax > snmax)) { snmax = wk[t].snmax; psn = wk[t].psn; }
    }

    out->u = sh.x;
    out->vm = sh.vm;
    out->s1 = sh.s1;
    out->sn = sh.sn;
    out->umax = umax;
    out->vmmax = vmmax;
    out->s1max = s1max;
    out->snmax = snmax;
    out->peak_vm_cell = pvm;
    out->peak_s1_cell = ps1;
    out->peak_sn_cell = psn;
    out->iters = wk[0].it;
    out->rel_res = wk[0].rel;
    release(&sh, wk, 1);
    return 0;

fail:
    release(&sh, wk, 0);
    return -1;
}

void ss_strength_result_free(ss_strength_result *r)
{
    if (!r) return;
    free(r->u);
    free(r->vm);
    free(r->s1);
    free(r->sn);
    memset(r, 0, sizeof *r);
}

/* blue (0) - green (0.5) - red (1), integer arithmetic on the fraction (no fast-math surprises) */
void ss_strength_colour_of(double t, uint8_t *c)
{
    if (!(t > 0.0)) t = 0.0;
    if (t > 1.0) t = 1.0;
    if (t < 0.5) {
        c[0] = 0;
        c[1] = (uint8_t)(t * 2.0 * 255.0 + 0.5);
        c[2] = (uint8_t)((1.0 - t * 2.0) * 255.0 + 0.5);
    } else {
        c[0] = (uint8_t)((t * 2.0 - 1.0) * 255.0 + 0.5);
        c[1] = (uint8_t)((2.0 - t * 2.0) * 255.0 + 0.5);
        c[2] = 0;
    }
}

int ss_strength_render_plane(const ss_vox *v, const ss_strength_result *r, int axis, int index,
                             int field, double smax, uint8_t *rgb, size_t w, size_t h, char *err)
{
    if (!v || !r || !rgb || !err || axis < 0 || axis > 2) {
        if (err) snprintf(err, SS_ERRLEN, "render: bad arguments");
        return -1;
    }
    int n[3] = { v->nx, v->ny, v->nz };
    if (index < 0 || index >= n[axis]) {
        snprintf(err, SS_ERRLEN, "render: plane %d is outside 0..%d", index, n[axis] - 1);
        return -1;
    }
    int a1 = (axis + 1) % 3, a2 = (axis + 2) % 3;  /* image x = a1, image y = a2 */
    if (w != (size_t)n[a1] || h != (size_t)n[a2]) {
        snprintf(err, SS_ERRLEN, "render: image is %zux%zu, the plane is %dx%d", w, h, n[a1], n[a2]);
        return -1;
    }
    if (field != SS_RENDER_VM && field != SS_RENDER_S1) {
        snprintf(err, SS_ERRLEN, "render: field must be von Mises (0) or principal (1)");
        return -1;
    }
    const double *f = field == SS_RENDER_VM ? r->vm : r->s1;
    size_t ncells = (size_t)n[0] * (size_t)n[1] * (size_t)n[2];
    if (!(smax > 0.0)) {
        smax = 0.0;
        for (size_t c = 0; c < ncells; c++) if (v->solid[c] && f[c] > smax) smax = f[c];
    }
    for (size_t py = 0; py < h; py++)
        for (size_t px = 0; px < w; px++) {
            int c3[3];
            c3[axis] = index;
            c3[a1] = (int)px;
            c3[a2] = (int)(h - 1 - py);   /* up is +a2 */
            size_t c = (size_t)c3[0] + (size_t)n[0] * ((size_t)c3[1] + (size_t)n[1] * (size_t)c3[2]);
            uint8_t *o = rgb + 3 * (py * w + px);
            if (!v->solid[c]) { o[0] = o[1] = o[2] = 255; continue; }
            ss_strength_colour_of(f[c] / smax, o);
        }
    return 0;
}
