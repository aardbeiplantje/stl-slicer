/* Hollowing and drain holes (PLAN.md §5.4, M5 v0).
 *
 * ss_hollow: voxelize the part (the real rasterizer, one sample per cell),
 * take the exact Euclidean distance of every solid cell to the nearest air
 * cell (separable squared distance transform, Felzenszwalb & Huttenlocher),
 * and call the cells deeper than wall_mm the cavity. Cavity pieces smaller than
 * min_cavity_ml are dropped (they save little and each needs holes). The
 * cavity is returned as a closed, inward-facing shell of voxel faces; added to
 * the part's mesh, the rasterizer's non-zero winding rule takes it out of every
 * layer (and support columns inside it, which hold an inner roof, still print).
 *
 * ss_drain_plan: on a mesh in plate coordinates (the plate z = 0 is a wall,
 * the top and sides are open), find air that cannot reach the outside: the
 * cavity, or a closed void that was in the model. Each such piece gets a drain
 * at its lowest layer and a vent at its highest: the hole goes the shortest way
 * through the wall along x, y, or down (only where the air under the part is
 * open, i.e. the part is lifted); a vent prefers the sides to the top. The
 * holes are cylinders, cut from each layer by the rasterizer. A hole whose
 * exit has solid (a support) in front of it is not used, and one that leaves
 * through a cosmetic side (opts.avoid) only when there is no other way out.
 * Existing openings count: air that reaches the outside needs no hole.
 * Deterministic: fixed scan orders, integer distances. */
#include "stlslice.h"
#include "internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

void ss_hollow_opts_default(ss_hollow_opts *o) {
    o->cell_mm = 0;
    o->max_cells = 8000000;
    o->wall_mm = 2.0;
    o->min_cavity_ml = 1.0;
    o->max_cavities = 8;
    o->lattice_mm = 0;
    o->lattice_d_mm = 1.5;
    o->lattice_roof_mm = 0;
}

void ss_drain_opts_default(ss_drain_opts *o) {
    o->cell_mm = 0;
    o->max_cells = 8000000;
    o->hole_d_mm = 3.0;
    o->min_ml = 0.5;
    o->max_holes = 16;
    o->avoid = NULL; o->navoid = 0;
    o->cups = 0; o->min_cup_mm2 = 100;
}

static double grid_cell(const ss_mesh *m, double want, size_t max_cells, double min_cell) {
    if (want > 0) return want;
    double dx = m->max[0] - m->min[0], dy = m->max[1] - m->min[1], dz = m->max[2] - m->min[2];
    double c = sqrt(dx * dx + dy * dy + dz * dz) / cbrt((double)max_cells);
    c = ceil(c * 100) / 100;
    return c < min_cell ? min_cell : c;
}

/* voxelize: cell (0,0,0) starts at (ox, oy, oz); gw x gh x nz cells */
static int voxelize(const ss_mesh *m0, double c, double ox, double oy, double oz, int gw, int gh, int nz,
                    uint8_t *g, char *err) {
    ss_mesh m; memset(&m, 0, sizeof m);
    if (ss_mesh_append(&m, m0, err)) return -1;
    ss_mesh_translate(&m, -ox, -oy, -oz);
    ss_params p; ss_params_default_saturn4(&p);
    p.res_x = gw; p.res_y = gh; p.size_x = gw * c; p.size_y = gh * c;
    p.flip_rows = p.flip_cols = 0; p.aa_level = 1; p.layer_mm = c;
    size_t plane = (size_t)gw * gh;
    ss_raster *r = ss_raster_new(&m, &p, err);
    int rc = -1;
    if (!r) goto done;
    for (int z = 0; z < nz; z++) {
        const uint8_t *rle; size_t len;
        if (ss_raster_layer(r, (z + 1) * c, &rle, &len, NULL, err)) goto done;
        if (ss_decode_binary(rle, len, g + (size_t)z * plane, plane)) { snprintf(err, SS_ERRLEN, "voxelize: bad layer %d", z); goto done; }
    }
    rc = 0;
done:
    if (r) ss_raster_free(r);
    ss_mesh_free(&m);
    return rc;
}

int ss_mesh_cured_mm3(const ss_mesh *m0, double cell_mm, double *out, char *err) {
    *out = 0;
    double dx = m0->max[0] - m0->min[0], dy = m0->max[1] - m0->min[1], dz = m0->max[2] - m0->min[2];
    if (dx <= 0 || dy <= 0 || dz <= 0) return 0;
    double c = cell_mm;
    if (c <= 0) { c = ceil(cbrt(dx * dy * dz / 20e6) * 100) / 100; if (c < 0.1) c = 0.1; }
    double ox = m0->min[0] - c, oy = m0->min[1] - c, oz = m0->min[2];
    int gw = (int)ceil(dx / c) + 2, gh = (int)ceil(dy / c) + 2, nz = (int)ceil(dz / c);
    ss_mesh m; memset(&m, 0, sizeof m);
    if (ss_mesh_append(&m, m0, err)) return -1;
    ss_mesh_translate(&m, -ox, -oy, -oz);
    ss_params p; ss_params_default_saturn4(&p);
    p.res_x = gw; p.res_y = gh; p.size_x = gw * c; p.size_y = gh * c;
    p.flip_rows = p.flip_cols = 0; p.aa_level = 1; p.layer_mm = c;
    ss_raster *r = ss_raster_new(&m, &p, err);
    int rc = -1;
    if (!r) goto done;
    double v = 0;
    for (int z = 0; z < nz; z++) {
        const uint8_t *rle; size_t len; double a = 0;
        if (ss_raster_layer(r, (z + 1) * c, &rle, &len, &a, err)) goto done;
        v += a * c;
    }
    *out = v;
    rc = 0;
done:
    if (r) ss_raster_free(r);
    ss_mesh_free(&m);
    return rc;
}

/* 1-D squared distance transform of f (n values, stride st) in place: lower
 * envelope of parabolas over the finite entries; d, v (n) and zb (n+1) are scratch */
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
            if (s <= zb[k]) k--; else break;                /* zb[0] is -inf: stops at k = 0 */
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

static void emit_quad(double *t, const double a[3], const double b[3], const double c[3], const double d[3], const double want[3]) {
    /* two triangles a b c, a c d; flipped when their normal does not point along want */
    double ux = b[0] - a[0], uy = b[1] - a[1], uz = b[2] - a[2];
    double vx = c[0] - a[0], vy = c[1] - a[1], vz = c[2] - a[2];
    double n0 = uy * vz - uz * vy, n1 = uz * vx - ux * vz, n2 = ux * vy - uy * vx;
    int flip = n0 * want[0] + n1 * want[1] + n2 * want[2] < 0;
    const double *q[6] = {a, b, c, a, c, d};
    if (flip) { q[1] = c; q[2] = b; q[4] = d; q[5] = c; }
    for (int i = 0; i < 6; i++) memcpy(t + i * 3, q[i], 3 * sizeof *t);
}

int ss_hollow(const ss_mesh *m, const ss_hollow_opts *o, ss_mesh *cavity, ss_hollow_info *info, char *err) {
    memset(info, 0, sizeof *info);
    double c = grid_cell(m, o->cell_mm, o->max_cells, 0.25);
    double ox = m->min[0] - 2 * c, oy = m->min[1] - 2 * c, oz = m->min[2] - 2 * c;
    int gw = (int)ceil((m->max[0] - ox) / c) + 2, gh = (int)ceil((m->max[1] - oy) / c) + 2, gd = (int)ceil((m->max[2] - oz) / c) + 2;
    size_t plane = (size_t)gw * gh, N = plane * gd;
    info->cell_mm = c;
    if (N > o->max_cells * 2 + plane * 8) { snprintf(err, SS_ERRLEN, "hollow grid too large (%zu cells)", N); return -1; }
    uint8_t *g = calloc(N, 1);
    int32_t *f = malloc(N * sizeof *f);
    int nmax = gw > gh ? gw : gh; if (gd > nmax) nmax = gd;
    int32_t *d = malloc((size_t)nmax * sizeof *d); int *v = malloc((size_t)nmax * sizeof *v);
    double *zb = malloc(((size_t)nmax + 1) * sizeof *zb);
    int32_t *stack = NULL; int32_t *lab = NULL;
    double *tri = NULL; size_t ntri = 0, cap = 0;
    int rc = -1;
    if (!g || !f || !d || !v || !zb) { snprintf(err, SS_ERRLEN, "out of memory (hollow grid)"); goto done; }
    /* the grid starts at oz: shift the mesh so its bottom is 2 cells up; layer z covers oz + [z, z+1) c */
    if (voxelize(m, c, ox, oy, oz, gw, gh, gd, g, err)) goto done;
    const int32_t INF = 1 << 30;
    for (size_t i = 0; i < N; i++) f[i] = g[i] ? INF : 0;
    for (int z = 0; z < gd; z++) for (int y = 0; y < gh; y++) edt1(f + (size_t)z * plane + (size_t)y * gw, 1, gw, d, v, zb);
    for (int z = 0; z < gd; z++) for (int x = 0; x < gw; x++) edt1(f + (size_t)z * plane + x, (size_t)gw, gh, d, v, zb);
    for (int y = 0; y < gh; y++) for (int x = 0; x < gw; x++) edt1(f + (size_t)y * gw + x, plane, gd, d, v, zb);
    double w = o->wall_mm / c;
    int32_t w2 = (int32_t)floor(w * w);
    /* cavity: deeper than the wall; reuse g: 2 = cavity */
    for (size_t i = 0; i < N; i++) if (g[i] && f[i] > w2) g[i] = 2;
    free(f); f = NULL;
    /* components (6-connected): keep the largest max_cavities of at least min_cavity_ml */
    lab = calloc(N, sizeof *lab); stack = malloc(N * sizeof *stack);
    if (!lab || !stack) { snprintf(err, SS_ERRLEN, "out of memory (hollow grid)"); goto done; }
    int32_t ncomp = 0; size_t *sizes = NULL, capc = 0;
    static const int dx6[6] = {1, -1, 0, 0, 0, 0}, dy6[6] = {0, 0, 1, -1, 0, 0}, dz6[6] = {0, 0, 0, 0, 1, -1};
    for (size_t i = 0; i < N; i++) {
        if (g[i] != 2 || lab[i]) continue;
        int32_t id = ++ncomp;
        if ((size_t)id >= capc) {
            size_t nc = capc ? capc * 2 : 64;
            size_t *ns = realloc(sizes, nc * sizeof *ns);
            if (!ns) { free(sizes); snprintf(err, SS_ERRLEN, "out of memory (hollow)"); goto done; }
            sizes = ns; capc = nc;
        }
        size_t sp = 0, cnt = 0;
        lab[i] = id; stack[sp++] = (int32_t)i;
        while (sp) {
            size_t j = (size_t)stack[--sp]; cnt++;
            int z = (int)(j / plane), rr = (int)(j % plane), y = rr / gw, x = rr % gw;
            for (int k = 0; k < 6; k++) {
                int X = x + dx6[k], Y = y + dy6[k], Z = z + dz6[k];
                if (X < 0 || Y < 0 || Z < 0 || X >= gw || Y >= gh || Z >= gd) continue;
                size_t q = (size_t)Z * plane + (size_t)Y * gw + X;
                if (g[q] == 2 && !lab[q]) { lab[q] = id; stack[sp++] = (int32_t)q; }
            }
        }
        sizes[id] = cnt;
    }
    double c3 = c * c * c;
    uint8_t *keep = calloc((size_t)ncomp + 1, 1);
    if (!keep) { free(sizes); snprintf(err, SS_ERRLEN, "out of memory (hollow)"); goto done; }
    for (int k = 0; k < o->max_cavities; k++) {
        int32_t best = 0;
        for (int32_t id = 1; id <= ncomp; id++)
            if (!keep[id] && sizes[id] * c3 >= o->min_cavity_ml * 1000 && (!best || sizes[id] > sizes[best])) best = id;
        if (!best) break;
        keep[best] = 1; info->cavities++; info->cavity_mm3 += sizes[best] * c3;
    }
    for (size_t i = 0; i < N; i++) if (g[i] == 2 && !keep[lab[i]]) g[i] = 1;
    free(keep); free(sizes);
    /* lattice: cavity cells within the strut radius of a line x - sx z = i a, y - sy z = j a (sx, sy = +-1) stay solid */
    if (o->lattice_mm > 0 && o->lattice_d_mm > 0) {
        double a = o->lattice_mm, r2 = o->lattice_d_mm * o->lattice_d_mm / 4;
        size_t nl = 0;
        /* lines u = X - sx Z = iu a, v = Y - sy Z = iv a (mesh-corner coordinates); with lattice_roof_mm, which
         * layers of each line belong to a kept strut */
        double x0 = ox - m->min[0], y0 = oy - m->min[1], z0 = oz - m->min[2];
        double H = gd * c + 2 * c;
        int iu0 = (int)floor((x0 - H) / a) - 1, iv0 = (int)floor((y0 - H) / a) - 1;
        int nu = (int)ceil((x0 + gw * c + H) / a) + 1 - iu0 + 1, nv = (int)ceil((y0 + gh * c + H) / a) + 1 - iv0 + 1;
        uint8_t *kz = NULL;
        if (o->lattice_roof_mm > 0) {
            kz = calloc((size_t)4 * nu * nv * gd, 1);
            if (!kz) { snprintf(err, SS_ERRLEN, "out of memory (lattice)"); goto done; }
            int R = (int)ceil(o->lattice_roof_mm / c), band = (int)ceil(o->lattice_d_mm / 2 / c) + 1;
            for (int f = 0; f < 4; f++) {
                int sx = f & 1 ? -1 : 1, sy = f & 2 ? -1 : 1;
                for (int iu = 0; iu < nu; iu++) for (int iv = 0; iv < nv; iv++) {
                    uint8_t *bits = kz + (((size_t)f * nu + iu) * nv + iv) * gd;
                    int zs = -1, xt = 0, yt = 0;
                    for (int z = 0; z <= gd; z++) {
                        int in = 0, x = 0, y = 0;
                        if (z < gd) {
                            double Z = z0 + (z + 0.5) * c;
                            x = (int)floor(((iu0 + iu) * a + sx * Z - x0) / c); y = (int)floor(((iv0 + iv) * a + sy * Z - y0) / c);
                            in = x >= 0 && y >= 0 && x < gw && y < gh && g[(size_t)z * plane + (size_t)y * gw + x] == 2;
                        }
                        if (in) { if (zs < 0) zs = z; xt = x; yt = y; continue; }
                        if (zs < 0) continue;
                        /* a run from zs to z - 1 ends at (xt, yt): solid within R of it in that layer holds the roof there */
                        int zt = z - 1, near = 0;
                        const uint8_t *L = g + (size_t)zt * plane;
                        for (int dy = -R; dy <= R && !near; dy++) for (int dx = -R; dx <= R; dx++) {
                            if (dx * dx + dy * dy > R * R) continue;
                            int X = xt + dx, Y = yt + dy;
                            if (X < 0 || Y < 0 || X >= gw || Y >= gh || L[(size_t)Y * gw + X] != 2) { near = 1; break; }
                        }
                        info->lattice_runs++;
                        if (!near) {
                            info->lattice_kept++;
                            for (int k = zs - band < 0 ? 0 : zs - band; k <= zt + band && k < gd; k++) bits[k] = 1;
                        }
                        zs = -1;
                    }
                }
            }
        }
        for (int z = 0; z < gd; z++) for (int y = 0; y < gh; y++) for (int x = 0; x < gw; x++) {
            size_t i = (size_t)z * plane + (size_t)y * gw + x;
            if (g[i] != 2) continue;
            double X = ox + (x + 0.5) * c - m->min[0], Y = oy + (y + 0.5) * c - m->min[1], Z = oz + (z + 0.5) * c - m->min[2];
            for (int f = 0; f < 4; f++) {
                int sx = f & 1 ? -1 : 1, sy = f & 2 ? -1 : 1;
                double u = X - sx * Z, v = Y - sy * Z;
                double ku = floor(u / a + 0.5), kv = floor(v / a + 0.5);
                u -= a * ku; v -= a * kv;
                double t = sx * u + sy * v;
                if (u * u + v * v - t * t / 3 > r2) continue;
                if (kz) {
                    int iu = (int)ku - iu0, iv = (int)kv - iv0;
                    if (iu < 0 || iv < 0 || iu >= nu || iv >= nv || !kz[(((size_t)f * nu + iu) * nv + iv) * gd + z]) continue;
                }
                g[i] = 1; nl++; break;
            }
        }
        free(kz);
        info->lattice_mm3 = nl * c3;
        info->cavity_mm3 -= nl * c3;
    }
    /* inward-facing shell: a face between a cavity cell and any other cell, its normal into the cavity */
    int flipw = ss_mesh_volume(m) < 0;                     /* an inside-out part: the cavity flips too */
    for (int z = 0; z < gd; z++) for (int y = 0; y < gh; y++) for (int x = 0; x < gw; x++) {
        size_t i = (size_t)z * plane + (size_t)y * gw + x;
        if (g[i] != 2) continue;
        for (int k = 0; k < 6; k++) {
            int X = x + dx6[k], Y = y + dy6[k], Z = z + dz6[k];
            if (X >= 0 && Y >= 0 && Z >= 0 && X < gw && Y < gh && Z < gd && g[(size_t)Z * plane + (size_t)Y * gw + X] == 2) continue;
            if (ntri + 2 > cap) {
                size_t nc = cap ? cap * 2 : 4096;
                double *nt = realloc(tri, nc * 9 * sizeof *nt);
                if (!nt) { snprintf(err, SS_ERRLEN, "out of memory (cavity mesh)"); goto done; }
                tri = nt; cap = nc;
            }
            /* the face at the side of the cell toward (dx, dy, dz) */
            double x0 = ox + x * c, y0 = oy + y * c, z0 = oz + z * c, x1 = x0 + c, y1 = y0 + c, z1 = z0 + c;
            double a[3], b[3], cc[3], dd[3], want[3] = {-dx6[k], -dy6[k], -dz6[k]};
            if (flipw) { want[0] = -want[0]; want[1] = -want[1]; want[2] = -want[2]; }
            if (dx6[k]) { double fx = dx6[k] > 0 ? x1 : x0; a[0] = b[0] = cc[0] = dd[0] = fx;
                a[1] = y0; a[2] = z0; b[1] = y1; b[2] = z0; cc[1] = y1; cc[2] = z1; dd[1] = y0; dd[2] = z1; }
            else if (dy6[k]) { double fy = dy6[k] > 0 ? y1 : y0; a[1] = b[1] = cc[1] = dd[1] = fy;
                a[0] = x0; a[2] = z0; b[0] = x1; b[2] = z0; cc[0] = x1; cc[2] = z1; dd[0] = x0; dd[2] = z1; }
            else { double fz = dz6[k] > 0 ? z1 : z0; a[2] = b[2] = cc[2] = dd[2] = fz;
                a[0] = x0; a[1] = y0; b[0] = x1; b[1] = y0; cc[0] = x1; cc[1] = y1; dd[0] = x0; dd[1] = y1; }
            emit_quad(tri + ntri * 9, a, b, cc, dd, want);
            ntri += 2;
        }
    }
    if (ntri) {
        ss_mesh cm = {tri, ntri, {0, 0, 0}, {0, 0, 0}};
        ss_mesh_bounds(&cm);
        if (ss_mesh_append(cavity, &cm, err)) goto done;
    }
    rc = 0;
done:
    free(g); free(f); free(d); free(v); free(zb); free(lab); free(stack); free(tri);
    return rc;
}

/* ---- drain and vent holes ---- */

int ss_drain_plan(const ss_mesh *m, const ss_drain_opts *o, double *cuts, size_t max_cuts, size_t *ncuts,
                  ss_drain_info *info, char *err) {
    memset(info, 0, sizeof *info);
    *ncuts = 0;
    double c = grid_cell(m, o->cell_mm, o->max_cells, 0.25);
    /* plate frame: z from 0 (the plate); x/y with 2 cells of air; one open layer on top */
    double ox = m->min[0] - 2 * c, oy = m->min[1] - 2 * c;
    int gw = (int)ceil((m->max[0] - ox) / c) + 2, gh = (int)ceil((m->max[1] - oy) / c) + 2;
    int nz = (int)ceil(m->max[2] / c); if (nz < 1) nz = 1;
    int gd = nz + 1;
    size_t plane = (size_t)gw * gh, N = plane * gd;
    info->cell_mm = c;
    if (m->min[2] < -1e-6) { snprintf(err, SS_ERRLEN, "drain plan: the mesh must stand on z = 0"); return -1; }
    if (N > o->max_cells * 2 + plane * 8) { snprintf(err, SS_ERRLEN, "drain grid too large (%zu cells)", N); return -1; }
    uint8_t *g = calloc(N, 1), *out = calloc(N, 1);
    int32_t *stack = malloc(N * sizeof *stack), *lab = calloc(N, sizeof *lab);
    uint8_t *low = NULL, *cupc = NULL;                    /* cups mode: air vented within the layers printed so far; cup cells */
    int32_t *zcnt = NULL;                                 /* cups mode: cells per layer of the piece */
    int rc = -1;
    if (!g || !out || !stack || !lab) { snprintf(err, SS_ERRLEN, "out of memory (drain grid)"); goto done; }
    if (voxelize(m, c, ox, oy, 0, gw, gh, nz, g, err)) goto done;
    static const int dx6[6] = {1, -1, 0, 0, 0, 0}, dy6[6] = {0, 0, 1, -1, 0, 0}, dz6[6] = {0, 0, 0, 0, 1, -1};
    /* outside air: flood from the sides and the open top */
    size_t sp = 0;
    for (size_t i = 0; i < N; i++) {
        if (g[i]) continue;
        int z = (int)(i / plane), rr = (int)(i % plane), y = rr / gw, x = rr % gw;
        if (x == 0 || y == 0 || x == gw - 1 || y == gh - 1 || z == gd - 1) { out[i] = 1; stack[sp++] = (int32_t)i; }
    }
    while (sp) {
        size_t i = (size_t)stack[--sp]; int z = (int)(i / plane), rr = (int)(i % plane), y = rr / gw, x = rr % gw;
        for (int k = 0; k < 6; k++) {
            int X = x + dx6[k], Y = y + dy6[k], Z = z + dz6[k];
            if (X < 0 || Y < 0 || Z < 0 || X >= gw || Y >= gh || Z >= gd) continue;
            size_t q = (size_t)Z * plane + (size_t)Y * gw + X;
            if (!g[q] && !out[q]) { out[q] = 1; stack[sp++] = (int32_t)q; }
        }
    }
    /* cups mode: air vented from the sides or from vented air below, within the layers printed so far
     * (as orient.c measures suction); air that is outside but not vented this way is a cup */
    if (o->cups) {
        low = calloc(N, 1); cupc = calloc(N, 1); zcnt = calloc((size_t)gd, sizeof *zcnt);
        if (!low || !cupc || !zcnt) { snprintf(err, SS_ERRLEN, "out of memory (cup grid)"); goto done; }
        for (int n = 0; n < gd; n++) {
            sp = 0;
            for (int y = 0; y < gh; y++) for (int x = 0; x < gw; x++) {
                size_t i = (size_t)n * plane + (size_t)y * gw + x;
                if (g[i] || low[i]) continue;
                if (x == 0 || y == 0 || x == gw - 1 || y == gh - 1 || (n > 0 && low[i - plane])) { low[i] = 1; stack[sp++] = (int32_t)i; }
            }
            while (sp) {
                size_t i = (size_t)stack[--sp]; int z = (int)(i / plane), rr = (int)(i % plane), y = rr / gw, x = rr % gw;
                for (int k = 0; k < 6; k++) {
                    int X = x + dx6[k], Y = y + dy6[k], Z = z + dz6[k];
                    if (X < 0 || Y < 0 || Z < 0 || X >= gw || Y >= gh || Z > n) continue;
                    size_t q = (size_t)Z * plane + (size_t)Y * gw + X;
                    if (!g[q] && !low[q]) { low[q] = 1; stack[sp++] = (int32_t)q; }
                }
            }
            /* air of layer n not vented now: a cup while layer n prints (later layers may vent it from above) */
            for (size_t q = (size_t)n * plane; q < (size_t)(n + 1) * plane; q++) if (!g[q] && !low[q]) cupc[q] = 1;
        }
    }
#define PIECE(i) ((!g[i] && !out[i]) || (o->cups && cupc[i] && out[i]))
    /* enclosed pieces (cups mode: cups) */
    double c3 = c * c * c, r = o->hole_d_mm / 2;
    int rcell = (int)ceil(r / c);
    int32_t ncomp = 0;
    for (size_t i0 = 0; i0 < N; i0++) {
        if (!PIECE(i0) || lab[i0]) continue;
        int is_cup = out[i0];                                  /* cups mode: a cup (open to the vat), not closed air */
        int32_t id = ++ncomp;
        size_t cnt = 0; int zlo = gd, zhi = -1;
        if (zcnt) memset(zcnt, 0, (size_t)gd * sizeof *zcnt);
        sp = 0; lab[i0] = id; stack[sp++] = (int32_t)i0;
        while (sp) {
            size_t j = (size_t)stack[--sp]; cnt++;
            int z = (int)(j / plane), rr = (int)(j % plane), y = rr / gw, x = rr % gw;
            if (z < zlo) zlo = z;
            if (z > zhi) zhi = z;
            if (zcnt) zcnt[z]++;
            for (int k = 0; k < 6; k++) {
                int X = x + dx6[k], Y = y + dy6[k], Z = z + dz6[k];
                if (X < 0 || Y < 0 || Z < 0 || X >= gw || Y >= gh || Z >= gd) continue;
                size_t q = (size_t)Z * plane + (size_t)Y * gw + X;
                if (PIECE(q) && !lab[q] && out[q] == is_cup) { lab[q] = id; stack[sp++] = (int32_t)q; }
            }
        }
        if (is_cup) {
            int32_t mx = 0;
            for (int z = 0; z < gd; z++) if (zcnt[z] > mx) mx = zcnt[z];
            if (mx * c * c < o->min_cup_mm2) continue;
        } else if (cnt * c3 < o->min_ml * 1000) continue;
        if (is_cup) info->cups++;
        else { info->enclosed++; info->enclosed_mm3 += cnt * c3; }
        /* drain at the lowest layer, vent at the highest */
        for (int pass = 0; pass < 2; pass++) {
            int zl = pass == 0 ? zlo : zhi;
            if (pass == 1 && (is_cup || zhi - zlo < 2 * rcell)) break;   /* a flat piece: one hole does both; a cup is open on top */
            /* directions: drain +x -x +y -y -z; vent +x -x +y -y +z */
            int dirs[5] = {0, 1, 2, 3, pass == 0 ? 5 : 4};
            long long best = -1; size_t bi = 0; int bk = 0, bsteps = 0;
            int avoided[6] = {0};                             /* hole directions that leave through a cosmetic side */
            for (int k = 0; k < 6; k++) for (size_t a = 0; a < o->navoid; a++) {
                const double *v = o->avoid + 3 * a;
                if (dx6[k] * v[0] + dy6[k] * v[1] + dz6[k] * v[2] > 0.5) avoided[k] = 1;
            }
            for (int y = 0; y < gh; y++) for (int x = 0; x < gw; x++) {
                size_t i = (size_t)zl * plane + (size_t)y * gw + x;
                if (lab[i] != id) continue;
                for (int di = 0; di < 5; di++) {
                    int k = dirs[di];
                    int X = x, Y = y, Z = zl, len = 0, ok = 0, steps = 0;
                    for (;;) {
                        X += dx6[k]; Y += dy6[k]; Z += dz6[k]; steps++;
                        if (X < 0 || Y < 0 || X >= gw || Y >= gh || Z >= gd) { ok = 1; break; }
                        if (Z < 0) break;                         /* the plate */
                        size_t q = (size_t)Z * plane + (size_t)Y * gw + X;
                        if (lab[q] == id && len == 0) continue;   /* still in the piece */
                        if (g[q]) { len++; continue; }
                        ok = out[q] && !(o->cups && cupc[q]);       /* outside air, not another void (or cup) */
                        break;
                    }
                    if (!ok || len == 0) continue;
                    /* in front of the exit: no solid (a support) within the hole's radius for 2 cells */
                    int clear = 1;
                    for (int s2 = 1; s2 <= 2 && clear; s2++) {
                        int EX = X + dx6[k] * (s2 - 1), EY = Y + dy6[k] * (s2 - 1), EZ = Z + dz6[k] * (s2 - 1);
                        for (int a = -rcell; a <= rcell && clear; a++) for (int b = -rcell; b <= rcell; b++) {
                            if (a * a + b * b > rcell * rcell) continue;
                            int PX = EX, PY = EY, PZ = EZ;
                            if (dx6[k]) { PY += a; PZ += b; } else if (dy6[k]) { PX += a; PZ += b; } else { PX += a; PY += b; }
                            if (PX < 0 || PY < 0 || PZ < 0 || PX >= gw || PY >= gh || PZ >= gd) continue;
                            if (g[(size_t)PZ * plane + (size_t)PY * gw + PX]) { clear = 0; break; }
                        }
                    }
                    if (!clear) continue;
                    /* how much of the hole's width opens into the piece (not at its corner) */
                    int cover = 0;
                    int zc = k < 4 ? (pass == 0 ? zl + rcell : zl - rcell) : zl;   /* a side hole sits on the floor / under the roof */
                    for (int a = -rcell; a <= rcell; a++) for (int b = -rcell; b <= rcell; b++) {
                        if (a * a + b * b > rcell * rcell) continue;
                        int PX = x, PY = y, PZ = zc;
                        if (dx6[k]) { PY += a; PZ += b; } else if (dy6[k]) { PX += a; PZ += b; } else { PX += a; PY += b; }
                        if (PX < 0 || PY < 0 || PZ < 0 || PX >= gw || PY >= gh || PZ >= gd) continue;
                        if (lab[(size_t)PZ * plane + (size_t)PY * gw + PX] == id) cover++;
                    }
                    /* not through a cosmetic side first, then the shortest wall, then the widest
                     * opening, then the shortest way out (not across the cavity to the far wall),
                     * then sides before up/down, then scan order */
                    long long score = ((((long long)avoided[k] * 1048576 + len) * 1024 + (1023 - (cover > 1023 ? 1023 : cover))) * 4096 + steps) * 16
                                      + (k >= 4 ? 8 : 0) + di;
                    if (best < 0 || score < best) { best = score; bi = i; bk = k; bsteps = steps; }
                }
            }
            if (best < 0) continue;                               /* no way out found: the check will say so */
            if (*ncuts >= max_cuts || (int)*ncuts >= o->max_holes) break;
            int x = (int)(bi % plane % gw), y = (int)(bi % plane / gw);
            double cx = ox + (x + 0.5) * c, cy = oy + (y + 0.5) * c, cz = (zl + 0.5) * c;
            if (bk < 4) {                                          /* a side hole: its bottom at the floor (drain) or its top at the roof (vent) */
                double zf = pass == 0 ? zl * c + r : (zl + 1) * c - r;
                if ((pass == 0 && zf > cz) || (pass == 1 && zf < cz)) cz = zf;
            }
            double *cu = cuts + 7 * *ncuts;
            cu[0] = cx - dx6[bk] * c; cu[1] = cy - dy6[bk] * c; cu[2] = cz - dz6[bk] * c;
            double reach = bsteps * c + 1.0;                     /* to the exit, and 1 mm past it */
            cu[3] = cx + dx6[bk] * reach; cu[4] = cy + dy6[bk] * reach; cu[5] = cz + dz6[bk] * reach;
            cu[6] = r;
            if (is_cup && *ncuts < 32) info->cup_mask |= (uint32_t)1 << *ncuts;
            (*ncuts)++; info->holes++;
            if (bk == 5) info->down++;
        }
    }
    rc = 0;
done:
#undef PIECE
    free(g); free(out); free(stack); free(lab); free(low); free(cupc); free(zcnt);
    return rc;
}
