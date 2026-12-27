/* stl-strength core tests (PLAN M12): textbook and patch checks, convergence,
 * determinism, refusals. Prints "ok N - name" / "not ok N - name"; exit 1 on any failure.
 * Built and run by t/20_strength.t against src/strength.c. */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../src/strength.h"
#include "../src/internal.h"

static int n_total = 0, n_fail = 0;
static void check(int pass, const char *name)
{
    n_total++;
    printf("%s %d - %s\n", pass ? "ok" : "not ok", n_total, name);
    if (!pass) n_fail++;
}

static ss_vox grid(int nx, int ny, int nz, double h)
{
    ss_vox v = { nx, ny, nz, h, calloc((size_t)nx * ny * nz, 1) };
    memset(v.solid, 1, (size_t)nx * ny * nz);
    return v;
}

/* cantilever: length along x (nL cells), b = nb cells along y, t = nt cells along z; tip load F down */
static double cant_ratio_tip(int nL, int nb, int nt, double h, double *root_ratio)
{
    double E = 2000, F = 1, L = nL * h, b = nb * h, t = nt * h;
    ss_vox v = grid(nL, nb, nt, h);
    ss_box fix = { { 0, 0, 0 }, { 0, nb, nt }, 7, { 0, 0, 0 } };
    ss_box ld = { { nL, 0, 0 }, { nL, nb, nt }, 0, { 0, 0, -F } };
    ss_material m = { E, 0.3 };
    ss_strength_result r;
    char err[SS_ERRLEN];
    if (ss_strength_solve(&v, &m, &fix, 1, &ld, 1, NULL, &r, err) != 0) { printf("# %s\n", err); return NAN; }
    double I = b * t * t * t / 12.0;
    double sum = 0.0;
    int cnt = 0;
    for (int k = 0; k <= nt; k++)
        for (int j = 0; j <= nb; j++) {
            size_t n = (size_t)nL + (size_t)(nL + 1) * ((size_t)j + (size_t)(nb + 1) * (size_t)k);
            sum += r.u[3 * n + 2];
            cnt++;
        }
    double delta = -sum / cnt;
    double ratio_tip = delta / (F * L * L * L / (3 * E * I));
    /* stress at the centre of the top cell, a quarter of the way along (away from the clamp) */
    int i = nL / 4;
    size_t c = (size_t)i + (size_t)nL * ((size_t)0 + (size_t)nb * (size_t)(nt - 1));
    double x = (i + 0.5) * h, zc = (nt - 0.5) * h - t / 2.0;
    double th = F * (L - x) * zc / I;
    *root_ratio = r.s1[c] / th;
    ss_strength_result_free(&r);
    free(v.solid);
    return ratio_tip;
}

/* ---- mesh helpers: closed boxes with outward triangles, built in memory ---- */
static ss_mesh mesh_new(void)
{
    ss_mesh m;
    memset(&m, 0, sizeof m);
    return m;
}

/* adds the closed box [x0,x1] x [y0,y1] x [z0,z1] (12 triangles, outward) to m */
static void add_box(ss_mesh *m, double x0, double y0, double z0, double x1, double y1, double z1)
{
    /* corner i: bit 0 x, bit 1 y, bit 2 z */
    const double c[8][3] = { { x0, y0, z0 }, { x1, y0, z0 }, { x0, y1, z0 }, { x1, y1, z0 },
                             { x0, y0, z1 }, { x1, y0, z1 }, { x0, y1, z1 }, { x1, y1, z1 } };
    /* quads, counter-clockwise seen from outside: -x, +x, -y, +y, -z, +z */
    static const int quad[6][4] = { { 0, 4, 6, 2 }, { 1, 3, 7, 5 }, { 0, 1, 5, 4 },
                                    { 2, 6, 7, 3 }, { 0, 2, 3, 1 }, { 4, 5, 7, 6 } };
    size_t n0 = m->ntri;
    double *v = realloc(m->v, (n0 + 12) * 9 * sizeof *v);
    if (!v) abort();
    m->v = v;
    for (int f = 0; f < 6; f++) {
        const int tri[2][3] = { { quad[f][0], quad[f][1], quad[f][2] }, { quad[f][0], quad[f][2], quad[f][3] } };
        for (int t = 0; t < 2; t++)
            for (int k = 0; k < 3; k++)
                for (int d = 0; d < 3; d++)
                    m->v[(n0 + 2 * (size_t)f + (size_t)t) * 9 + 3 * k + d] = c[tri[t][k]][d];
    }
    m->ntri = n0 + 12;
    ss_mesh_bounds(m);
}

static size_t count_solid(const ss_vox *v)
{
    size_t n = 0, nc = (size_t)v->nx * v->ny * v->nz;
    for (size_t c = 0; c < nc; c++) n += v->solid[c] ? 1 : 0;
    return n;
}

/* a fix or load box covering a whole side of the grid */
static ss_box side_box(const ss_vox *v, int axis, int positive, int dofs, double fz)
{
    ss_box b;
    memset(&b, 0, sizeof b);
    ss_strength_side(v, axis, positive, &b);
    b.dofs = dofs;
    b.f[2] = fz;
    return b;
}

/* the beam of the checks: 60 x 14 x 14 mm at h 2 (30 x 7 x 7 cells), fixed on -x, 1 N down at +x.
 * (sx, sy, sz) moves the whole beam. Returns the tip ratio to beam theory, the sn ratio at the top
 * row a quarter along, and the solve's return code. The result stays in r (free it) and v (free). */
static int beam_solve(double sx, double sy, double sz, ss_vox *v, ss_strength_result *r,
                      double *tip_ratio, double *sn_ratio, char *err)
{
    ss_mesh m = mesh_new();
    add_box(&m, sx, sy, sz, sx + 60, sy + 14, sz + 14);
    double org[3], mm3 = 0, vmm3 = 0;
    v->solid = NULL;
    int rc = ss_strength_voxels(&m, 2.0, v, org, &mm3, &vmm3, err);
    free(m.v);
    if (rc != 0) return -1;
    ss_box fix = side_box(v, 0, 0, 7, 0.0), ld = side_box(v, 0, 1, 0, -1.0);
    ss_material mt = { 2000, 0.3 };
    ss_strength_opts o;
    ss_strength_opts_default(&o);
    o.tol = 1e-10;
    o.layer_dir[0] = 1; o.layer_dir[1] = 0; o.layer_dir[2] = 0;
    rc = ss_strength_solve(v, &mt, &fix, 1, &ld, 1, &o, r, err);
    if (rc != 0) return -1;
    int nx = v->nx, ny = v->ny, nz = v->nz;
    double sum = 0.0;
    int cnt = 0;
    for (int k = 0; k <= nz; k++)
        for (int j = 0; j <= ny; j++) {
            size_t n = (size_t)nx + (size_t)(nx + 1) * ((size_t)j + (size_t)(ny + 1) * (size_t)k);
            sum += r->u[3 * n + 2];
            cnt++;
        }
    double E = 2000, F = 1.0, L = 60, b = 14, t = 14, I = b * t * t * t / 12.0;
    *tip_ratio = (-sum / cnt) / (F * L * L * L / (3 * E * I));
    /* the cell a quarter along (x = 15 mm), the middle of the width, the top row */
    int i = nx / 4, j = ny / 2, k = nz - 1;
    size_t c = (size_t)i + (size_t)nx * ((size_t)j + (size_t)ny * (size_t)k);
    double x = (i + 0.5) * v->h, zc = (nz - 0.5) * v->h - t / 2.0;
    double th = F * (L - x) * zc / I;
    *sn_ratio = r->sn[c] / th;
    return 0;
}

int main(void)
{
    /* 1. patch test: uniform axial stress in a bar is exact (only the axial dof on the end face,
     * two nodes pinned against rigid motion, so the Poisson contraction is free) */
    {
        int nL = 12, nb = 3, nt = 2;
        double h = 0.5, E = 2000, F = 3;
        ss_vox v = grid(nL, nb, nt, h);
        ss_box fix[3] = { { { 0, 0, 0 }, { 0, nb, nt }, 1, { 0, 0, 0 } },
                          { { 0, 0, 0 }, { 0, 0, 0 }, 6, { 0, 0, 0 } },
                          { { 0, nb, 0 }, { 0, nb, 0 }, 4, { 0, 0, 0 } } };
        ss_box ld = { { nL, 0, 0 }, { nL, nb, nt }, 0, { F, 0, 0 } };
        ss_material m = { E, 0.3 };
        ss_strength_result r;
        char err[SS_ERRLEN];
        ss_strength_opts tight;
        ss_strength_opts_default(&tight);
        tight.tol = 1e-12;
        int rc = ss_strength_solve(&v, &m, fix, 3, &ld, 1, &tight, &r, err);
        double sig = F / (nb * h * nt * h), exact_tip = sig / E * nL * h;
        double worst = 0.0;
        for (size_t c = 0; c < (size_t)nL * nb * nt; c++) {
            double e = fabs(r.s1[c] - sig) / sig;
            if (e > worst) worst = e;
        }
        check(rc == 0 && fabs(r.u[3 * nL] / exact_tip - 1.0) < 1e-8, "bar in tension: tip displacement FL/EA");
        check(rc == 0 && worst < 1e-8, "bar in tension: uniform stress F/A in every cell");
        ss_strength_result_free(&r);
        free(v.solid);
    }

    /* 2. cantilever against beam theory, and convergence with refinement */
    {
        double root40, root80;
        double tip40 = cant_ratio_tip(40, 4, 4, 1.0, &root40);
        double tip80 = cant_ratio_tip(80, 8, 8, 0.5, &root80);
        check(fabs(tip40 - 1.0) < 0.04, "cantilever 40x4x4: tip deflection within 4 % of FL^3/3EI");
        check(fabs(tip80 - 1.0) < 0.015, "cantilever 80x8x8: tip deflection within 1.5 % of FL^3/3EI");
        check(fabs(tip80 - 1.0) < fabs(tip40 - 1.0), "cantilever: the finer grid is closer to beam theory");
        check(fabs(root40 - 1.0) < 0.04, "cantilever 40x4x4: root bending stress within 4 % (a quarter along)");
        check(fabs(root80 - 1.0) < 0.015, "cantilever 80x8x8: root bending stress within 1.5 % (a quarter along)");
    }

    /* 3. plate with a hole: the peak next to the hole is a stress concentration (about 3 for
     * a small hole; a voxel hole reads half a cell in, so the test allows 2.0-3.3 of net section) */
    {
        int N = 80;
        double R = N / 5.0 / 2.0;
        ss_vox v = { N, N, 1, 1.0, calloc((size_t)N * N, 1) };
        double cx = N / 2.0, cy = N / 2.0;
        for (int y = 0; y < N; y++)
            for (int x = 0; x < N; x++) {
                double dx = x + 0.5 - cx, dy = y + 0.5 - cy;
                v.solid[x + N * y] = (dx * dx + dy * dy) > R * R;
            }
        ss_box fix = { { 0, 0, 0 }, { 0, N, 1 }, 7, { 0, 0, 0 } };
        ss_box ld = { { N, 0, 0 }, { N, N, 1 }, 0, { 1000, 0, 0 } };
        ss_material m = { 2000, 0.3 };
        ss_strength_result r;
        char err[SS_ERRLEN];
        int rc = ss_strength_solve(&v, &m, &fix, 1, &ld, 1, NULL, &r, err);
        double D = 2 * R, net = 1000.0 / ((N - D) * 1.0), peak = 0.0;
        for (size_t c = 0; c < (size_t)N * N; c++) if (v.solid[c] && r.s1[c] > peak) peak = r.s1[c];
        double kt = peak / net;
        check(rc == 0 && kt > 2.0 && kt < 3.3, "plate with a hole: peak stress 2.0-3.3 times the net section");
        ss_strength_result_free(&r);
        free(v.solid);
    }

    /* 4. determinism: the same input gives the same bits */
    {
        ss_vox v = grid(10, 3, 3, 0.5);
        ss_box fix = { { 0, 0, 0 }, { 0, 3, 3 }, 7, { 0, 0, 0 } };
        ss_box ld = { { 10, 0, 0 }, { 10, 3, 3 }, 0, { 0, 1, -2 } };
        ss_material m = { 2000, 0.35 };
        ss_strength_result a, b;
        char err[SS_ERRLEN];
        int ra = ss_strength_solve(&v, &m, &fix, 1, &ld, 1, NULL, &a, err);
        int rb = ss_strength_solve(&v, &m, &fix, 1, &ld, 1, NULL, &b, err);
        int same = ra == 0 && rb == 0 && memcmp(a.u, b.u, sizeof(double) * 3 * 11 * 4 * 4) == 0
                   && memcmp(a.s1, b.s1, sizeof(double) * 10 * 3 * 3) == 0;
        check(same, "determinism: two solves give identical bits");
        ss_strength_result_free(&a);
        ss_strength_result_free(&b);
        free(v.solid);
    }

    /* 5. refusals name the problem */
    {
        char err[SS_ERRLEN];
        ss_material m = { 2000, 0.3 };
        ss_strength_result r;
        ss_strength_opts cap;
        ss_strength_opts_default(&cap);
        cap.mem_max = 1024;
        ss_box fix = { { 0, 0, 0 }, { 0, 2, 2 }, 7, { 0, 0, 0 } };
        ss_box ld = { { 4, 0, 0 }, { 4, 2, 2 }, 0, { 0, 0, -1 } };

        ss_vox empty = grid(4, 2, 2, 1.0);
        memset(empty.solid, 0, 16);
        check(ss_strength_solve(&empty, &m, &fix, 1, &ld, 1, NULL, &r, err) != 0 && strstr(err, "no solid"),
              "refuses a grid with no solid cell");
        free(empty.solid);

        ss_vox v = grid(4, 2, 2, 1.0);
        /* the x=0 layer of cells is void, so the fix box (x=0) touches no solid */
        for (int z = 0; z < 2; z++) for (int y = 0; y < 2; y++) v.solid[0 + 4 * (y + 2 * z)] = 0;
        check(ss_strength_solve(&v, &m, &fix, 1, &ld, 1, NULL, &r, err) != 0 && strstr(err, "nothing is fixed"),
              "refuses a fix box that touches no solid");
        free(v.solid);

        ss_vox w = grid(4, 2, 2, 1.0);
        ss_box none = { { 4, 0, 0 }, { 4, 2, 2 }, 0, { 0, 0, 0 } };
        check(ss_strength_solve(&w, &m, &fix, 1, &none, 1, NULL, &r, err) != 0 && strstr(err, "no load"),
              "refuses zero force");
        check(ss_strength_solve(&w, &m, &fix, 1, &ld, 1, &cap, &r, err) != 0 && strstr(err, "memory cap"),
              "refuses a grid over the memory cap");
        ss_box bad = { { 0, 0, 0 }, { 9, 2, 2 }, 7, { 0, 0, 0 } };
        check(ss_strength_solve(&w, &m, &bad, 1, &ld, 1, NULL, &r, err) != 0 && strstr(err, "outside"),
              "refuses a box outside the grid");
        ss_material nu = { 2000, 0.5 };
        check(ss_strength_solve(&w, &nu, &fix, 1, &ld, 1, NULL, &r, err) != 0 && strstr(err, "nu"),
              "refuses nu of 0.5 or more");
        free(w.solid);
    }

    /* 6. colour render: a cantilever in the plane y = 2. For axis y the image runs along z (x) and
     * up along x: the root (x = 0) is the bottom row, the top fibre (z = nt-1) the right column.
     * Top fibre red (tension), bottom fibre blue (compression), a void cell white. */
    {
        int nL = 20, nb = 4, nt = 4;
        double h = 1.0, E = 2000;
        ss_vox v = grid(nL, nb, nt, h);
        v.solid[(size_t)0 + (size_t)nL * (2 + (size_t)nb * 1)] = 0;   /* void at x=0, y=2, z=1 */
        ss_box fix = { { 0, 0, 0 }, { 0, nb, nt }, 7, { 0, 0, 0 } };
        ss_box ld = { { nL, 0, 0 }, { nL, nb, nt }, 0, { 0, 0, -1 } };
        ss_material m = { E, 0.3 };
        ss_strength_result r;
        char err[SS_ERRLEN];
        int rc = ss_strength_solve(&v, &m, &fix, 1, &ld, 1, NULL, &r, err);
        size_t w = nt, hh = nL;                          /* plane y = 2 */
        uint8_t *img = calloc(w * hh * 3, 1);
        int rr = rc == 0 && ss_strength_render_plane(&v, &r, 1, 2, SS_RENDER_S1, 0, img, w, hh, err) == 0;
        /* root, top fibre: row hh-1 (x = 0), column w-1 (z = nt-1) */
        const uint8_t *top = img + 3 * ((hh - 1) * w + (w - 1));
        const uint8_t *bot = img + 3 * ((hh - 1) * w + 0);
        const uint8_t *vd = img + 3 * ((hh - 1) * w + 1);         /* z = 1 at x = 0: the void */
        check(rr && top[0] > 200 && top[1] < 60 && top[2] < 60, "render: top fibre of the root is red (tension)");
        check(rr && bot[2] > 200 && bot[0] < 60 && bot[1] < 60, "render: bottom fibre of the root is blue (compression)");
        check(rr && vd[0] == 255 && vd[1] == 255 && vd[2] == 255, "render: a void cell is white");
        check(rr && ss_strength_render_plane(&v, &r, 1, 2, SS_RENDER_S1, 0, img, w + 1, hh, err) != 0 && strstr(err, "image"),
              "render: refuses an image of the wrong size");
        free(img);
        ss_strength_result_free(&r);
        free(v.solid);
    }

    /* 7. the Hadamard element product equals the dense 24x24 product (fixed pseudo-random input) */
    {
        const double nus[3] = { 0.0, 0.3, 0.45 };
        const char *names[3] = { "element: Hadamard product equals the dense product (nu 0)",
                                 "element: Hadamard product equals the dense product (nu 0.3)",
                                 "element: Hadamard product equals the dense product (nu 0.45)" };
        for (int i = 0; i < 3; i++) {
            double u[24], yf[24], yd[24], scale = 0.0, diff = 0.0;
            uint64_t s = 0x9E3779B97F4A7C15ull + (uint64_t)i;
            for (int k = 0; k < 24; k++) {
                s ^= s << 13; s ^= s >> 7; s ^= s << 17;
                u[k] = (double)(s >> 11) / 9007199254740992.0 * 2.0 - 1.0;
            }
            char err[SS_ERRLEN];
            int rc = ss_strength_test_elem(nus[i], u, yf, yd, err);
            for (int k = 0; k < 24; k++) {
                if (fabs(yd[k]) > scale) scale = fabs(yd[k]);
                if (fabs(yf[k] - yd[k]) > diff) diff = fabs(yf[k] - yd[k]);
            }
            check(rc == 0 && scale > 0.0 && diff <= 1e-12 * scale, names[i]);
        }
    }

    /* 8. threads 1, 2, 3, 4 and 7 give the same bits, on a grid with void cells */
    {
        int nx = 9, ny = 6, nz = 5;
        double h = 0.7;
        ss_vox v = grid(nx, ny, nz, h);
        for (int z = 0; z < nz; z++)
        for (int y = 0; y < ny; y++)
        for (int x = 2; x <= nx - 2; x++)
            if ((x + 2 * y + 3 * z) % 5 == 0) v.solid[x + (size_t)nx * (y + (size_t)ny * z)] = 0;
        ss_box fix = { { 0, 0, 0 }, { 0, ny, nz }, 7, { 0, 0, 0 } };
        ss_box ld = { { nx, 0, 0 }, { nx, ny, nz }, 0, { 0.5, 0, -1 } };
        ss_material m = { 2000, 0.3 };
        int T[5] = { 1, 2, 3, 4, 7 };
        ss_strength_result R[5];
        int ok = 1;
        for (int i = 0; i < 5; i++) {
            ss_strength_opts o;
        ss_strength_opts_default(&o);
            o.threads = T[i];
            char err[SS_ERRLEN];
            if (ss_strength_solve(&v, &m, &fix, 1, &ld, 1, &o, &R[i], err) != 0) { printf("# %s\n", err); ok = 0; R[i].u = NULL; }
        }
        size_t nn = (size_t)(nx + 1) * (ny + 1) * (nz + 1), nc = (size_t)nx * ny * nz;
        for (int i = 1; i < 5 && ok; i++)
            if (memcmp(R[0].u, R[i].u, sizeof(double) * 3 * nn) != 0 || memcmp(R[0].vm, R[i].vm, sizeof(double) * nc) != 0 ||
                memcmp(R[0].s1, R[i].s1, sizeof(double) * nc) != 0 || R[0].iters != R[i].iters)
                ok = 0;
        check(ok && R[0].vmmax > 0.0, "threads 1, 2, 3, 4 and 7 give identical u, vm, s1 and iterations");
        for (int i = 0; i < 5; i++) if (R[i].u) ss_strength_result_free(&R[i]);
        free(v.solid);
    }

    /* 9. bad options are refused */
    {
        char err[SS_ERRLEN];
        ss_material m = { 2000, 0.3 };
        ss_vox v = grid(4, 2, 2, 1.0);
        ss_box fix = { { 0, 0, 0 }, { 0, 2, 2 }, 7, { 0, 0, 0 } };
        ss_box ld = { { 4, 0, 0 }, { 4, 2, 2 }, 0, { 0, 0, -1 } };
        ss_strength_result r;
        ss_strength_opts o;
        ss_strength_opts_default(&o);
        int bad_threads = 1;
        o.threads = 0;
        bad_threads = bad_threads && ss_strength_solve(&v, &m, &fix, 1, &ld, 1, &o, &r, err) != 0 && strstr(err, "threads");
        o.threads = SS_MAX_THREADS + 1;
        bad_threads = bad_threads && ss_strength_solve(&v, &m, &fix, 1, &ld, 1, &o, &r, err) != 0 && strstr(err, "threads");
        check(bad_threads, "refuses threads outside 1..SS_MAX_THREADS");
        ss_strength_opts_default(&o);
        int bad_tol = 1;
        o.tol = 0.0;
        bad_tol = bad_tol && ss_strength_solve(&v, &m, &fix, 1, &ld, 1, &o, &r, err) != 0 && strstr(err, "tol");
        o.tol = 0.02;
        bad_tol = bad_tol && ss_strength_solve(&v, &m, &fix, 1, &ld, 1, &o, &r, err) != 0 && strstr(err, "tol");
        o.tol = NAN;
        bad_tol = bad_tol && ss_strength_solve(&v, &m, &fix, 1, &ld, 1, &o, &r, err) != 0 && strstr(err, "tol");
        check(bad_tol, "refuses tol outside (0, 1e-2]");
        free(v.solid);
    }

    /* 10. voxelising: a 10.01 mm cube at 1 mm is 10 cells per axis, all solid; a 9.99 mm side keeps
     * all its layers (the sample sits at each cell centre, so nothing is lost at a face) */
    {
        char err[SS_ERRLEN];
        ss_mesh m = mesh_new();
        add_box(&m, 0, 0, 0, 10.01, 10.01, 10.01);
        ss_vox v = { 0, 0, 0, 0, NULL };
        double org[3], mm3 = 0, vmm3 = 0;
        int rc = ss_strength_voxels(&m, 1.0, &v, org, &mm3, &vmm3, err);
        check(rc == 0 && v.nx == 10 && v.ny == 10 && v.nz == 10 && count_solid(&v) == 1000 && fabs(vmm3 - 1000.0) < 1e-9,
              "voxels: a 10.01 mm cube at 1 mm is 10 cells per axis, all solid, 1000 mm^3");
        check(rc == 0 && fabs(mm3 - 10.01 * 10.01 * 10.01) < 1e-6, "voxels: mesh_mm3 is the cube's volume");
        free(v.solid);
        free(m.v);

        ss_mesh t = mesh_new();
        add_box(&t, 0, 0, 0, 7.3, 9.99, 9.6);
        ss_vox w = { 0, 0, 0, 0, NULL };
        rc = ss_strength_voxels(&t, 1.0, &w, org, &mm3, &vmm3, err);
        check(rc == 0 && w.nx == 7 && w.ny == 10 && w.nz == 10 && count_solid(&w) == 700,
              "voxels: a 9.99 mm side keeps all 10 layers, a 9.6 mm side gives 10 cells (centred)");
        free(w.solid);
        free(t.v);

        ss_mesh big = mesh_new();
        add_box(&big, 0, 0, 0, 1e5, 1e5, 1e5);
        ss_vox u = { 0, 0, 0, 0, NULL };
        rc = ss_strength_voxels(&big, 1.0, &u, org, &mm3, &vmm3, err);
        check(rc != 0 && u.solid == NULL && strstr(err, "node limit"), "voxels: refuses a grid over the node limit");
        free(big.v);

        ss_mesh e = mesh_new();
        ss_vox z = { 0, 0, 0, 0, NULL };
        check(ss_strength_voxels(&e, 1.0, &z, org, &mm3, &vmm3, err) != 0 && strstr(err, "empty"),
              "voxels: refuses an empty mesh");
        add_box(&e, 0, 0, 0, 2, 2, 2);
        check(ss_strength_voxels(&e, 0.0, &z, org, &mm3, &vmm3, err) != 0 && strstr(err, "cell size") &&
              ss_strength_voxels(&e, NAN, &z, org, &mm3, &vmm3, err) != 0 && z.solid == NULL,
              "voxels: refuses a cell size of 0 or NaN");
        free(e.v);
    }

    /* 11. auto cell: the bounding box holds about max_cells cells, rounded up to 0.01 mm, at least 0.1 */
    {
        ss_mesh m = mesh_new(), s = mesh_new(), t = mesh_new();
        add_box(&m, 0, 0, 0, 10, 10, 10);
        add_box(&s, 0, 0, 0, 0.01, 0.01, 0.01);
        add_box(&t, 0, 0, 0, 10.01, 10.01, 10.01);
        double a = ss_strength_auto_cell(&m, 1000), b = ss_strength_auto_cell(&t, 1000), c = ss_strength_auto_cell(&s, 1000);
        check(fabs(a - 1.0) < 1e-9 && fabs(b - 1.01) < 1e-9 && fabs(c - 0.1) < 1e-9,
              "auto cell: 10 mm cube at 1000 cells is 1.00 mm, 10.01 mm rounds up to 1.01, tiny parts 0.1 mm");
        free(m.v); free(s.v); free(t.v);
    }

    /* 12. node boxes from model mm, and the sides of the solid */
    {
        char err[SS_ERRLEN];
        ss_vox v = grid(4, 4, 4, 1.0);
        double org[3] = { 0, 0, 0 };
        double lo[3] = { 1.3, 0, 0 }, hi[3] = { 1.3, 4, 4 };
        ss_box b;
        int rc = ss_strength_box_mm(&v, org, lo, hi, &b, err);
        check(rc == 0 && b.lo[0] == 1 && b.hi[0] == 1 && b.lo[1] == 0 && b.hi[1] == 4 && b.lo[2] == 0 && b.hi[2] == 4,
              "box_mm: a zero-thickness box picks the nearest node plane (1.3 -> 1)");
        double lo2[3] = { 0.6, 0, 0 }, hi2[3] = { 1.4, 4, 4 };
        rc = ss_strength_box_mm(&v, org, lo2, hi2, &b, err);
        check(rc == 0 && b.lo[0] == 1 && b.hi[0] == 1, "box_mm: nodes within [lo - h/2, hi + h/2] only");
        double lo3[3] = { -5, 0, 0 }, hi3[3] = { -5, 4, 4 };
        check(ss_strength_box_mm(&v, org, lo3, hi3, &b, err) != 0 && strstr(err, "outside") && strstr(err, "axis x"),
              "box_mm: refuses a box outside the grid, naming the axis");
        double lo4[3] = { 2, 0, 0 }, hi4[3] = { 1, 4, 4 };
        check(ss_strength_box_mm(&v, org, lo4, hi4, &b, err) != 0 && strstr(err, "lo above hi"),
              "box_mm: refuses lo above hi");
        free(v.solid);

        /* the solid in layers x = 1 and 2 only: the sides are the outer layers, planes 3 and 1 */
        ss_vox s = grid(4, 4, 4, 1.0);
        for (int z = 0; z < 4; z++) for (int y = 0; y < 4; y++) {
            s.solid[0 + 4 * (y + 4 * z)] = 0;
            s.solid[3 + 4 * (y + 4 * z)] = 0;
        }
        ss_box p, q;
        int r1 = ss_strength_side(&s, 0, 1, &p);
        int r2 = ss_strength_side(&s, 0, 0, &q);
        check(r1 == 0 && r2 == 0 && p.lo[0] == 3 && p.hi[0] == 3 && q.lo[0] == 1 && q.hi[0] == 1 &&
              p.lo[1] == 0 && p.hi[1] == 4 && p.lo[2] == 0 && p.hi[2] == 4,
              "side: the outermost solid layer's far face (planes 3 and 1), the whole plane");
        free(s.solid);
    }

    /* 13. pieces: two boxes, fix the first. A load on the second is refused; a load on the first drops the second */
    {
        char err[SS_ERRLEN];
        ss_mesh m = mesh_new();
        add_box(&m, 0, 0, 0, 10, 10, 10);
        add_box(&m, 20, 0, 0, 30, 10, 10);
        ss_strength_setup info;
        ss_vox v = { 0, 0, 0, 0, NULL };
        double org[3], mm3 = 0, vmm3 = 0;
        int rc = ss_strength_voxels(&m, 1.0, &v, org, &mm3, &vmm3, err);
        ss_box fix = side_box(&v, 0, 0, 7, 0.0), ld = side_box(&v, 0, 1, 0, -1.0);
        if (rc == 0) {
            int bad = ss_strength_prepare(&v, &fix, 1, &ld, 1, &info, err) != 0;
            check(bad && strstr(err, "a loaded piece is not held by any fixed face"),
                  "pieces: a load on the piece with no fixed face is refused");
            free(v.solid);
            v.solid = NULL;
            rc = ss_strength_voxels(&m, 1.0, &v, org, &mm3, &vmm3, err);
        }
        ss_box ld2 = { { 10, 0, 0 }, { 10, 10, 10 }, 0, { 0, 0, -1 } };
        int ok = rc == 0 && ss_strength_prepare(&v, &fix, 1, &ld2, 1, &info, err) == 0;
        check(ok && info.pieces == 2 && info.dropped == 1 && fabs(info.dropped_mm3 - 1000.0) < 1e-9 && info.cells == 1000,
              "pieces: a load on the held piece drops the other (dropped 1, 1000 mm^3)");
        free(v.solid);
        free(m.v);
    }

    /* 14. pieces: a fix box that holds only an edge line of nodes is refused; two cubes touching
     * along an edge are two pieces */
    {
        char err[SS_ERRLEN];
        ss_strength_setup info;
        ss_vox v = grid(4, 4, 4, 1.0);
        ss_box line = { { 0, 0, 0 }, { 0, 0, 4 }, 7, { 0, 0, 0 } };
        check(ss_strength_prepare(&v, &line, 1, NULL, 0, &info, err) != 0 && strstr(err, "nothing is fixed firmly"),
              "pieces: a fix box that holds only an edge line of nodes is refused");
        free(v.solid);

        ss_vox e = grid(4, 4, 2, 1.0);
        memset(e.solid, 0, 4 * 4 * 2);
        for (int z = 0; z < 2; z++) for (int y = 0; y < 2; y++) for (int x = 0; x < 2; x++) e.solid[x + 4 * (y + 4 * z)] = 1;
        for (int z = 0; z < 2; z++) for (int y = 2; y < 4; y++) for (int x = 2; x < 4; x++) e.solid[x + 4 * (y + 4 * z)] = 1;
        ss_box face = { { 0, 0, 0 }, { 0, 4, 2 }, 7, { 0, 0, 0 } };
        int rc = ss_strength_prepare(&e, &face, 1, NULL, 0, &info, err);
        check(rc == 0 && info.pieces == 2 && info.dropped == 1 && info.cells == 8,
              "pieces: two cubes touching only along an edge are two pieces (the unfixed one dropped)");
        free(e.solid);
    }

    /* 15. marks and the view: fixed side orange from its side, loaded end purple from the other */
    {
        char err[SS_ERRLEN];
        ss_vox v = grid(6, 2, 2, 1.0);
        ss_box fix = side_box(&v, 0, 0, 7, 0.0), ld = side_box(&v, 0, 1, 0, -1.0);
        uint8_t *mark = malloc(24), rgb[2 * 2 * 3];
        int rm = ss_strength_marks(&v, &fix, 1, &ld, 1, mark);
        int rn = ss_strength_render_view(&v, NULL, mark, 0, 0, 0, rgb, 2, 2, err);
        int orange = 1;
        for (int p = 0; p < 4; p++)
            if (!(rgb[3 * p] == 230 && rgb[3 * p + 1] == 120 && rgb[3 * p + 2] == 0)) orange = 0;
        check(rm == 0 && rn == 0 && orange, "render: the fixed side is orange when seen from that side");
        int rp = ss_strength_render_view(&v, NULL, mark, 0, 1, 0, rgb, 2, 2, err);
        int purple = 1;
        for (int p = 0; p < 4; p++)
            if (!(rgb[3 * p] == 150 && rgb[3 * p + 1] == 0 && rgb[3 * p + 2] == 200)) purple = 0;
        check(rp == 0 && purple, "render: seen from the opposite side the loaded end is purple");
        check(ss_strength_render_view(&v, NULL, mark, 0, 1, 0, rgb, 3, 2, err) != 0 && strstr(err, "image"),
              "render: refuses an image of the wrong size");
        free(mark);
        free(v.solid);
    }

    /* 16. an L-shaped solid (extruded along y) seen from +y and from -y: mirror images */
    {
        char err[SS_ERRLEN];
        int nx = 4, ny = 3, nz = 4;
        ss_vox v = grid(nx, ny, nz, 1.0);
        size_t nc = (size_t)nx * ny * nz;
        double *val = malloc(nc * sizeof *val);
        for (int z = 0; z < nz; z++) for (int y = 0; y < ny; y++) for (int x = 0; x < nx; x++) {
            size_t c = (size_t)x + (size_t)nx * ((size_t)y + (size_t)ny * (size_t)z);
            v.solid[c] = (x < 2 || z < 2);
            val[c] = x + 1;
        }
        /* axis y: image x runs along z (w = nz), image y along x (h = nx) */
        size_t w = (size_t)nz, h = (size_t)nx;
        uint8_t *pos = malloc(w * h * 3), *neg = malloc(w * h * 3);
        int rp = ss_strength_render_view(&v, val, NULL, 1, 1, 0, pos, w, h, err);
        int rn = ss_strength_render_view(&v, val, NULL, 1, 0, 0, neg, w, h, err);
        int mirror = rp == 0 && rn == 0, differ = 0;
        for (size_t py = 0; py < h && mirror; py++)
            for (size_t px = 0; px < w; px++)
                for (int k = 0; k < 3; k++) {
                    if (neg[3 * (py * w + px) + k] != pos[3 * (py * w + (w - 1 - px)) + k]) mirror = 0;
                    if (neg[3 * (py * w + px) + k] != pos[3 * (py * w + px) + k]) differ = 1;
                }
        check(mirror && differ, "render: the L seen from +y and from -y are mirror images (and not the same image)");
        free(pos); free(neg); free(val); free(v.solid);
    }

    /* 17. peaks and sn: identical for 1, 2, 4 and 7 threads; layer_dir is normalised */
    {
        char err[SS_ERRLEN];
        int nx = 9, ny = 6, nz = 5;
        ss_vox v = grid(nx, ny, nz, 0.7);
        for (int z = 0; z < nz; z++) for (int y = 0; y < ny; y++) for (int x = 2; x <= nx - 2; x++)
            if ((x + 2 * y + 3 * z) % 5 == 0) v.solid[x + (size_t)nx * (y + (size_t)ny * z)] = 0;
        ss_box fix = { { 0, 0, 0 }, { 0, ny, nz }, 7, { 0, 0, 0 } };
        ss_box ld = { { nx, 0, 0 }, { nx, ny, nz }, 0, { 0.5, 0, -1 } };
        ss_material m = { 2000, 0.3 };
        int T[4] = { 1, 2, 4, 7 };
        ss_strength_result R[4];
        int ok = 1;
        for (int i = 0; i < 4; i++) {
            ss_strength_opts o;
            ss_strength_opts_default(&o);
            o.threads = T[i];
            o.layer_dir[0] = 1; o.layer_dir[1] = 1; o.layer_dir[2] = 0.5;
            R[i].u = NULL;
            if (ss_strength_solve(&v, &m, &fix, 1, &ld, 1, &o, &R[i], err) != 0) { printf("# %s\n", err); ok = 0; }
        }
        size_t nc = (size_t)nx * ny * nz;
        for (int i = 1; i < 4 && ok; i++)
            if (R[0].peak_vm_cell != R[i].peak_vm_cell || R[0].peak_s1_cell != R[i].peak_s1_cell ||
                R[0].peak_sn_cell != R[i].peak_sn_cell || memcmp(&R[0].snmax, &R[i].snmax, sizeof(double)) != 0 ||
                memcmp(R[0].sn, R[i].sn, sizeof(double) * nc) != 0)
                ok = 0;
        check(ok && R[0].snmax > 0.0 && v.solid[R[0].peak_sn_cell] && R[0].sn[R[0].peak_sn_cell] == R[0].snmax,
              "peaks and sn: the same cells and bits for 1, 2, 4 and 7 threads");
        /* the layer direction (1, 1, 0.5) and its unit vector give the same sn to rounding */
        ss_strength_opts o;
        ss_strength_opts_default(&o);
        double L = sqrt(1.0 + 1.0 + 0.25);
        o.layer_dir[0] = 1.0 / L; o.layer_dir[1] = 1.0 / L; o.layer_dir[2] = 0.5 / L;
        ss_strength_result U;
        int rc = ss_strength_solve(&v, &m, &fix, 1, &ld, 1, &o, &U, err);
        double worst = 0.0, scale = 0.0;
        for (size_t c = 0; c < nc && rc == 0; c++) {
            double d = fabs(U.sn[c] - R[0].sn[c]);
            if (d > worst) worst = d;
            if (fabs(R[0].sn[c]) > scale) scale = fabs(R[0].sn[c]);
        }
        check(rc == 0 && worst <= 1e-9 * scale, "layer_dir: (1, 1, 0.5) and its unit vector give the same sn");
        if (rc == 0) ss_strength_result_free(&U);
        ss_strength_opts zl;
        ss_strength_opts_default(&zl);
        zl.layer_dir[0] = zl.layer_dir[1] = zl.layer_dir[2] = 0.0;
        check(ss_strength_solve(&v, &m, &fix, 1, &ld, 1, &zl, &U, err) != 0 && strstr(err, "layer_dir"),
              "layer_dir: refuses the zero vector");
        for (int i = 0; i < 4; i++) ss_strength_result_free(&R[i]);
        free(v.solid);
    }

    /* 18. the beam: tip against beam theory, sn a quarter along the top row, and the same beam moved
     * in space gives the same solid and the same bits */
    {
        char err[SS_ERRLEN];
        ss_vox v0 = { 0, 0, 0, 0, NULL }, v1 = { 0, 0, 0, 0, NULL };
        ss_strength_result r0, r1;
        double tip0 = NAN, sn0 = NAN, tip1 = NAN, sn1 = NAN;
        int rc0 = beam_solve(0, 0, 0, &v0, &r0, &tip0, &sn0, err);
        int rc1 = beam_solve(100.3, -7.7, 5, &v1, &r1, &tip1, &sn1, err);
        check(rc0 == 0 && fabs(tip0 - 1.011) < 0.002, "beam 60x14x14 at h 2: mean tip deflection is 1.011 of FL^3/3EI (within 0.002)");
        check(rc0 == 0 && fabs(sn0 - 1.0) < 0.04 && r0.sn[v0.nx / 4 + (size_t)v0.nx * ((size_t)(v0.ny / 2) + (size_t)v0.ny * (size_t)(v0.nz - 1))] > 0.0,
              "beam: sn along x a quarter along, top row, within 4 % of beam theory");
        int same_mask = rc0 == 0 && rc1 == 0 && v0.nx == v1.nx && v0.ny == v1.ny && v0.nz == v1.nz &&
                        memcmp(v0.solid, v1.solid, (size_t)v0.nx * v0.ny * v0.nz) == 0;
        int same_bits = same_mask && memcmp(r0.u, r1.u, sizeof(double) * 3 * (size_t)(v0.nx + 1) * (v0.ny + 1) * (v0.nz + 1)) == 0;
        check(same_mask && same_bits, "beam moved by (100.3, -7.7, 5): the same solid mask and bit-identical u");
        printf("# beam: tip ratio %.6f, sn ratio %.6f, shifted tip %.6f, shifted sn %.6f\n", tip0, sn0, tip1, sn1);
        if (rc0 == 0) ss_strength_result_free(&r0);
        if (rc1 == 0) ss_strength_result_free(&r1);
        free(v0.solid);
        free(v1.solid);
    }

    /* 16. crumbs: an unheld piece under 0.5 % of the solid cells that a load touches is dropped (and
     * counted in crumbs_loaded), and the solve is then bit-identical to the same part without it. A
     * load box that touches only a crumb is refused, and so is a loaded unheld piece of 0.5 % or more.
     * Block x 0..29 (3000 cells, 10 x 10 section), fixed on the x = 0 face. */
    {
        char err[SS_ERRLEN];
        const int NX = 40, NY = 10, NZ = 10;
        ss_material mat = { 2000.0, 0.3 };
        ss_box fix = { { 0, 0, 0 }, { 0, NY, NZ }, 7, { 0, 0, 0 } };
        ss_box both = { { 25, 0, 0 }, { 34, NY, NZ }, 0, { 0, 0, -10.0 } };
        ss_box crumb_only = { { 32, 0, 0 }, { 34, 4, NZ }, 0, { 0, 0, -10.0 } };
        ss_vox with = grid(NX, NY, NZ, 1.0), without = grid(NX, NY, NZ, 1.0), big = grid(NX, NY, NZ, 1.0);
        memset(with.solid, 0, (size_t)NX * NY * NZ);
        memset(without.solid, 0, (size_t)NX * NY * NZ);
        memset(big.solid, 0, (size_t)NX * NY * NZ);
        for (int z = 0; z < NZ; z++) for (int y = 0; y < NY; y++) for (int x = 0; x < 30; x++) {
            size_t c = (size_t)x + (size_t)NX * ((size_t)y + (size_t)NY * (size_t)z);
            with.solid[c] = without.solid[c] = big.solid[c] = 1;
        }
        /* crumb: x 33..34, y 0..4, z 0 = 10 cells; big loaded piece: x 33..35, y 0..9, z 0 = 30 cells */
        for (int y = 0; y <= 4; y++) for (int x = 33; x <= 34; x++) with.solid[(size_t)x + (size_t)NX * (size_t)y] = 1;
        for (int y = 0; y < NY; y++) for (int x = 33; x <= 35; x++) big.solid[(size_t)x + (size_t)NX * (size_t)y] = 1;

        ss_strength_setup info;
        uint8_t *keep = malloc((size_t)NX * NY * NZ);   /* the crumb grid before prepare, for the refusals */
        if (!keep) abort();
        memcpy(keep, with.solid, (size_t)NX * NY * NZ);
        int rc = ss_strength_prepare(&with, &fix, 1, &both, 1, &info, err);
        check(rc == 0 && info.pieces == 2 && info.dropped == 1 && info.crumbs_loaded == 1 && info.cells == 3000 &&
              fabs(info.dropped_mm3 - 10.0) < 1e-9,
              "crumbs: a loaded 10-cell piece beside a held block is dropped (crumbs_loaded 1, 3000 cells left)");
        ss_strength_setup info0;
        int rc0 = ss_strength_prepare(&without, &fix, 1, &both, 1, &info0, err);
        ss_strength_result r1, r0;
        int s1 = rc == 0 && ss_strength_solve(&with, &mat, &fix, 1, &both, 1, NULL, &r1, err) == 0;
        int s0 = rc0 == 0 && ss_strength_solve(&without, &mat, &fix, 1, &both, 1, NULL, &r0, err) == 0;
        int same = s1 && s0 && r1.umax == r0.umax && r1.umax > 0.0 &&
                   memcmp(r1.u, r0.u, sizeof(double) * 3 * (size_t)(NX + 1) * (NY + 1) * (NZ + 1)) == 0;
        check(same, "crumbs: the solve with the dropped crumb is bit-identical to the part without it (the force is unchanged)");
        if (s1) ss_strength_result_free(&r1);
        if (s0) ss_strength_result_free(&r0);

        ss_vox v2 = grid(NX, NY, NZ, 1.0);
        memcpy(v2.solid, keep, (size_t)NX * NY * NZ);
        int bad = ss_strength_prepare(&v2, &fix, 1, &crumb_only, 1, &info, err) != 0 &&
                  strstr(err, "touches only pieces that are not held") != NULL;
        check(bad, "crumbs: a load box that touches only a crumb is refused");
        memcpy(v2.solid, keep, (size_t)NX * NY * NZ);
        ss_box two[2] = { both, crumb_only };
        bad = ss_strength_prepare(&v2, &fix, 1, two, 2, &info, err) != 0 &&
              strstr(err, "touches only pieces that are not held") != NULL;
        check(bad, "crumbs: with two load boxes, one touching only a crumb, the run is refused");

        ss_box across = { { 32, 0, 0 }, { 36, NY, NZ }, 0, { 0, 0, -10.0 } };
        ss_vox v3 = grid(NX, NY, NZ, 1.0);
        memcpy(v3.solid, big.solid, (size_t)NX * NY * NZ);
        check(ss_strength_prepare(&v3, &fix, 1, &across, 1, &info, err) != 0 &&
              strstr(err, "a loaded piece is not held by any fixed face") != NULL,
              "crumbs: a loaded unheld piece of 30 cells (0.5 % or more of the solid) is refused");
        free(keep);
        free(v2.solid);
        free(v3.solid);
        free(with.solid);
        free(without.solid);
        free(big.solid);
    }

    printf("1..%d\n", n_total);
    return n_fail ? 1 : 0;
}
