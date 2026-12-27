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

    printf("1..%d\n", n_total);
    return n_fail ? 1 : 0;
}
