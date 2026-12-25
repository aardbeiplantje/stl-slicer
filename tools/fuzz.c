/* fuzz: feed broken STL files through the engine, built with
 * -fsanitize=address,undefined (tools/fuzz.sh). Each round writes one file
 * (a mutated seed, random bytes, a truncation, non-finite or huge numbers,
 * a random soup of triangles, broken ASCII) and runs load, the mesh check,
 * flat faces, openings, orientation, thin walls and the support plan on it.
 * Any stage may refuse; none may crash, leak or read out of bounds.
 *
 *   fuzz SEED.stl WORKDIR ROUNDS [START]
 */
#include "../src/stlslice.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

static uint64_t rs;
static uint32_t rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (uint32_t)(rs >> 11); }
static double rndf(void) { return (rnd() & 0xffffff) / (double)0x1000000; }

static unsigned char *slurp(const char *p, size_t *n) {
    FILE *f = fopen(p, "rb"); if (!f) return NULL;
    fseek(f, 0, SEEK_END); long l = ftell(f); fseek(f, 0, SEEK_SET);
    unsigned char *b = malloc((size_t)l + 1);
    if (!b || fread(b, 1, (size_t)l, f) != (size_t)l) { fclose(f); free(b); return NULL; }
    fclose(f); *n = (size_t)l; return b;
}

static void put_f(unsigned char *b, float v) { memcpy(b, &v, 4); }   /* host order: the fuzz host is little-endian */

/* one test file in buf (malloc'd, *n bytes) */
static unsigned char *make(const unsigned char *seed, size_t sn, size_t *n) {
    int kind = (int)(rnd() % 8);
    unsigned char *b = NULL;
    if (kind <= 2) {                                   /* mutated seed: flips, byte sets, float pokes */
        b = malloc(sn); memcpy(b, seed, sn); *n = sn;
        int k = 1 + (int)(rnd() % (kind == 0 ? 4 : 64));
        for (int i = 0; i < k; i++) {
            size_t at = rnd() % sn;
            if (kind == 2 && sn > 88) {
                at = 84 + (rnd() % ((sn - 84) / 4)) * 4;
                float v; uint32_t c = rnd() % 6;
                v = c == 0 ? NAN : c == 1 ? INFINITY : c == 2 ? -1e30f : c == 3 ? 1e30f : c == 4 ? 1e-30f : (float)(rndf() * 400 - 200);
                if (at + 4 <= sn) put_f(b + at, v);
            } else b[at] ^= (unsigned char)(1u << (rnd() % 8));
        }
    } else if (kind == 3) {                            /* truncated or extended */
        *n = rnd() % (sn + 200);
        b = calloc(*n + 1, 1); memcpy(b, seed, *n < sn ? *n : sn);
    } else if (kind == 4) {                            /* the triangle count lies */
        b = malloc(sn); memcpy(b, seed, sn); *n = sn;
        uint32_t c = rnd() % 3 == 0 ? 0xffffffffu : rnd() % 100000;
        memcpy(b + 80, &c, 4);
    } else if (kind == 5) {                            /* a soup: random triangles in a box */
        uint32_t t = 1 + rnd() % 300; double sc = rnd() % 2 ? 30 : 0.01 + rndf();
        *n = 84 + (size_t)t * 50; b = calloc(*n, 1); memcpy(b + 80, &t, 4);
        for (uint32_t i = 0; i < t; i++) for (int k = 0; k < 9; k++) put_f(b + 84 + i * 50 + 12 + k * 4, (float)(rndf() * sc));
    } else if (kind == 6) {                            /* degenerate on purpose: repeated or collinear corners, a flat sheet */
        uint32_t t = 1 + rnd() % 64; *n = 84 + (size_t)t * 50; b = calloc(*n, 1); memcpy(b + 80, &t, 4);
        for (uint32_t i = 0; i < t; i++) {
            float x = (float)(rnd() % 5), y = (float)(rnd() % 5);
            float v[9] = { x, y, 0, x + (float)(rnd() % 2), y, 0, x, y + (float)(rnd() % 2), rnd() % 4 ? 0.f : 1.f };
            for (int k = 0; k < 9; k++) put_f(b + 84 + i * 50 + 12 + k * 4, v[k]);
        }
    } else {                                           /* broken ASCII */
        static const char *w[] = { "solid ", "facet normal 0 0 1\n", "outer loop\n", "vertex ", "1 2 3\n", "nan inf -inf\n",
                                   "endloop\n", "endfacet\n", "endsolid\n", "1e999 ", "-0 ", "\n", "vertex 0 0\n", "\x01\xff" };
        size_t cap = 4096; b = malloc(cap); *n = 0;
        int k = 1 + (int)(rnd() % 200);
        for (int i = 0; i < k; i++) {
            const char *s = w[rnd() % (sizeof w / sizeof *w)]; size_t l = strlen(s);
            if (*n + l + 1 > cap) break;
            memcpy(b + *n, s, l); *n += l;
        }
    }
    return b;
}

static void run(const char *path, int quick) {
    char err[SS_ERRLEN]; ss_mesh m; memset(&m, 0, sizeof m);
    if (ss_mesh_load(&m, path, err)) return;
    ss_check_opts co; ss_check_opts_default(&co); ss_check_info ci; ss_mesh r;
    if (ss_mesh_check(&m, &co, &r, &ci, err) == 0) ss_mesh_free(&r);
    double dirs[18], contact[6]; int found = 0;
    ss_mesh_flat_faces(&m, 6, dirs, contact, &found, err);
    ss_opening *op = NULL; size_t nop = 0;
    if (ss_small_openings(&m, 0.3, 0.8, 2000, &op, &nop, err) == 0) free(op);
    ss_orient_opts oo; ss_orient_opts_default(&oo); oo.max_cells = 200000;
    double rot[18] = { 1, 0, 0, 0, 1, 0, 0, 0, 1,   1, 0, 0, 0, 0.7071067811865476, -0.7071067811865476, 0, 0.7071067811865476, 0.7071067811865476 };
    ss_orient_metrics om[2];
    ss_orient_eval_many(&m, rot, 2, &oo, om, 2, err);
    if (!quick) {
        ss_thin_spot *ts = NULL; size_t nts = 0; ss_thin_info ti;
        if (ss_thin_walls(&m, 0.6, 0, 200000, &ts, &nts, &ti, err) == 0) free(ts);
        ss_support_opts so; ss_support_opts_default(&so); so.max_cells = 200000; so.lift_mm = rnd() % 2 ? 3 : 0; so.merge_mm = 5; so.merge_levels = 2;
        ss_support_pt *pts = NULL; ss_support_info si;
        if (ss_support_plan(&m, &so, &pts, &si, err) == 0) {
            ss_mesh sup; memset(&sup, 0, sizeof sup);
            if (ss_support_build(&m, pts, si.npts, &so, &sup, &si, err) == 0) ss_mesh_free(&sup);
            free(pts);
        }
    }
    ss_mesh_free(&m);
}

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: fuzz SEED.stl WORKDIR ROUNDS [START]\n"); return 2; }
    size_t sn; unsigned char *seed = slurp(argv[1], &sn);
    if (!seed) { perror(argv[1]); return 1; }
    long rounds = atol(argv[3]), start = argc > 4 ? atol(argv[4]) : 0;
    char path[4096];
    snprintf(path, sizeof path, "%s/case.stl", argv[2]);
    for (long i = start; i < start + rounds; i++) {
        rs = 0x9e3779b97f4a7c15ull ^ (uint64_t)(i + 1) * 0xbf58476d1ce4e5b9ull;
        size_t n; unsigned char *b = make(seed, sn, &n);
        FILE *f = fopen(path, "wb");
        if (!f || fwrite(b, 1, n, f) != n || fclose(f)) { perror(path); return 1; }
        free(b);
        if (i % 250 == 0) fprintf(stderr, "round %ld\n", i);
        run(path, (int)(i % 4));
    }
    fprintf(stderr, "\n");
    free(seed);
    return 0;
}
