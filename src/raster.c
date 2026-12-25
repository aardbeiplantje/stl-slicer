/* Layer rasterizer: plane/triangle intersection -> oriented segments ->
 * scanline spans (non-zero winding) with S sub-rows per pixel row and exact
 * horizontal coverage -> 8-bit pixels -> GOO RLE, row by row, without ever
 * holding a full frame.
 *
 * Determinism: plain double arithmetic, no FMA contraction (built with
 * -ffp-contract=off), fixed processing order, so x86_64 and aarch64 give the
 * same bytes. */
#include "stlslice.h"
#include "internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

typedef struct { double x0, y0, x1, y1, dxdy; int wind; int32_t ja, jb; } seg_t;
typedef struct { double x; int wind; } xing_t;

struct ss_raster {
    const ss_mesh *m;
    const ss_params *p;
    int S;                       /* sub-rows per pixel row */
    double pitch_x, pitch_y;     /* mm per pixel */
    uint32_t *order;             /* triangles sorted by zmin */
    double *zmin, *zmax;         /* per triangle */
    size_t next;                 /* next triangle in order to activate */
    uint32_t *active; size_t nactive;
    seg_t *seg; size_t nseg, capseg;
    seg_t **aet; size_t naet;    /* active edge table (pointers into seg) */
    xing_t *xs; size_t capxs;
    int32_t *acc, *diff;         /* res_x + 2 each */
    int32_t *cols; size_t ncols, capcols;   /* columns where acc/diff were touched in this row */
    uint8_t *out; size_t nout, capout;
    /* cuts active in this layer (indices into p->cuts) */
    size_t *cutact; size_t ncutact;
    /* rle state */
    int cur; uint64_t run;
    double last_z;
    /* elephant-foot compensation of the bottom layers: radius in pixels (x, y), image and column counts */
    int comp_rx, comp_ry;
    uint8_t *img; uint16_t *cnt;
    /* hole compensation (every layer): radius in pixels, the largest hole in pixels, and the air runs of a layer
     * (row, start, end, union-find parent) with each root's area and whether it touches the image's edge */
    int hc_rx, hc_ry; double hc_max_px;
    int32_t *hy, *hx0, *hx1, *hpar; int64_t *harea; uint8_t *hedge; size_t nh, caph;
};

/* triangles sorted by zmin, then index: a total order, so any correct sort gives
 * the same result (no comparison context needed, no global state) */
typedef struct { double z; uint32_t i; } zkey_t;
static int cmp_tri(const void *a, const void *b) {
    const zkey_t *x = a, *y = b;
    if (x->z < y->z) return -1;
    if (x->z > y->z) return 1;
    return x->i < y->i ? -1 : x->i > y->i;
}

ss_raster *ss_raster_new(const ss_mesh *m, const ss_params *p, char *err) {
    ss_raster *r = calloc(1, sizeof *r);
    if (!r) { snprintf(err, SS_ERRLEN, "out of memory"); return NULL; }
    r->m = m; r->p = p;
    r->S = p->aa_level > 1 ? p->aa_level : 1;
    if (r->S > 16) r->S = 16;
    r->pitch_x = p->size_x / p->res_x;
    r->pitch_y = p->size_y / p->res_y;
    r->order = malloc(m->ntri * sizeof *r->order);
    r->zmin = malloc(m->ntri * sizeof *r->zmin);
    r->zmax = malloc(m->ntri * sizeof *r->zmax);
    r->active = malloc(m->ntri * sizeof *r->active);
    r->acc = calloc((size_t)p->res_x + 2, sizeof *r->acc);
    r->diff = calloc((size_t)p->res_x + 2, sizeof *r->diff);
    r->capout = 1 << 16; r->out = malloc(r->capout);
    if (p->ncuts) r->cutact = malloc(p->ncuts * sizeof *r->cutact);
    if (!r->order || !r->zmin || !r->zmax || !r->active || !r->acc || !r->diff || !r->out || (p->ncuts && !r->cutact)) {
        ss_raster_free(r); snprintf(err, SS_ERRLEN, "out of memory"); return NULL;
    }
    zkey_t *keys = malloc((m->ntri ? m->ntri : 1) * sizeof *keys);
    if (!keys) { ss_raster_free(r); snprintf(err, SS_ERRLEN, "out of memory"); return NULL; }
    for (size_t i = 0; i < m->ntri; i++) {
        const double *t = m->v + i * 9;
        double a = t[2], b = t[5], c = t[8];
        r->zmin[i] = fmin(a, fmin(b, c));
        r->zmax[i] = fmax(a, fmax(b, c));
        keys[i].z = r->zmin[i]; keys[i].i = (uint32_t)i;
    }
    SS_QSORT(keys, m->ntri, sizeof *keys, cmp_tri);
    for (size_t i = 0; i < m->ntri; i++) r->order[i] = keys[i].i;
    free(keys);
    r->last_z = -1e300;
    return r;
}

void ss_raster_free(ss_raster *r) {
    if (r) free(r->cols);
    if (!r) return;
    free(r->order); free(r->zmin); free(r->zmax); free(r->active);
    free(r->seg); free(r->aet); free(r->xs); free(r->acc); free(r->diff); free(r->out); free(r->cutact);
    free(r->img); free(r->cnt);
    free(r->hy); free(r->hx0); free(r->hx1); free(r->hpar); free(r->harea); free(r->hedge);
    free(r);
}

/* ---- RLE output ---- */
static int out_reserve(ss_raster *r, size_t n) {
    if (r->nout + n <= r->capout) return 0;
    size_t cap = r->capout;
    while (cap < r->nout + n) cap *= 2;
    uint8_t *o = realloc(r->out, cap);
    if (!o) return -1;
    r->out = o; r->capout = cap; return 0;
}

static int rle_emit(ss_raster *r, int val, uint64_t len) {
    while (len > 0) {
        uint64_t n = len > 0x0FFFFFFF ? 0x0FFFFFFF : len;
        if (out_reserve(r, 5)) return -1;
        int type = val == 0 ? 0 : val == 255 ? 3 : 1;
        int ls = n < 0x10 ? 0 : n < 0x1000 ? 1 : n < 0x100000 ? 2 : 3;
        r->out[r->nout++] = (uint8_t)(type << 6 | ls << 4 | (n & 0x0F));
        if (type == 1) r->out[r->nout++] = (uint8_t)val;
        uint64_t hi = n >> 4;
        for (int k = ls - 1; k >= 0; k--) r->out[r->nout++] = (uint8_t)(hi >> (8 * k));
        len -= n;
    }
    return 0;
}

static inline int rle_put(ss_raster *r, int val, uint64_t len) {
    if (len == 0) return 0;
    if (val == r->cur) { r->run += len; return 0; }
    if (r->run && rle_emit(r, r->cur, r->run)) return -1;
    r->cur = val; r->run = len;
    return 0;
}

/* ---- segments ---- */
static int add_seg(ss_raster *r, double ax, double ay, double bx, double by, double nx, double ny) {
    /* orient so that the outward normal is to the right of a->b */
    double dx = bx - ax, dy = by - ay;
    if (dy * nx - dx * ny < 0) { double t; t = ax; ax = bx; bx = t; t = ay; ay = by; by = t; dx = -dx; dy = -dy; }
    /* to pixel units */
    const ss_params *p = r->p;
    double x0 = ax / r->pitch_x, y0 = ay / r->pitch_y, x1 = bx / r->pitch_x, y1 = by / r->pitch_y;
    if (p->flip_cols) { x0 = p->res_x - x0; x1 = p->res_x - x1; }
    if (p->flip_rows) { y0 = p->res_y - y0; y1 = p->res_y - y1; }
    if (y0 == y1) return 0;             /* horizontal: no crossings */
    int wind = y1 > y0 ? 1 : -1;
    if (y0 > y1) { double t; t = x0; x0 = x1; x1 = t; t = y0; y0 = y1; y1 = t; }
    int S = r->S;
    /* sub-row j samples y = (j + 0.5) / S; include j with y0 <= y < y1 */
    double ja = ceil(y0 * S - 0.5), jb = ceil(y1 * S - 0.5);
    double jmax = (double)p->res_y * S;
    if (ja < 0) ja = 0;
    if (jb > jmax) jb = jmax;
    if (ja >= jb) return 0;
    if (r->nseg == r->capseg) {
        size_t cap = r->capseg ? r->capseg * 2 : 1024;
        seg_t *s = realloc(r->seg, cap * sizeof *s);
        if (!s) return -1;
        r->seg = s; r->capseg = cap;
    }
    seg_t *s = &r->seg[r->nseg++];
    s->x0 = x0; s->y0 = y0; s->x1 = x1; s->y1 = y1;
    s->dxdy = (x1 - x0) / (y1 - y0);
    s->wind = wind; s->ja = (int32_t)ja; s->jb = (int32_t)jb;
    return 0;
}

static int cmp_seg(const void *a, const void *b) {
    const seg_t *s = a, *t = b;
    if (s->ja != t->ja) return s->ja < t->ja ? -1 : 1;
    if (s->x0 != t->x0) return s->x0 < t->x0 ? -1 : 1;
    return 0;
}
static int cmp_xing(const void *a, const void *b) {
    const xing_t *s = a, *t = b;
    if (s->x != t->x) return s->x < t->x ? -1 : 1;
    return s->wind - t->wind;
}

static int gather(ss_raster *r, double zs) {
    const ss_mesh *m = r->m;
    r->nseg = 0;
    /* layers come in increasing z: activate new triangles, drop finished ones */
    while (r->next < m->ntri && r->zmin[r->order[r->next]] <= zs) r->active[r->nactive++] = r->order[r->next++];
    size_t k = 0;
    for (size_t i = 0; i < r->nactive; i++) if (r->zmax[r->active[i]] > zs) r->active[k++] = r->active[i];
    r->nactive = k;
    for (size_t i = 0; i < r->nactive; i++) {
        const double *t = m->v + (size_t)r->active[i] * 9;
        int above[3], na = 0;
        for (int v = 0; v < 3; v++) { above[v] = t[v * 3 + 2] > zs; na += above[v]; }
        if (na == 0 || na == 3) continue;
        double pt[2][2]; int np = 0;
        for (int e = 0; e < 3 && np < 2; e++) {
            int a = e, b = (e + 1) % 3;
            if (above[a] == above[b]) continue;
            const double *pa = t + a * 3, *pb = t + b * 3;
            /* interpolate from a canonical end (lowest z, then x, then y), so the two
             * triangles sharing this edge get bit-identical points; otherwise a sample
             * that falls exactly on the shared point can miss both half-open segments
             * and drop a whole row (seen as a hole in a closed wall) */
            if (pa[2] > pb[2] || (pa[2] == pb[2] && (pa[0] > pb[0] || (pa[0] == pb[0] && pa[1] > pb[1])))) {
                const double *tmp = pa; pa = pb; pb = tmp;
            }
            double u = (zs - pa[2]) / (pb[2] - pa[2]);
            pt[np][0] = pa[0] + u * (pb[0] - pa[0]);
            pt[np][1] = pa[1] + u * (pb[1] - pa[1]);
            np++;
        }
        if (np != 2) continue;
        /* face normal from vertex order */
        double ux = t[3] - t[0], uy = t[4] - t[1], uz = t[5] - t[2];
        double wx = t[6] - t[0], wy = t[7] - t[1], wz = t[8] - t[2];
        double nx = uy * wz - uz * wy, ny = uz * wx - ux * wz;
        if (add_seg(r, pt[0][0], pt[0][1], pt[1][0], pt[1][1], nx, ny)) return -1;
    }
    SS_QSORT(r->seg, r->nseg, sizeof *r->seg, cmp_seg);
    return 0;
}

static int push_col(ss_raster *r, int32_t c) {
    if (r->ncols == r->capcols) {
        size_t cap = r->capcols ? r->capcols * 2 : 256;
        int32_t *n = realloc(r->cols, cap * sizeof *n);
        if (!n) return -1;
        r->cols = n; r->capcols = cap;
    }
    r->cols[r->ncols++] = c;
    return 0;
}

static int add_span(ss_raster *r, double xa, double xb, int *cmin, int *cmax) {
    int W = r->p->res_x;
    if (xa < 0) xa = 0;
    if (xb > W) xb = W;
    if (xb <= xa) return 0;
    int ia = (int)floor(xa), ib = (int)floor(xb);
    if (ia == ib) { r->acc[ia] += (int32_t)lround((xb - xa) * 256); }
    else {
        r->acc[ia] += (int32_t)lround((ia + 1 - xa) * 256);
        r->diff[ia + 1] += 256; r->diff[ib] -= 256;
        if (ib < W) r->acc[ib] += (int32_t)lround((xb - ib) * 256);
    }
    /* the value can only change at ia, ia+1, ib and ib+1 */
    if (push_col(r, ia) || push_col(r, ia + 1) || push_col(r, ib) || push_col(r, ib + 1)) return -1;
    if (ia < *cmin) *cmin = ia;
    if (ib > *cmax) *cmax = ib;
    return 0;
}

/* ---- cuts (holes) ----
 * The plate-x interval of the finite cylinder (axis A..B, radius rad) on the
 * line y = py, z = pz. Returns 0 when it misses. Closed form, plain doubles. */
static int cyl_interval(const double *c, double py, double pz, double *xa, double *xb) {
    double ax = c[0], ay = c[1], az = c[2];
    double ux = c[3] - ax, uy = c[4] - ay, uz = c[5] - az;
    double L = sqrt(ux * ux + uy * uy + uz * uz);
    if (L <= 0) return 0;
    ux /= L; uy /= L; uz /= L;
    double wy = py - ay, wz = pz - az;                 /* P - A = (s, wy, wz), s = x - ax */
    double wu = wy * uy + wz * uz;
    double qa = 1 - ux * ux, qb = -2 * ux * wu, qc = wy * wy + wz * wz - wu * wu - c[6] * c[6];
    double lo = -1e300, hi = 1e300;
    if (qa < 1e-12) { if (qc > 0) return 0; }
    else {
        double disc = qb * qb - 4 * qa * qc;
        if (disc < 0) return 0;
        double sq = sqrt(disc);
        lo = (-qb - sq) / (2 * qa); hi = (-qb + sq) / (2 * qa);
    }
    /* 0 <= s*ux + wu <= L */
    if (ux > 1e-12 || ux < -1e-12) {
        double t0 = (0 - wu) / ux, t1 = (L - wu) / ux;
        if (t0 > t1) { double t = t0; t0 = t1; t1 = t; }
        if (t0 > lo) lo = t0;
        if (t1 < hi) hi = t1;
    } else if (wu < 0 || wu > L) return 0;
    if (hi <= lo) return 0;
    *xa = ax + lo; *xb = ax + hi;
    return 1;
}

/* add the span [xa, xb) (pixel units) minus the active cuts on sub-row ys (pixel units) */
static int add_span(ss_raster *r, double xa, double xb, int *cmin, int *cmax);
static int add_span_cut(ss_raster *r, double xa, double xb, double ys, double zs, int *cmin, int *cmax) {
    if (!r->ncutact) return add_span(r, xa, xb, cmin, cmax);
    const ss_params *p = r->p;
    double py = (p->flip_rows ? p->res_y - ys : ys) * r->pitch_y;
    /* the cut intervals in pixel units, sorted (few: insertion sort) */
    double iv[2 * 16]; int n = 0;
    for (size_t k = 0; k < r->ncutact && n < 16; k++) {
        double a, b;
        if (!cyl_interval(p->cuts + 7 * r->cutact[k], py, zs, &a, &b)) continue;
        a /= r->pitch_x; b /= r->pitch_x;
        if (p->flip_cols) { double t = p->res_x - b; b = p->res_x - a; a = t; }
        int i = n++;
        while (i > 0 && iv[2 * (i - 1)] > a) { iv[2 * i] = iv[2 * (i - 1)]; iv[2 * i + 1] = iv[2 * (i - 1) + 1]; i--; }
        iv[2 * i] = a; iv[2 * i + 1] = b;
    }
    double x = xa;
    for (int i = 0; i < n && x < xb; i++) {
        if (iv[2 * i + 1] <= x) continue;
        if (iv[2 * i] > x) {
            double e = iv[2 * i] < xb ? iv[2 * i] : xb;
            if (add_span(r, x, e, cmin, cmax)) return -1;
        }
        if (iv[2 * i + 1] > x) x = iv[2 * i + 1];
    }
    if (x < xb) return add_span(r, x, xb, cmin, cmax);
    return 0;
}

static int cmp_i32(const void *a, const void *b) {
    int32_t x = *(const int32_t *)a, y = *(const int32_t *)b;
    return x < y ? -1 : x > y;
}

void ss_raster_bottom_comp(ss_raster *r, double mm) {
    r->comp_rx = mm > 0 ? (int)floor(mm / r->pitch_x + 0.5) : 0;
    r->comp_ry = mm > 0 ? (int)floor(mm / r->pitch_y + 0.5) : 0;
}

void ss_raster_hole_comp(ss_raster *r, double mm, double max_d_mm) {
    r->hc_rx = mm > 0 ? (int)floor(mm / r->pitch_x + 0.5) : 0;
    r->hc_ry = mm > 0 ? (int)floor(mm / r->pitch_y + 0.5) : 0;
    r->hc_max_px = 3.14159265358979 * max_d_mm * max_d_mm / 4 / (r->pitch_x * r->pitch_y);
}

/* the layer in r->out decoded into r->img (npx pixels), and encoded back */
static void out_decode(ss_raster *r, size_t npx) {
    size_t q = 0, px = 0;
    while (q < r->nout && px < npx) {
        uint8_t b0 = r->out[q++]; int t = b0 >> 6;
        int val = t == 0 ? 0 : t == 3 ? 255 : r->out[q++];
        int ls = (b0 >> 4) & 3; uint64_t hi = 0;
        for (int k = 0; k < ls; k++) hi = hi << 8 | r->out[q++];
        uint64_t n = hi << 4 | (b0 & 15);
        if (n > npx - px) n = npx - px;
        memset(r->img + px, val, (size_t)n); px += (size_t)n;
    }
}
static int out_encode(ss_raster *r, size_t npx, double *area_units) {
    r->nout = 0; r->cur = 0; r->run = 0;
    double au = 0;
    for (size_t i = 0; i < npx; ) {
        size_t j = i + 1;
        while (j < npx && r->img[j] == r->img[i]) j++;
        au += (double)r->img[i] * (double)(j - i);
        if (rle_put(r, r->img[i], (uint64_t)(j - i))) return -1;
        i = j;
    }
    if (r->run && rle_emit(r, r->cur, r->run)) return -1;
    *area_units = au;
    return 0;
}

/* elephant-foot compensation: erode the layer's solid (pixels >= 128) by a
 * (2 rx + 1) x (2 ry + 1) box; pixels that stay keep their value, the rest
 * become 0. In place on the decoded image: each row is eroded along x, then a
 * pixel ry rows up is kept when the 2 ry + 1 rows around it all are (a count
 * per column). The layer is encoded again and its area recounted. */
static int bottom_comp(ss_raster *r) {
    const ss_params *p = r->p;
    int W = p->res_x, H = p->res_y, rx = r->comp_rx, ry = r->comp_ry;
    if (!r->cnt && !(r->cnt = malloc((size_t)W * sizeof *r->cnt))) return -1;
    memset(r->cnt, 0, (size_t)W * sizeof *r->cnt);
    uint8_t *keep = malloc((size_t)W);
    if (!keep) return -1;
    int need = 2 * ry + 1;
    for (int y = 0; y < H + ry; y++) {
        if (y < H) {
            /* row y eroded along x: solid runs shrink by rx at both ends */
            const uint8_t *row = r->img + (size_t)y * W;
            memset(keep, 0, (size_t)W);
            int x = 0;
            while (x < W) {
                if (row[x] < 128) { x++; continue; }
                int a = x;
                while (x < W && row[x] >= 128) x++;
                for (int i = a + rx; i < x - rx; i++) keep[i] = 1;
            }
            for (int i = 0; i < W; i++) r->cnt[i] = keep[i] ? (uint16_t)(r->cnt[i] < 65535 ? r->cnt[i] + 1 : 65535) : 0;
        } else {
            memset(r->cnt, 0, (size_t)W * sizeof *r->cnt);
        }
        int yc = y - ry;
        if (yc < 0) continue;
        /* row yc stays where rows yc - ry .. yc + ry were all kept along x; rows
         * yc + 1 .. y are still the originals, and row yc's own erosion was taken */
        uint8_t *out = r->img + (size_t)yc * W;
        for (int i = 0; i < W; i++) if (r->cnt[i] < need) out[i] = 0;
    }
    free(keep);
    return 0;
}

static int64_t hroot(int32_t *par, int64_t i) {
    while (par[i] != i) { par[i] = par[par[i]]; i = par[i]; }
    return i;
}

/* hole compensation: resin cured past the light closes small holes a little, so every enclosed air region of the
 * layer (pixels < 128, 4-connected, not touching the image's edge) of at most hc_max_px pixels grows by a
 * (2 rx + 1) x (2 ry + 1) box: the pixels it covers become 0. Air is found as runs per row joined by
 * union-find with the row above (the lower index becomes the root: one result for any order of work).
 * Larger air (a hollow part's cavity, the space around parts) is left. On the decoded image. */
#define SS_HOLE_MAX_RUNS 4000000
static int hole_comp(ss_raster *r, char *err) {
    const ss_params *p = r->p;
    int W = p->res_x, H = p->res_y;
    r->nh = 0;
    size_t prev0 = 0, prev1 = 0;                 /* runs of the row above */
    for (int y = 0; y < H; y++) {
        const uint8_t *row = r->img + (size_t)y * W;
        size_t cur0 = r->nh;
        int x = 0;
        while (x < W) {
            if (row[x] >= 128) { x++; continue; }
            int a = x;
            while (x < W && row[x] < 128) x++;
            if (r->nh == r->caph) {
                if (r->caph >= SS_HOLE_MAX_RUNS) {
                    snprintf(err, SS_ERRLEN, "hole compensation: a layer has more than %d runs of air; set the resin's holes.comp_mm to 0 for this part", SS_HOLE_MAX_RUNS);
                    return -2;
                }
                size_t nc = r->caph ? r->caph * 2 : 4096;
                if (nc > SS_HOLE_MAX_RUNS) nc = SS_HOLE_MAX_RUNS;
                int32_t *a1 = realloc(r->hy, nc * sizeof *a1); if (!a1) return -1; r->hy = a1;
                int32_t *a2 = realloc(r->hx0, nc * sizeof *a2); if (!a2) return -1; r->hx0 = a2;
                int32_t *a3 = realloc(r->hx1, nc * sizeof *a3); if (!a3) return -1; r->hx1 = a3;
                int32_t *a4 = realloc(r->hpar, nc * sizeof *a4); if (!a4) return -1; r->hpar = a4;
                int64_t *a5 = realloc(r->harea, nc * sizeof *a5); if (!a5) return -1; r->harea = a5;
                uint8_t *a6 = realloc(r->hedge, nc); if (!a6) return -1; r->hedge = a6;
                r->caph = nc;
            }
            size_t k = r->nh++;
            r->hy[k] = y; r->hx0[k] = a; r->hx1[k] = x; r->hpar[k] = (int32_t)k;
            r->harea[k] = 0; r->hedge[k] = 0;
        }
        size_t cur1 = r->nh;
        /* join with the overlapping runs of the row above */
        size_t i = prev0, j = cur0;
        while (i < prev1 && j < cur1) {
            if (r->hx0[i] < r->hx1[j] && r->hx0[j] < r->hx1[i]) {
                int64_t ra = hroot(r->hpar, (int64_t)i), rb = hroot(r->hpar, (int64_t)j);
                if (ra != rb) { if (ra < rb) r->hpar[rb] = (int32_t)ra; else r->hpar[ra] = (int32_t)rb; }
            }
            if (r->hx1[i] < r->hx1[j]) i++; else j++;
        }
        prev0 = cur0; prev1 = cur1;
    }
    if (!r->nh) return 0;
    for (size_t k = 0; k < r->nh; k++) {
        int64_t q = hroot(r->hpar, (int64_t)k);
        r->harea[q] += r->hx1[k] - r->hx0[k];
        if (r->hy[k] == 0 || r->hy[k] == H - 1 || r->hx0[k] == 0 || r->hx1[k] == W) r->hedge[q] = 1;
    }
    int rx = r->hc_rx, ry = r->hc_ry;
    for (size_t k = 0; k < r->nh; k++) {
        int64_t q = hroot(r->hpar, (int64_t)k);
        if (r->hedge[q] || (double)r->harea[q] > r->hc_max_px) continue;
        int y0 = r->hy[k] - ry, y1 = r->hy[k] + ry, x0 = r->hx0[k] - rx, x1 = r->hx1[k] + rx;
        if (y0 < 0) y0 = 0;
        if (y1 > H - 1) y1 = H - 1;
        if (x0 < 0) x0 = 0;
        if (x1 > W) x1 = W;
        for (int y = y0; y <= y1; y++) memset(r->img + (size_t)y * W + x0, 0, (size_t)(x1 - x0));
    }
    return 0;
}

/* exposure matrix: pixel values inside each dimmed area scale by its brightness (rounded). On the encoded layer,
 * run by run (no image: a copy of the compressed layer only), split at rows and at the areas' column edges */
static int dim_areas(ss_raster *r, double *area_units) {
    const ss_params *p = r->p;
    int W = p->res_x, H = p->res_y;
    size_t npx = (size_t)W * H, nd = p->ndims;
    if (nd > 64) nd = 64;
    int bx0[64], bx1[64], by0[64], by1[64], lv[64];
    for (size_t k = 0; k < nd; k++) {
        const double *d = p->dims + 5 * k;
        double a = d[0] / r->pitch_x, b = d[2] / r->pitch_x, c = d[1] / r->pitch_y, e = d[3] / r->pitch_y;
        if (p->flip_cols) { double t = W - b; b = W - a; a = t; }
        if (p->flip_rows) { double t = H - e; e = H - c; c = t; }
        bx0[k] = (int)floor(a); bx1[k] = (int)ceil(b); by0[k] = (int)floor(c); by1[k] = (int)ceil(e);
        if (bx0[k] < 0) bx0[k] = 0;
        if (by0[k] < 0) by0[k] = 0;
        if (bx1[k] > W) bx1[k] = W;
        if (by1[k] > H) by1[k] = H;
        int l = (int)floor(d[4] * 255 + 0.5);
        lv[k] = l < 0 ? 0 : l > 255 ? 255 : l;
    }
    uint8_t *src = malloc(r->nout ? r->nout : 1);
    if (!src) return -1;
    size_t ns = r->nout;
    memcpy(src, r->out, ns);
    r->nout = 0; r->cur = 0; r->run = 0;
    double au = 0;
    size_t q = 0, px = 0;
    int rc = -1;
    while (q < ns && px < npx) {
        uint8_t b0 = src[q++]; int t = b0 >> 6;
        int val = t == 0 ? 0 : t == 3 ? 255 : src[q++];
        int ls = (b0 >> 4) & 3; uint64_t hi = 0;
        for (int k = 0; k < ls; k++) hi = hi << 8 | src[q++];
        uint64_t n = hi << 4 | (b0 & 15);
        if (n > npx - px) n = npx - px;
        if (val == 0) { if (rle_put(r, 0, n)) goto done; px += (size_t)n; continue; }
        while (n > 0) {
            /* the piece of this run in row y from x, up to the row's end or the next area edge */
            int y = (int)(px / (size_t)W), x = (int)(px % (size_t)W);
            int end = W;
            if ((uint64_t)(end - x) > n) end = x + (int)n;
            int v = val;
            for (size_t k = 0; k < nd; k++) {
                if (y < by0[k] || y >= by1[k]) continue;
                if (x < bx0[k]) { if (bx0[k] < end) end = bx0[k]; continue; }
                if (x >= bx1[k]) continue;
                if (bx1[k] < end) end = bx1[k];
                v = (v * lv[k] + 127) / 255;
            }
            uint64_t m = (uint64_t)(end - x);
            au += (double)v * (double)m;
            if (rle_put(r, v, m)) goto done;
            px += (size_t)m; n -= m;
        }
    }
    if (r->run && rle_emit(r, r->cur, r->run)) goto done;
    *area_units = au;
    rc = 0;
done:
    free(src);
    return rc;
}

int ss_raster_layer(ss_raster *r, double z_top, const uint8_t **rle, size_t *len, double *area_mm2, char *err) {
    const ss_params *p = r->p;
    int W = p->res_x, H = p->res_y, S = r->S;
    double zs = z_top - p->layer_mm / 2;
    if (zs < r->last_z) { snprintf(err, SS_ERRLEN, "layers must be rasterized in increasing z"); return -1; }
    r->last_z = zs;
    if (gather(r, zs)) { snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
    r->ncutact = 0;
    for (size_t k = 0; k < p->ncuts; k++) {
        const double *c = p->cuts + 7 * k;
        double z0 = c[2] < c[5] ? c[2] : c[5], z1 = c[2] < c[5] ? c[5] : c[2];
        if (zs >= z0 - c[6] && zs <= z1 + c[6]) r->cutact[r->ncutact++] = k;
    }
    r->nout = 0; r->cur = 0; r->run = 0;
    if (out_reserve(r, 1)) { snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
    double area_units = 0;
    size_t si = 0;
    r->naet = 0;
    if (!r->aet || r->capxs < r->nseg) {
        size_t cap = r->nseg > 1024 ? r->nseg : 1024;
        seg_t **a = realloc(r->aet, cap * sizeof *a);
        if (!a) { snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
        r->aet = a;
        xing_t *x = realloc(r->xs, cap * sizeof *x);
        if (!x) { snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
        r->xs = x; r->capxs = cap;
    }
    int32_t jstart = r->nseg ? r->seg[0].ja : (int32_t)H * S;
    int row_start = jstart / S;
    /* rows before the first segment row: zeros */
    if (rle_put(r, 0, (uint64_t)row_start * W)) goto oom;
    for (int row = row_start; row < H; row++) {
        if (si >= r->nseg && r->naet == 0) { if (rle_put(r, 0, (uint64_t)(H - row) * W)) goto oom; break; }
        int cmin = W, cmax = -1;
        for (int sub = 0; sub < S; sub++) {
            int32_t j = row * S + sub;
            size_t k = 0;
            for (size_t i = 0; i < r->naet; i++) if (r->aet[i]->jb > j) r->aet[k++] = r->aet[i];
            r->naet = k;
            while (si < r->nseg && r->seg[si].ja <= j) r->aet[r->naet++] = &r->seg[si++];
            if (r->naet == 0) continue;
            double ys = (j + 0.5) / S;
            for (size_t i = 0; i < r->naet; i++) {
                seg_t *s = r->aet[i];
                r->xs[i].x = s->x0 + (ys - s->y0) * s->dxdy;
                r->xs[i].wind = s->wind;
            }
            /* crossings are nearly sorted from the previous sub-row: insertion sort
             * (elements that compare equal are interchangeable, so the result is the
             * same as any other correct sort) */
            for (size_t a = 1; a < r->naet; a++) {
                xing_t t = r->xs[a]; seg_t *ts = r->aet[a]; size_t b = a;
                while (b > 0 && cmp_xing(&r->xs[b - 1], &t) > 0) { r->xs[b] = r->xs[b - 1]; r->aet[b] = r->aet[b - 1]; b--; }
                r->xs[b] = t; r->aet[b] = ts;    /* keep the edge table in x order for the next sub-row */
            }
            int w = 0; double start = 0;
            for (size_t i = 0; i < r->naet; i++) {
                int was = w; w += r->xs[i].wind;
                if (was == 0 && w != 0) start = r->xs[i].x;
                else if (was != 0 && w == 0 && add_span_cut(r, start, r->xs[i].x, ys, zs, &cmin, &cmax)) goto oom;
            }
        }
        if (cmax < 0) { r->ncols = 0; if (rle_put(r, 0, (uint64_t)W)) goto oom; continue; }
        if (cmax >= W) cmax = W - 1;
        if (rle_put(r, 0, (uint64_t)cmin)) goto oom;
        /* walk the touched columns in order; between them the value is constant */
        SS_QSORT(r->cols, r->ncols, sizeof *r->cols, cmp_i32);
        int32_t run = 0;
        int32_t full = S * 256;
        int c = cmin;
        size_t k = 0;
        while (c <= cmax) {
            while (k < r->ncols && r->cols[k] < c) k++;
            int next = (k < r->ncols && r->cols[k] <= cmax) ? r->cols[k] : cmax + 1;
            if (next == c) {                     /* a touched column: one pixel */
                run += r->diff[c];
                int32_t v = r->acc[c] + run;
                int g = (int)(((int64_t)v * 255 + full / 2) / full);
                if (g < 0) g = 0;
                if (g > 255) g = 255;
                if (S == 1) g = g >= 128 ? 255 : 0;
                area_units += g;
                if (rle_put(r, g, 1)) goto oom;
                c++;
            } else {                             /* columns c..next-1: acc = diff = 0 */
                int g = (int)(((int64_t)run * 255 + full / 2) / full);
                if (g < 0) g = 0;
                if (g > 255) g = 255;
                if (S == 1) g = g >= 128 ? 255 : 0;
                area_units += (double)g * (next - c);
                if (rle_put(r, g, (uint64_t)(next - c))) goto oom;
                c = next;
            }
        }
        for (size_t q = 0; q < r->ncols; q++) {
            int32_t cc = r->cols[q];
            if (cc <= W + 1) { r->acc[cc] = 0; r->diff[cc] = 0; }
        }
        r->ncols = 0;
        if (rle_put(r, 0, (uint64_t)(W - 1 - cmax))) goto oom;
    }
    if (r->run && rle_emit(r, r->cur, r->run)) goto oom;
    {
        int bot = (r->comp_rx > 0 || r->comp_ry > 0) && z_top <= p->bottom_layers * p->layer_mm + 1e-9;
        int hole = r->hc_rx > 0 || r->hc_ry > 0;
        if (bot || hole) {
            size_t npx = (size_t)W * p->res_y;
            if (!r->img && !(r->img = malloc(npx))) goto oom;
            out_decode(r, npx);
            if (hole) { int hr = hole_comp(r, err); if (hr == -2) return -1; if (hr) goto oom; }
            if (bot && bottom_comp(r)) goto oom;
            if (out_encode(r, npx, &area_units)) goto oom;
        }
    }
    if (p->ndims && z_top > p->dim_from_mm + 1e-9) {
        if (dim_areas(r, &area_units)) goto oom;
    }
    *rle = r->out; *len = r->nout;
    if (area_mm2) *area_mm2 = area_units / 255.0 * r->pitch_x * r->pitch_y;
    return 0;
oom:
    snprintf(err, SS_ERRLEN, "out of memory");
    return -1;
}
