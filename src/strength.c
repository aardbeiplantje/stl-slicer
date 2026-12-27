/* stl-strength core (PLAN M12). See strength.h.
 *
 * Element: the cube of side h with eight corners (trilinear shape functions).
 * Stiffness Ke = E * h * K1(nu), where K1 is the unit cube at E = 1 (for a cube,
 * B scales with 1/h and the volume with h^3). K1 is integrated with 2x2x2 Gauss
 * points in a fixed order. Strains and stresses are read at the element centre.
 * The solve is matrix-free: a loop over the solid cells in index order, then
 * preconditioned conjugate gradients with the Jacobi (diagonal) preconditioner.
 * Everything runs in one thread, so the result is the same run to run. */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "strength.h"

#define NODES_PER_EL 8
#define DOFS_PER_EL 24

static size_t ncells_of(const ss_vox *v) { return (size_t)v->nx * (size_t)v->ny * (size_t)v->nz; }
static size_t nnodes_of(const ss_vox *v) { return (size_t)(v->nx + 1) * (size_t)(v->ny + 1) * (size_t)(v->nz + 1); }

size_t ss_strength_bytes(const ss_vox *v)
{
    size_t nn = nnodes_of(v), nc = ncells_of(v);
    /* u, b, diag, x, r, z, p, Ap as doubles per dof; cons flags; per-cell vm, s1 and solid */
    return nn * 3 * sizeof(double) * 8 + nn * 3 + nc * (2 * sizeof(double) + 1);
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

/* the solver state, all sized once */
typedef struct {
    const ss_vox *v;
    size_t nn, nc;
    double K[DOFS_PER_EL][DOFS_PER_EL];   /* unit stiffness, scaled by E*h at use */
    double scale;
    uint8_t *cons;      /* per dof: 1 = fixed (or in no solid cell) */
    uint8_t *used;      /* per node: 1 = in a solid cell */
} ctx_t;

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

/* y = A x for free dofs (x is zero on constrained dofs; y is zero there too) */
static void apply_A(const ctx_t *s, const double *x, double *y)
{
    const ss_vox *v = s->v;
    memset(y, 0, sizeof(double) * 3 * s->nn);
    for (size_t c = 0; c < s->nc; c++) {
        if (!v->solid[c]) continue;
        int cx, cy, cz;
        cell_xyz(v, c, &cx, &cy, &cz);
        double ue[DOFS_PER_EL], ye[DOFS_PER_EL];
        size_t nd[NODES_PER_EL];
        for (int a = 0; a < NODES_PER_EL; a++) {
            nd[a] = corner_node(v, cx, cy, cz, a);
            for (int k = 0; k < 3; k++) ue[3 * a + k] = x[3 * nd[a] + k];
        }
        for (int p = 0; p < DOFS_PER_EL; p++) {
            double t = 0.0;
            for (int q = 0; q < DOFS_PER_EL; q++) t += s->K[p][q] * ue[q];
            ye[p] = t * s->scale;
        }
        for (int a = 0; a < NODES_PER_EL; a++)
            for (int k = 0; k < 3; k++) y[3 * nd[a] + k] += ye[3 * a + k];
    }
    for (size_t d = 0; d < 3 * s->nn; d++)
        if (s->cons[d]) y[d] = 0.0;
}

static double dot(const double *a, const double *b, size_t n)
{
    double s = 0.0;
    for (size_t i = 0; i < n; i++) s += a[i] * b[i];
    return s;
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

int ss_strength_solve(const ss_vox *v, const ss_material *m,
                      const ss_box *fix, size_t nfix,
                      const ss_box *load, size_t nload,
                      size_t mem_max, ss_strength_result *out, char *err)
{
    memset(out, 0, sizeof *out);
    if (!v || !m || !out || !err) return -1;
    if (v->nx < 1 || v->ny < 1 || v->nz < 1 || !(v->h > 0.0) || !isfinite(v->h) || !v->solid) {
        snprintf(err, SS_ERRLEN, "grid: sizes must be at least 1 and the cell size above 0");
        return -1;
    }
    if (!(m->E > 0.0) || !isfinite(m->E) || !(m->nu >= 0.0) || !(m->nu < 0.5)) {
        snprintf(err, SS_ERRLEN, "material: E must be above 0 and 0 <= nu < 0.5");
        return -1;
    }
    size_t mem = ss_strength_bytes(v);
    if (mem_max && mem > mem_max) {
        snprintf(err, SS_ERRLEN, "grid needs about %zu MB, over the memory cap of %zu MB (coarser cells or a smaller box)",
                 mem >> 20, mem_max >> 20);
        return -1;
    }

    ctx_t s;
    memset(&s, 0, sizeof s);
    s.v = v;
    s.nn = nnodes_of(v);
    s.nc = ncells_of(v);
    size_t nc_solid = 0;
    for (size_t c = 0; c < s.nc; c++) if (v->solid[c]) nc_solid++;
    if (!nc_solid) {
        snprintf(err, SS_ERRLEN, "no solid cell in the grid");
        return -1;
    }
    unit_stiffness(m->nu, s.K);
    s.scale = m->E * v->h;

    s.cons = calloc(3 * s.nn, 1);
    s.used = calloc(s.nn, 1);
    double *u = calloc(3 * s.nn, sizeof(double)), *b = calloc(3 * s.nn, sizeof(double));
    double *diag = calloc(3 * s.nn, sizeof(double));
    double *x = calloc(3 * s.nn, sizeof(double)), *r = calloc(3 * s.nn, sizeof(double));
    double *z = calloc(3 * s.nn, sizeof(double)), *p = calloc(3 * s.nn, sizeof(double));
    double *Ap = calloc(3 * s.nn, sizeof(double));
    double *vm = calloc(s.nc, sizeof(double)), *s1 = calloc(s.nc, sizeof(double));
    double *wsum = calloc(s.nn, sizeof(double));
    if (!s.cons || !s.used || !u || !b || !diag || !x || !r || !z || !p || !Ap || !vm || !s1 || !wsum) {
        snprintf(err, SS_ERRLEN, "out of memory for %zu nodes", s.nn);
        goto fail;
    }

    /* used nodes, the diagonal, and tributary weights (solid cells touching a node) */
    for (size_t c = 0; c < s.nc; c++) {
        if (!v->solid[c]) continue;
        int cx, cy, cz;
        cell_xyz(v, c, &cx, &cy, &cz);
        for (int a = 0; a < NODES_PER_EL; a++) s.used[corner_node(v, cx, cy, cz, a)] = 1;
    }
    for (size_t c = 0; c < s.nc; c++) {
        if (!v->solid[c]) continue;
        int cx, cy, cz;
        cell_xyz(v, c, &cx, &cy, &cz);
        for (int a = 0; a < NODES_PER_EL; a++) {
            size_t n = corner_node(v, cx, cy, cz, a);
            wsum[n] += 1.0;
            for (int k = 0; k < 3; k++) diag[3 * n + k] += s.scale * s.K[3 * a + k][3 * a + k];
        }
    }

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
            size_t n = (size_t)xx + (size_t)(v->nx + 1) * ((size_t)yy + (size_t)(v->ny + 1) * (size_t)zz);
            if (!s.used[n]) continue;
            nfixed_nodes++;
            for (int k = 0; k < 3; k++) if (fix[i].dofs & (1 << k)) s.cons[3 * n + k] = 1;
        }
    }
    if (!nfixed_nodes) {
        snprintf(err, SS_ERRLEN, "nothing is fixed: a fix box must touch the solid");
        goto fail;
    }
    for (size_t n = 0; n < s.nn; n++)
        if (!s.used[n]) for (int k = 0; k < 3; k++) s.cons[3 * n + k] = 1;

    /* loads: each box's total force, split by tributary weight over its solid nodes */
    for (size_t i = 0; i < nload; i++) {
        if (box_ok(v, &load[i], err, "load") != 0) goto fail;
        for (int k = 0; k < 3; k++)
            if (!isfinite(load[i].f[k])) { snprintf(err, SS_ERRLEN, "load box %zu: force is not finite", i); goto fail; }
        double W = 0.0;
        for (int zz = load[i].lo[2]; zz <= load[i].hi[2]; zz++)
        for (int yy = load[i].lo[1]; yy <= load[i].hi[1]; yy++)
        for (int xx = load[i].lo[0]; xx <= load[i].hi[0]; xx++) {
            size_t n = (size_t)xx + (size_t)(v->nx + 1) * ((size_t)yy + (size_t)(v->ny + 1) * (size_t)zz);
            if (s.used[n]) W += wsum[n];
        }
        if (!(W > 0.0)) {
            snprintf(err, SS_ERRLEN, "load box %zu touches no solid", i);
            goto fail;
        }
        for (int zz = load[i].lo[2]; zz <= load[i].hi[2]; zz++)
        for (int yy = load[i].lo[1]; yy <= load[i].hi[1]; yy++)
        for (int xx = load[i].lo[0]; xx <= load[i].hi[0]; xx++) {
            size_t n = (size_t)xx + (size_t)(v->nx + 1) * ((size_t)yy + (size_t)(v->ny + 1) * (size_t)zz);
            if (!s.used[n]) continue;
            for (int k = 0; k < 3; k++) b[3 * n + k] += load[i].f[k] * wsum[n] / W;
        }
    }
    for (size_t d = 0; d < 3 * s.nn; d++) if (s.cons[d]) b[d] = 0.0;
    double bnorm = sqrt(dot(b, b, 3 * s.nn));
    if (!(bnorm > 0.0)) {
        snprintf(err, SS_ERRLEN, "no load: the load boxes give zero force");
        goto fail;
    }

    /* Jacobi-preconditioned CG on the free dofs; the diagonal of constrained dofs is 1 */
    for (size_t d = 0; d < 3 * s.nn; d++) {
        if (s.cons[d]) diag[d] = 1.0;
        else if (!(diag[d] > 0.0)) { snprintf(err, SS_ERRLEN, "singular stiffness at dof %zu", d); goto fail; }
    }
    for (size_t d = 0; d < 3 * s.nn; d++) {
        r[d] = s.cons[d] ? 0.0 : b[d];
        z[d] = r[d] / diag[d];
        p[d] = z[d];
    }
    double rz = dot(r, z, 3 * s.nn);
    int it = 0;
    double rel = 1.0;
    while (it < SS_STRENGTH_MAX_ITER) {
        apply_A(&s, p, Ap);
        double pAp = dot(p, Ap, 3 * s.nn);
        if (!(pAp > 0.0)) { snprintf(err, SS_ERRLEN, "the stiffness is not positive (pAp %g)", pAp); goto fail; }
        double alpha = rz / pAp;
        for (size_t d = 0; d < 3 * s.nn; d++) {
            x[d] += alpha * p[d];
            r[d] -= alpha * Ap[d];
        }
        it++;
        rel = sqrt(dot(r, r, 3 * s.nn)) / bnorm;
        if (rel <= SS_STRENGTH_TOL) break;
        for (size_t d = 0; d < 3 * s.nn; d++) z[d] = r[d] / diag[d];
        double rz_new = dot(r, z, 3 * s.nn);
        double beta = rz_new / rz;
        rz = rz_new;
        for (size_t d = 0; d < 3 * s.nn; d++) p[d] = z[d] + beta * p[d];
    }
    if (!(rel <= SS_STRENGTH_TOL)) {
        snprintf(err, SS_ERRLEN, "no convergence after %d iterations (relative residual %g)", it, rel);
        goto fail;
    }

    /* stresses at the element centres, in cell order */
    memcpy(u, x, sizeof(double) * 3 * s.nn);
    double umax = 0.0, vmmax = 0.0, s1max = 0.0;
    for (size_t n = 0; n < s.nn; n++) {
        double q = sqrt(u[3 * n] * u[3 * n] + u[3 * n + 1] * u[3 * n + 1] + u[3 * n + 2] * u[3 * n + 2]);
        if (q > umax) umax = q;
    }
    double D1[6][6];
    {
        double lam = m->nu / ((1.0 + m->nu) * (1.0 - 2.0 * m->nu));
        double mu = 1.0 / (2.0 * (1.0 + m->nu));
        memset(D1, 0, sizeof D1);
        for (int i = 0; i < 3; i++)
            for (int j = 0; j < 3; j++) D1[i][j] = (i == j) ? lam + 2.0 * mu : lam;
        D1[3][3] = D1[4][4] = D1[5][5] = mu;
    }
    for (size_t c = 0; c < s.nc; c++) {
        if (!v->solid[c]) continue;
        int cx, cy, cz;
        cell_xyz(v, c, &cx, &cy, &cz);
        double ue[DOFS_PER_EL];
        for (int a = 0; a < NODES_PER_EL; a++) {
            size_t n = corner_node(v, cx, cy, cz, a);
            for (int k = 0; k < 3; k++) ue[3 * a + k] = u[3 * n + k];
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
            for (int j = 0; j < 6; j++) t += D1[i][j] * eps[j];
            sig[i] = m->E * t;
        }
        vm[c] = von_mises(sig[0], sig[1], sig[2], sig[5], sig[4], sig[3]);
        s1[c] = max_principal(sig[0], sig[1], sig[2], sig[5], sig[4], sig[3]);
        if (vm[c] > vmmax) vmmax = vm[c];
        if (s1[c] > s1max) s1max = s1[c];
    }

    out->u = u;
    out->vm = vm;
    out->s1 = s1;
    out->umax = umax;
    out->vmmax = vmmax;
    out->s1max = s1max;
    out->iters = it;
    out->rel_res = rel;

    free(s.cons); free(s.used); free(b); free(diag); free(x); free(r); free(z); free(p); free(Ap); free(wsum);
    return 0;

fail:
    free(s.cons); free(s.used); free(u); free(b); free(diag); free(x); free(r); free(z); free(p); free(Ap);
    free(vm); free(s1); free(wsum);
    return -1;
}

void ss_strength_result_free(ss_strength_result *r)
{
    if (!r) return;
    free(r->u);
    free(r->vm);
    free(r->s1);
    memset(r, 0, sizeof *r);
}

/* blue (0) - green (0.5) - red (1), integer arithmetic on the fraction (no fast-math surprises) */
static void colour_of(double t, uint8_t *c)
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
    if (!(smax > 0.0)) {
        smax = 0.0;
        for (size_t c = 0; c < ncells_of(v); c++) if (v->solid[c] && f[c] > smax) smax = f[c];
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
            colour_of(f[c] / smax, o);
        }
    return 0;
}
