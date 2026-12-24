/* Thin walls (M11, also a risk for every part): solid thinner than min_mm.
 *
 * The part is cut into layers of cell_mm (the real rasterizer, one sample per
 * cell) and streamed bottom up, one plane at a time:
 *  - across the layers (xy): a 2-D opening by a disc of min_mm/2 (exact
 *    Euclidean distances, separable squared transform). Solid it removes is
 *    thinner than min_mm, or a rounded-off convex corner; a piece (4-connected)
 *    counts as a wall only when it has air on both sides along x or along y
 *    (a corner sliver has air on two sides at a right angle);
 *  - along z: a solid run with air below and above shorter than min_mm (a thin
 *    floor, roof or flange), marked in the layer where it ends.
 * Each piece in a layer is one spot: its box, cells and thinnest estimate.
 * Spots are listed bottom up; the caller groups them across layers.
 * Accurate to about a cell. Deterministic: fixed scan orders, integer math. */
#include "stlslice.h"
#include "internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void edt1(int32_t *f, size_t st, int n, int32_t *d, int *v, double *zb) {
    const int32_t INF = 1 << 30;
    int k = -1;
    for (int q = 0; q < n; q++) {
        int32_t fq = f[(size_t)q * st];
        if (fq >= INF) continue;
        if (k < 0) { k = 0; v[0] = q; zb[0] = -1e300; zb[1] = 1e300; continue; }
        double s;
        for (;;) {
            int p = v[k];
            s = (((double)fq + (double)q * q) - ((double)f[(size_t)p * st] + (double)p * p)) / (2.0 * (q - p));
            if (s <= zb[k]) k--; else break;
        }
        k++; v[k] = q; zb[k] = s; zb[k + 1] = 1e300;
    }
    if (k < 0) { for (int q = 0; q < n; q++) d[q] = INF; }
    else {
        int j = 0;
        for (int q = 0; q < n; q++) {
            while (zb[j + 1] < q) j++;
            int p = v[j];
            int64_t dd = (int64_t)(q - p) * (q - p) + f[(size_t)p * st];
            d[q] = dd >= INF ? INF : (int32_t)dd;
        }
    }
    for (int q = 0; q < n; q++) f[(size_t)q * st] = d[q];
}

/* squared distance of every cell to the nearest seed (f: 0 at seeds, INF elsewhere) */
static void edt2(int32_t *f, int gw, int gh, int32_t *d, int *v, double *zb) {
    for (int y = 0; y < gh; y++) edt1(f + (size_t)y * gw, 1, gw, d, v, zb);
    for (int x = 0; x < gw; x++) edt1(f + x, (size_t)gw, gh, d, v, zb);
}

int ss_thin_walls(const ss_mesh *m0, double min_mm, double cell_mm, size_t max_cells, ss_thin_spot **out, size_t *nout,
                  ss_thin_info *info, char *err) {
    memset(info, 0, sizeof *info);
    *out = NULL; *nout = 0;
    double dx = m0->max[0] - m0->min[0], dy = m0->max[1] - m0->min[1], dz = m0->max[2] - m0->min[2];
    double c = cell_mm > 0 ? cell_mm : min_mm / 6;
    if (c < 0.05) c = 0.05;
    /* the whole grid within max_cells: coarser when the part is large */
    double cmin = cbrt((dx + 1) * (dy + 1) * (dz + 1) / (double)max_cells);
    if (c < cmin) c = ceil(cmin * 1000) / 1000;
    info->cell_mm = c;
    double ox = m0->min[0] - 2 * c, oy = m0->min[1] - 2 * c, oz = m0->min[2] - 2 * c;
    int gw = (int)ceil((m0->max[0] - ox) / c) + 2, gh = (int)ceil((m0->max[1] - oy) / c) + 2, gd = (int)ceil((m0->max[2] - oz) / c) + 2;
    size_t plane = (size_t)gw * gh;
    int nmax = gw > gh ? gw : gh;
    ss_mesh m; memset(&m, 0, sizeof m);
    ss_raster *r = NULL;
    uint8_t *img = malloc(plane), *thin = malloc(plane);
    int32_t *f = malloc(plane * sizeof *f), *e = malloc(plane * sizeof *e), *run = calloc(plane, sizeof *run);
    int32_t *lab = malloc(plane * sizeof *lab), *stack = malloc(plane * sizeof *stack);
    int32_t *d = malloc((size_t)nmax * sizeof *d); int *v = malloc((size_t)nmax * sizeof *v);
    double *zb = malloc(((size_t)nmax + 1) * sizeof *zb);
    ss_thin_spot *sp = NULL; size_t ns = 0, cap = 0;
    int rc = -1;
    if (!img || !thin || !f || !e || !run || !lab || !stack || !d || !v || !zb) { snprintf(err, SS_ERRLEN, "out of memory (thin walls)"); goto done; }
    if (ss_mesh_append(&m, m0, err)) goto done;
    ss_mesh_translate(&m, -ox, -oy, -oz);
    ss_params p; ss_params_default_saturn4(&p);
    p.res_x = gw; p.res_y = gh; p.size_x = gw * c; p.size_y = gh * c;
    p.flip_rows = p.flip_cols = 0; p.aa_level = 1; p.layer_mm = c;
    r = ss_raster_new(&m, &p, err);
    if (!r) goto done;
    const int32_t INF = 1 << 30;
    /* the disc (radius R cells): a wall of n cells has its middle cell at centre distance (n + 1) / 2 from air
     * (n odd; n / 2 + ... for n even, a cell less): a cell is a centre when 2 sqrt(f) - 1 >= 2 R - 1, i.e. f >= R^2,
     * so walls of at least min_mm - one cell pass; a centre covers the cells within R + 1/4 of it */
    double R = min_mm / 2 / c;
    int32_t e2 = (int32_t)ceil(R * R - 1e-9);
    int32_t c2 = (int32_t)floor((R + 0.25) * (R + 0.25) + 1e-9);
    int zrun = (int)ceil(min_mm / c - 1e-9);         /* a z run of fewer cells is thin */
    double zsheet = (min_mm / c) * (min_mm / c) / 4;   /* inner cells a thin sheet has at least */
    static const int dx4[4] = {1, -1, 0, 0}, dy4[4] = {0, 0, 1, -1};
    for (int z = 0; z < gd; z++) {
        const uint8_t *rle; size_t len;
        if (ss_raster_layer(r, (z + 1) * c, &rle, &len, NULL, err)) goto done;
        memset(img, 0, plane);
        if (ss_decode_binary(rle, len, img, plane)) { snprintf(err, SS_ERRLEN, "thin walls: bad layer %d", z); goto done; }
        int any = 0;
        for (size_t q = 0; q < plane; q++) if (img[q]) { any = 1; break; }
        memset(thin, 0, plane);
        if (any) {
            /* distance of each solid cell to air */
            for (size_t q = 0; q < plane; q++) f[q] = img[q] ? INF : 0;
            edt2(f, gw, gh, d, v, zb);
            /* the centres, then the cells within the disc of one */
            for (size_t q = 0; q < plane; q++) e[q] = img[q] && f[q] >= e2 ? 0 : INF;
            edt2(e, gw, gh, d, v, zb);
            for (size_t q = 0; q < plane; q++) if (img[q] && e[q] > c2) thin[q] = 1;
        }
        /* z runs that end here (this layer is air above them); e now holds the length of a thin run that ended */
        for (size_t q = 0; q < plane; q++) {
            e[q] = 0;
            if (img[q]) { run[q]++; continue; }
            if (run[q] > 0 && run[q] < zrun) { thin[q] |= 2; e[q] = run[q]; }
            run[q] = 0;
        }
        /* pieces of each kind in this layer */
        for (int kind = 1; kind <= 2; kind++) {
            memset(lab, 0, plane * sizeof *lab);
            int32_t id = 0;
            for (size_t q0 = 0; q0 < plane; q0++) {
                if (!(thin[q0] & kind) || lab[q0]) continue;
                id++;
                size_t sn = 0; int x0 = gw, y0 = gh, x1 = -1, y1 = -1; size_t cells = 0;
                int air[4] = {0, 0, 0, 0}; int32_t fmax = 0, rmin = INT32_MAX; size_t inner = 0;
                lab[q0] = id; stack[sn++] = (int32_t)q0;
                while (sn) {
                    size_t q = (size_t)stack[--sn]; cells++;
                    int x = (int)(q % gw), y = (int)(q / gw);
                    if (x < x0) x0 = x;
                    if (x > x1) x1 = x;
                    if (y < y0) y0 = y;
                    if (y > y1) y1 = y;
                    if (kind == 1) { if (f[q] > fmax) fmax = f[q]; }
                    else if (e[q] < rmin) rmin = e[q];
                    if (x > 0 && y > 0 && x < gw - 1 && y < gh - 1 && (thin[q - 1] & kind) && (thin[q + 1] & kind) && (thin[q - gw] & kind) && (thin[q + gw] & kind)) inner++;
                    for (int k = 0; k < 4; k++) {
                        int X = x + dx4[k], Y = y + dy4[k];
                        if (X < 0 || Y < 0 || X >= gw || Y >= gh) continue;
                        size_t s = (size_t)Y * gw + X;
                        if (kind == 1 && !img[s]) air[k] = 1;
                        if ((thin[s] & kind) && !lab[s]) { lab[s] = id; stack[sn++] = (int32_t)s; }
                    }
                }
                if (kind == 1 && !((air[0] && air[1]) || (air[2] && air[3]))) continue;
                /* along z, a sheet: a piece only a cell or two wide is where a curved side turns (short vertical chords) */
                if (kind == 2 && (double)inner < zsheet) continue;
                if (ns == cap) {
                    size_t nc = cap ? cap * 2 : 256;
                    ss_thin_spot *t = realloc(sp, nc * sizeof *t);
                    if (!t) { snprintf(err, SS_ERRLEN, "out of memory (thin walls)"); goto done; }
                    sp = t; cap = nc;
                }
                ss_thin_spot *s = sp + ns++;
                s->kind = kind; s->layer = z;
                s->x0 = ox + x0 * c; s->y0 = oy + y0 * c; s->x1 = ox + (x1 + 1) * c; s->y1 = oy + (y1 + 1) * c;
                s->z = oz + (z + 0.5) * c;
                s->cells = cells;
                /* thickness: across the layer from the deepest cell (to a cell); along z, the shortest run */
                s->t_mm = kind == 1 ? (2 * sqrt((double)fmax) - 1) * c : rmin * c;
                if (kind == 2) s->z = oz + (z - rmin / 2.0) * c;
                if (kind == 1) { info->xy_mm3 += cells * c * c * c; info->xy_spots++; }
                else { info->z_mm2 += cells * c * c; info->z_spots++; }
            }
        }
    }
    rc = 0;
done:
    if (r) ss_raster_free(r);
    ss_mesh_free(&m);
    free(img); free(thin); free(f); free(e); free(run); free(lab); free(stack); free(d); free(v); free(zb);
    if (rc) { free(sp); return rc; }
    *out = sp; *nout = ns;
    return 0;
}
