/* Orientation analysis (PLAN.md §5.3, M3): evaluate one candidate rotation of
 * a mesh for bottom-up printing on a coarse voxel grid.
 *
 * The grid is built with the real rasterizer (binary, one sample per cell), so
 * what is analysed is what would be sliced. Per coarse layer n (the one
 * against the FEP):
 *   - islands: solid components (8-connected) with no solid directly below;
 *     they cannot print without supports.
 *   - suction cups: air in layer n that is not connected to the outside
 *     through layers <= n (the plate counts as a wall). Its area is pulled on
 *     at every peel.
 *   - peel load: solid area + cup area.
 * After the last layer: trapped resin = air with no path to the outside in 3D
 * (the top is open to the vat, the plate is a wall). It needs drain holes.
 * Faces give the overhang and "ceiling" areas.
 *
 * Everything is deterministic: fixed cell size from the mesh's diagonal, fixed
 * scan orders; several rotations may run in threads (ss_orient_eval_many),
 * each on its own grid. */
#include "stlslice.h"
#include "internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <pthread.h>

#define SS_STAIR_FLAT 0.99996   /* |n_z| above this (within 0.5 deg of flat) prints without steps */

void ss_orient_opts_default(ss_orient_opts *o) {
    o->cell_mm = 0;            /* auto */
    o->min_cell_mm = 0.25;
    o->max_cells = 8000000;
    o->overhang_deg = 45;
    o->ceiling_deg = 15;
    o->cantilever_mm = 3.0;    /* the whistle printed fine with 2.6 mm (PLAN.md §13) */
    o->base_zone_mm = 1.0;
    o->slope_deg = 25;
    o->slope_window_mm = 2.0;
    o->use_origin = 0; o->origin_x = o->origin_y = 0;
    o->cuts = NULL; o->ncuts = 0;
}

/* cell size from the mesh diagonal, so every rotation of a mesh uses the same grid pitch */
double ss_orient_cell(const ss_mesh *m, const ss_orient_opts *o) {
    if (o->cell_mm > 0) return o->cell_mm;
    double dx = m->max[0] - m->min[0], dy = m->max[1] - m->min[1], dz = m->max[2] - m->min[2];
    double diag = sqrt(dx * dx + dy * dy + dz * dz);
    double c = diag / cbrt((double)o->max_cells);
    c = ceil(c * 100) / 100;   /* round up to 0.01 mm so the pitch is a stable number */
    return c < o->min_cell_mm ? o->min_cell_mm : c;
}

static void tri_normal(const double *t, double n[3], double *area) {
    double ux = t[3] - t[0], uy = t[4] - t[1], uz = t[5] - t[2];
    double vx = t[6] - t[0], vy = t[7] - t[1], vz = t[8] - t[2];
    n[0] = uy * vz - uz * vy; n[1] = uz * vx - ux * vz; n[2] = ux * vy - uy * vx;
    double l = sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
    *area = l / 2;
    if (l > 0) { n[0] /= l; n[1] /= l; n[2] /= l; }
}

/* decode a binary raster layer (types 0 and 3 only; 1 = grey, treated by >= 128) into g */
int ss_decode_binary(const uint8_t *rle, size_t len, uint8_t *g, size_t npx) {
    size_t q = 0, px = 0;
    while (q < len) {
        uint8_t b0 = rle[q++]; int t = b0 >> 6, val;
        if (t == 2) return -1;
        val = t == 0 ? 0 : t == 3 ? 255 : (q < len ? rle[q++] : 0);
        int ls = (b0 >> 4) & 3; uint64_t hi = 0;
        for (int k = 0; k < ls; k++) { if (q >= len) return -1; hi = hi << 8 | rle[q++]; }
        uint64_t n = hi << 4 | (b0 & 15);
        if (px + n > npx) return -1;
        if (val >= 128) memset(g + px, 1, (size_t)n);
        px += (size_t)n;
    }
    return px == npx ? 0 : -1;
}

/* 3-4 chamfer distance (straight line) from every cell to the nearest seed; INF if none */
int ss_chamfer(int32_t *dist, int gw, int gh) {
    const int32_t INF = INT32_MAX / 2;
    int any = 0;
    for (size_t q = 0; q < (size_t)gw * gh; q++) if (!dist[q]) { any = 1; break; }
    if (!any) return 0;
    for (int y = 0; y < gh; y++) for (int x = 0; x < gw; x++) {
        int32_t *d = &dist[(size_t)y * gw + x];
        if (x > 0 && d[-1] + 3 < *d) *d = d[-1] + 3;
        if (y > 0) {
            const int32_t *u = d - gw;
            if (u[0] + 3 < *d) *d = u[0] + 3;
            if (x > 0 && u[-1] + 4 < *d) *d = u[-1] + 4;
            if (x < gw - 1 && u[1] + 4 < *d) *d = u[1] + 4;
        }
    }
    for (int y = gh - 1; y >= 0; y--) for (int x = gw - 1; x >= 0; x--) {
        int32_t *d = &dist[(size_t)y * gw + x];
        if (x < gw - 1 && d[1] + 3 < *d) *d = d[1] + 3;
        if (y < gh - 1) {
            const int32_t *u = d + gw;
            if (u[0] + 3 < *d) *d = u[0] + 3;
            if (x < gw - 1 && u[1] + 4 < *d) *d = u[1] + 4;
            if (x > 0 && u[-1] + 4 < *d) *d = u[-1] + 4;
        }
    }
    (void)INF;
    return 1;
}

int ss_orient_eval(const ss_mesh *m0, const double rot[9], const ss_orient_opts *o,
                   ss_orient_metrics *out, char *err) {
    memset(out, 0, sizeof *out);
    double cell = ss_orient_cell(m0, o);
    ss_mesh m; memset(&m, 0, sizeof m);
    if (ss_mesh_append(&m, m0, err)) return -1;
    if (rot) ss_mesh_rotate(&m, rot);
    /* one cell of air around in x/y (or the grid given), z from 0 */
    if (o->use_origin) {
        if (o->origin_x > m.min[0] - cell * 0.5 || o->origin_y > m.min[1] - cell * 0.5) {
            ss_mesh_free(&m); snprintf(err, SS_ERRLEN, "orientation grid origin is not outside the mesh"); return -1;
        }
    }
    double tx = o->use_origin ? -o->origin_x : cell - m.min[0], ty = o->use_origin ? -o->origin_y : cell - m.min[1], tz = -m.min[2];
    ss_mesh_translate(&m, tx, ty, tz);
    double *cuts = NULL;
    if (o->ncuts) {
        cuts = malloc(o->ncuts * 7 * sizeof *cuts);
        if (!cuts) { ss_mesh_free(&m); snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
        for (size_t k = 0; k < o->ncuts; k++) {
            const double *c = o->cuts + 7 * k; double *d = cuts + 7 * k;
            d[0] = c[0] + tx; d[1] = c[1] + ty; d[2] = c[2] + tz; d[3] = c[3] + tx; d[4] = c[4] + ty; d[5] = c[5] + tz; d[6] = c[6];
        }
    }
    double H = m.max[2];
    int gw = (int)ceil((m.max[0] + cell) / cell), gh = (int)ceil((m.max[1] + cell) / cell);
    int nz = (int)ceil(H / cell); if (nz < 1) nz = 1;
    int gd = nz + 1;                                  /* one open air layer on top */
    size_t plane = (size_t)gw * gh, N = plane * gd;
    out->cell_mm = cell; out->height_mm = H;
    out->size_x = m.max[0] - m.min[0]; out->size_y = m.max[1] - m.min[1];
    if (N > o->max_cells * 2 + plane * 4) {
        ss_mesh_free(&m); free(cuts);
        snprintf(err, SS_ERRLEN, "orientation grid too large (%zu cells)", N);
        return -1;
    }

    /* faces: overhang and ceiling areas (not counting faces resting on the plate) */
    double c_over = cos(o->overhang_deg * M_PI / 180), c_ceil = cos(o->ceiling_deg * M_PI / 180);
    for (size_t i = 0; i < m.ntri; i++) {
        const double *t = m.v + i * 9; double n[3], a;
        tri_normal(t, n, &a);
        if (fabs(n[2]) < SS_STAIR_FLAT) out->stair_mm2 += a * fabs(n[2]);
        if (n[2] >= -c_over) continue;
        double zt = t[2] > t[5] ? t[2] : t[5]; if (t[8] > zt) zt = t[8];
        if (zt < cell * 0.5) continue;                /* on the plate */
        double ap = a * -n[2];                        /* projected (down-facing) area */
        out->overhang_mm2 += ap;
        if (n[2] < -c_ceil) out->ceiling_mm2 += ap;
    }

    uint8_t *g = calloc(N, 1), *vent = calloc(N, 1), *lab = calloc(plane, 1);
    int32_t *stack = malloc(N * sizeof *stack);
    int32_t *dist = malloc(plane * sizeof *dist);
    ss_params p; ss_params_default_saturn4(&p);
    p.res_x = gw; p.res_y = gh; p.size_x = gw * cell; p.size_y = gh * cell;
    p.flip_rows = p.flip_cols = 0; p.aa_level = 1; p.layer_mm = cell;
    p.cuts = cuts; p.ncuts = o->ncuts;
    ss_raster *r = (g && vent && lab && stack && dist) ? ss_raster_new(&m, &p, err) : NULL;
    if (!r) {
        if (!(g && vent && lab && stack && dist)) snprintf(err, SS_ERRLEN, "out of memory (orientation grid)");
        free(g); free(vent); free(lab); free(stack); free(dist); ss_mesh_free(&m); free(cuts);
        return -1;
    }
    for (int z = 0; z < nz; z++) {
        const uint8_t *rle; size_t len;
        if (ss_raster_layer(r, (z + 1) * cell, &rle, &len, NULL, err)) goto fail;
        if (ss_decode_binary(rle, len, g + (size_t)z * plane, plane)) { snprintf(err, SS_ERRLEN, "orientation: bad raster layer %d", z); goto fail; }
    }
    ss_raster_free(r); r = NULL;

    double a1 = cell * cell;
    static const int dx6[6] = {1, -1, 0, 0, 0, 0}, dy6[6] = {0, 0, 1, -1, 0, 0}, dz6[6] = {0, 0, 0, 0, 1, -1};
    for (int n = 0; n < nz; n++) {
        const uint8_t *L = g + (size_t)n * plane;
        /* vent: seed from the outer ring of layer n and from vented air below, flood within z <= n */
        int sp = 0;
        for (int y = 0; y < gh; y++) for (int x = 0; x < gw; x++) {
            size_t i = (size_t)n * plane + (size_t)y * gw + x;
            if (g[i] || vent[i]) continue;
            if (x == 0 || y == 0 || x == gw - 1 || y == gh - 1 || (n > 0 && vent[i - plane])) { vent[i] = 1; stack[sp++] = (int32_t)i; }
        }
        while (sp) {
            size_t i = (size_t)stack[--sp]; int z = (int)(i / plane), rr = (int)(i % plane), y = rr / gw, x = rr % gw;
            for (int k = 0; k < 6; k++) {
                int X = x + dx6[k], Y = y + dy6[k], Z = z + dz6[k];
                if (X < 0 || Y < 0 || X >= gw || Y >= gh || Z < 0 || Z > n) continue;
                size_t j = (size_t)Z * plane + (size_t)Y * gw + X;
                if (g[j] || vent[j]) continue;
                vent[j] = 1; stack[sp++] = (int32_t)j;
            }
        }
        double solid = 0, cup = 0;
        for (size_t q = 0; q < plane; q++) {
            if (L[q]) solid += a1;
            else if (!vent[(size_t)n * plane + q]) cup += a1;
        }
        if (n == 0) out->base_area_mm2 = solid;
        if (solid > out->max_solid_mm2) out->max_solid_mm2 = solid;
        if (cup > 0) {
            if (out->cup_z1_mm == 0) out->cup_z0_mm = n * cell;
            out->cup_z1_mm = (n + 1) * cell;
            out->cup_mm3 += cup * cell;
        }
        if (cup > out->max_cup_mm2) { out->max_cup_mm2 = cup; out->max_cup_z_mm = (n + 0.5) * cell; }
        if (solid + cup > out->peak_load_mm2) { out->peak_load_mm2 = solid + cup; out->peak_load_z_mm = (n + 0.5) * cell; }

        if (n == 0) continue;
        /* cantilever: distance from each new solid cell of layer n to the nearest
         * cell that is solid in both n and n-1 (a ledge or ceiling reach) */
        {
            const uint8_t *B = g + (size_t)(n - 1) * plane;
            const int32_t INF = INT32_MAX / 2;
            for (size_t q = 0; q < plane; q++) dist[q] = (L[q] && B[q]) ? 0 : INF;
            if (ss_chamfer(dist, gw, gh)) {
                double lim = o->cantilever_mm / cell * 3;
                for (size_t q = 0; q < plane; q++) {
                    if (!L[q] || B[q] || dist[q] >= INF) continue;
                    double dmm = dist[q] / 3.0 * cell;
                    if (n * cell >= o->base_zone_mm && dmm > out->max_cantilever_mm) out->max_cantilever_mm = dmm;
                    if (dist[q] > lim) {
                        if (n * cell < o->base_zone_mm) out->base_pocket_mm2 += a1;   /* roof of a pocket at the plate */
                        else out->unsupported_mm2 += a1;
                    }
                }
            }
        }
        /* shallow slopes: compared with the layer slope_window_mm lower, new solid
         * further out than window * cot(slope_deg) is an overhang shallower than
         * slope_deg (a long one, which the per-layer reach cannot see) */
        {
            int k = (int)ceil(o->slope_window_mm / cell - 1e-9); if (k < 1) k = 1;
            int nb = n - k < 0 ? 0 : n - k;
            const uint8_t *B = g + (size_t)nb * plane;
            const int32_t INF = INT32_MAX / 2;
            /* from any solid in the lower layer, not only what is still solid here: a thin strut at 55 deg moves
             * further than its own width over the window, but its slope is steep */
            for (size_t q = 0; q < plane; q++) dist[q] = B[q] ? 0 : INF;
            if (ss_chamfer(dist, gw, gh)) {
                double lim_mm = (n - nb) * cell / tan(o->slope_deg * M_PI / 180);
                double lim = lim_mm / cell * 3;
                for (size_t q = 0; q < plane; q++) {
                    if (!L[q] || B[q] || dist[q] >= INF) continue;
                    if (dist[q] > lim) out->shallow_mm2 += a1 / (n - nb);   /* each cell is seen by up to k windows */
                }
            }
        }
        /* islands in layer n (n >= 1): 8-connected solid components with no solid below */
        memset(lab, 0, plane);
        for (size_t q = 0; q < plane; q++) {
            if (!L[q] || lab[q]) continue;
            int sp2 = 0, touches = 0; double a = 0, sx = 0, sy = 0;
            lab[q] = 1; stack[sp2++] = (int32_t)q;
            while (sp2) {
                size_t j = (size_t)stack[--sp2]; int y = (int)(j / gw), x = (int)(j % gw);
                a += a1; sx += x; sy += y;
                if (g[(size_t)(n - 1) * plane + j]) touches = 1;
                for (int ddy = -1; ddy <= 1; ddy++) for (int ddx = -1; ddx <= 1; ddx++) {
                    int X = x + ddx, Y = y + ddy;
                    if (X < 0 || Y < 0 || X >= gw || Y >= gh) continue;
                    size_t k = (size_t)Y * gw + X;
                    if (L[k] && !lab[k]) { lab[k] = 1; stack[sp2++] = (int32_t)k; }
                }
            }
            if (touches) continue;
            if (out->islands < SS_ORIENT_MAX_ISLANDS) {
                ss_island *is = &out->island[out->islands];
                double cnt = a / a1;
                is->z_mm = n * cell; is->area_mm2 = a;
                /* centroid in the rotated part frame, from its bbox min (the grid has one cell of margin) */
                is->x_mm = (sx / cnt + 0.5) * cell - cell;
                is->y_mm = (sy / cnt + 0.5) * cell - cell;
            }
            out->islands++; out->island_mm2 += a;
        }
    }

    /* trapped resin: air not reachable in 3D from the sides or the open top (the plate is a wall) */
    memset(vent, 0, N);
    int sp = 0;
    for (size_t i = 0; i < N; i++) {
        if (g[i]) continue;
        int z = (int)(i / plane), rr = (int)(i % plane), y = rr / gw, x = rr % gw;
        if (x == 0 || y == 0 || x == gw - 1 || y == gh - 1 || z == gd - 1) { vent[i] = 1; stack[sp++] = (int32_t)i; }
    }
    while (sp) {
        size_t i = (size_t)stack[--sp]; int z = (int)(i / plane), rr = (int)(i % plane), y = rr / gw, x = rr % gw;
        for (int k = 0; k < 6; k++) {
            int X = x + dx6[k], Y = y + dy6[k], Z = z + dz6[k];
            if (X < 0 || Y < 0 || X >= gw || Y >= gh || Z < 0 || Z >= gd) continue;
            size_t j = (size_t)Z * plane + (size_t)Y * gw + X;
            if (g[j] || vent[j]) continue;
            vent[j] = 1; stack[sp++] = (int32_t)j;
        }
    }
    for (size_t i = 0; i < N; i++) if (!g[i] && !vent[i]) out->trapped_mm3 += a1 * cell;

    free(g); free(vent); free(lab); free(stack); free(dist); ss_mesh_free(&m); free(cuts);
    return 0;
fail:
    if (r) ss_raster_free(r);
    free(g); free(vent); free(lab); free(stack); free(dist); ss_mesh_free(&m); free(cuts);
    return -1;
}

/* ---- flat faces: candidate "down" directions ---- */
typedef struct { int32_t k[3]; double area, n[3]; } nbin;
static int cmp_bin_key(const void *a, const void *b) {
    const nbin *x = a, *y = b;
    for (int i = 0; i < 3; i++) if (x->k[i] != y->k[i]) return x->k[i] < y->k[i] ? -1 : 1;
    return 0;
}
static int cmp_bin_area(const void *a, const void *b) {
    const nbin *x = a, *y = b;
    if (x->area != y->area) return x->area > y->area ? -1 : 1;
    return cmp_bin_key(a, b);
}

int ss_mesh_flat_faces(const ss_mesh *m, int k, double *dirs, double *contact, int *found, char *err) {
    *found = 0;
    if (m->ntri == 0) return 0;
    nbin *b = malloc(m->ntri * sizeof *b);
    if (!b) { snprintf(err, SS_ERRLEN, "out of memory (flat faces)"); return -1; }
    size_t nb = 0;
    for (size_t i = 0; i < m->ntri; i++) {
        double n[3], a; tri_normal(m->v + i * 9, n, &a);
        if (a <= 0) continue;
        nbin *e = &b[nb++];
        for (int j = 0; j < 3; j++) { e->k[j] = (int32_t)lround(n[j] * 60); e->n[j] = n[j] * a; }
        e->area = a;
    }
    SS_QSORT(b, nb, sizeof *b, cmp_bin_key);
    size_t w = 0;
    for (size_t i = 0; i < nb; i++) {
        if (w && !cmp_bin_key(&b[w - 1], &b[i])) {
            b[w - 1].area += b[i].area;
            for (int j = 0; j < 3; j++) b[w - 1].n[j] += b[i].n[j];
        } else b[w++] = b[i];
    }
    SS_QSORT(b, w, sizeof *b, cmp_bin_area);
    size_t top = w < 32 ? w : 32;
    double cosd = cos(3 * M_PI / 180);
    for (size_t i = 0; i < top && *found < k; i++) {
        double d[3] = { b[i].n[0], b[i].n[1], b[i].n[2] };
        double l = sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
        if (l <= 0) continue;
        for (int j = 0; j < 3; j++) d[j] /= l;
        /* contact: faces facing d that lie on the extreme plane along d */
        double ext = -1e300;
        for (size_t t = 0; t < m->ntri * 3; t++) {
            const double *v = m->v + t * 3; double s = v[0] * d[0] + v[1] * d[1] + v[2] * d[2];
            if (s > ext) ext = s;
        }
        double c = 0;
        for (size_t t = 0; t < m->ntri; t++) {
            const double *tv = m->v + t * 9; double n[3], a; tri_normal(tv, n, &a);
            if (n[0] * d[0] + n[1] * d[1] + n[2] * d[2] < cosd) continue;
            int on = 1;
            for (int q = 0; q < 3; q++) { const double *v = tv + q * 3; if (ext - (v[0] * d[0] + v[1] * d[1] + v[2] * d[2]) > 0.05) { on = 0; break; } }
            if (on) c += a;
        }
        if (c < 1.0) continue;
        int dup = 0;
        for (int f = 0; f < *found; f++)
            if (dirs[f * 3] * d[0] + dirs[f * 3 + 1] * d[1] + dirs[f * 3 + 2] * d[2] > cosd) { dup = 1; break; }
        if (dup) continue;
        for (int j = 0; j < 3; j++) dirs[*found * 3 + j] = d[j];
        contact[*found] = c;
        (*found)++;
    }
    free(b);
    return 0;
}

/* ss_orient_eval for n rotations (9 doubles each; NULL = all as is) in up to
 * `threads` threads; each result depends only on its rotation, so the output
 * is the same for any thread count. On failure the first failing rotation's
 * error is returned. */
typedef struct {
    const ss_mesh *m; const double *rots; const ss_orient_opts *o; ss_orient_metrics *out;
    size_t n, next; int *rc; char (*errs)[SS_ERRLEN]; pthread_mutex_t *mu;
} oe_job;

static void *oe_work(void *arg) {
    oe_job *j = arg;
    for (;;) {
        if (pthread_mutex_lock(j->mu) != 0) return NULL;      /* the caller marks what is left as failed */
        size_t i = j->next++;
        if (pthread_mutex_unlock(j->mu) != 0) return NULL;
        if (i >= j->n) return NULL;
        j->rc[i] = ss_orient_eval(j->m, j->rots ? j->rots + 9 * i : NULL, j->o, j->out + i, j->errs[i]);
    }
}

#define SS_ORIENT_MEM_BYTES (768.0 * 1024 * 1024)

int ss_orient_eval_many(const ss_mesh *m, const double *rots, size_t n, const ss_orient_opts *o,
                        ss_orient_metrics *out, int threads, char *err) {
    if (n == 0) return 0;
    int T = threads < 1 ? 1 : threads > SS_MAX_THREADS ? SS_MAX_THREADS : threads;
    if ((size_t)T > n) T = (int)n;
    /* each thread holds a mesh copy and a grid of up to 2 x max_cells (about 6 bytes a cell): no more threads
     * than SS_ORIENT_MEM_BYTES holds (AGENTS.md rule 4) */
    double per = 72.0 * (double)m->ntri + 12.0 * (double)o->max_cells;
    int Tm = per > 0 ? (int)(SS_ORIENT_MEM_BYTES / per) : T;
    if (Tm < 1) Tm = 1;
    if (T > Tm) T = Tm;
    int *rc = malloc(n * sizeof *rc);
    char (*errs)[SS_ERRLEN] = calloc(n, sizeof *errs);
    pthread_t *tid = calloc((size_t)T, sizeof *tid);
    if (!rc || !errs || !tid) { free(rc); free(errs); free(tid); snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
    pthread_mutex_t mu;
    if (pthread_mutex_init(&mu, NULL) != 0) { free(rc); free(errs); free(tid); snprintf(err, SS_ERRLEN, "mutex init failed"); return -1; }
    for (size_t i = 0; i < n; i++) { rc[i] = -1; snprintf(errs[i], SS_ERRLEN, "orientation %zu was not evaluated (thread failure)", i); }
    oe_job j = { m, rots, o, out, n, 0, rc, errs, &mu };
    int started = 0;
    for (int t = 1; t < T; t++) {
        if (pthread_create(&tid[t], NULL, oe_work, &j) != 0) break;
        started = t;
    }
    oe_work(&j);
    int jbad = 0;
    for (int t = 1; t <= started; t++) if (pthread_join(tid[t], NULL) != 0) jbad = 1;
    if (pthread_mutex_destroy(&mu) != 0) jbad = 1;
    if (jbad) { free(rc); free(errs); free(tid); snprintf(err, SS_ERRLEN, "thread join failed (orientation)"); return -1; }
    int bad = 0;
    for (size_t i = 0; i < n; i++)
        if (rc[i]) { snprintf(err, SS_ERRLEN, "%s", errs[i]); bad = -1; break; }
    free(rc); free(errs); free(tid);
    return bad;
}
