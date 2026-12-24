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

#define SD_HALF INT8_MIN

/* surface-net vertex of the dual cell whose lowest corner is the centre of
 * cell (i, j, k): the mean of the points where its 12 edges cross from cavity
 * (g == 2) to not, placed by the depth past the wall (sd) at both ends */
static void net_vertex(const uint8_t *g, const int8_t *sd, int gw, size_t plane, int i, int j, int k,
                       double c, double ox, double oy, double oz, double out[3]) {
    double sx = 0, sy = 0, sz = 0; int n = 0;
    for (int e = 0; e < 12; e++) {
        int ax = e / 4, a1 = (ax + 1) % 3, a2 = (ax + 2) % 3, u = e & 1, w = (e >> 1) & 1;
        int p[3] = { i, j, k };
        p[a1] += u; p[a2] += w;
        int q[3] = { p[0], p[1], p[2] };
        q[ax] += 1;
        size_t ip = (size_t)p[2] * plane + (size_t)p[1] * gw + p[0], iq = (size_t)q[2] * plane + (size_t)q[1] * gw + q[0];
        int cp = g[ip] == 2, cq = g[iq] == 2;
        if (cp == cq) continue;
        double t = 0.5;
        if (sd[ip] != SD_HALF && sd[iq] != SD_HALF) {
            double vp = sd[ip], vq = sd[iq];
            t = vp / (vp - vq);
        }
        double pt[3] = { p[0], p[1], p[2] };
        pt[ax] += t;
        sx += pt[0]; sy += pt[1]; sz += pt[2]; n++;
    }
    /* n >= 1: the dual cell holds the edge the quad is built around */
    out[0] = ox + (sx / n + 0.5) * c; out[1] = oy + (sy / n + 0.5) * c; out[2] = oz + (sz / n + 0.5) * c;
}

/* the smooth shell around the cells g == 2 (surface nets): one vertex per dual
 * cell (the cube between 8 cell centres) that the surface passes, at the mean of
 * the points where its edges cross (placed by sd, or halfway), and a quad around
 * every edge from a g == 2 cell to another cell. The normal points into the
 * g == 2 cells, or out of them with flip. Each vertex is computed the same way
 * wherever it is used, so the shell is closed. Appends to tri. */
static int net_shell(const uint8_t *g, const int8_t *sd, int gw, int gh, int gd, double c, double ox, double oy, double oz,
                     int flip, double **trip, size_t *ntrip, size_t *capp, char *err) {
    static const int dx6[6] = {1, -1, 0, 0, 0, 0}, dy6[6] = {0, 0, 1, -1, 0, 0}, dz6[6] = {0, 0, 0, 0, 1, -1};
    size_t plane = (size_t)gw * gh, ntri = *ntrip, cap = *capp;
    double *tri = *trip;
    int rc = -1;
    for (int z = 0; z < gd; z++) for (int y = 0; y < gh; y++) for (int x = 0; x < gw; x++) {
        size_t i = (size_t)z * plane + (size_t)y * gw + x;
        if (g[i] != 2) continue;
        for (int k = 0; k < 6; k++) {
            int X = x + dx6[k], Y = y + dy6[k], Z = z + dz6[k];
            if (X >= 0 && Y >= 0 && Z >= 0 && X < gw && Y < gh && Z < gd && g[(size_t)Z * plane + (size_t)Y * gw + X] == 2) continue;
            if (X < 1 || Y < 1 || Z < 1 || X >= gw - 1 || Y >= gh - 1 || Z >= gd - 1
                || x < 1 || y < 1 || z < 1 || x >= gw - 1 || y >= gh - 1 || z >= gd - 1) {
                snprintf(err, SS_ERRLEN, "shell reaches the edge of the grid"); goto done;
            }
            if (ntri + 2 > cap) {
                size_t nc = cap ? cap * 2 : 4096;
                double *nt = realloc(tri, nc * 9 * sizeof *nt);
                if (!nt) { snprintf(err, SS_ERRLEN, "out of memory (shell mesh)"); goto done; }
                tri = nt; cap = nc;
            }
            /* the edge runs along axis ax; the 4 dual cells around it, in the
             * order that turns about +ax (normal +ax by the right-hand rule) */
            int ax = dx6[k] ? 0 : dy6[k] ? 1 : 2, pos = dx6[k] + dy6[k] + dz6[k] > 0;
            int base[3] = { x < X ? x : X, y < Y ? y : Y, z < Z ? z : Z };
            int a1 = (ax + 1) % 3, a2 = (ax + 2) % 3;
            static const int ord[4][2] = { {-1, -1}, {0, -1}, {0, 0}, {-1, 0} };
            double vq[4][3];
            for (int n = 0; n < 4; n++) {
                int dc[3] = { base[0], base[1], base[2] };
                dc[a1] += ord[n][0]; dc[a2] += ord[n][1];
                net_vertex(g, sd, gw, plane, dc[0], dc[1], dc[2], c, ox, oy, oz, vq[n]);
            }
            /* the g == 2 cell is on the -ax side when the other cell is at +ax: normal -ax (into it) */
            int rev = pos ^ flip;
            const double *t0[6] = { vq[0], vq[1], vq[2], vq[0], vq[2], vq[3] };
            if (rev) { t0[1] = vq[2]; t0[2] = vq[1]; t0[4] = vq[3]; t0[5] = vq[2]; }
            for (int n = 0; n < 6; n++) memcpy(tri + ntri * 9 + n * 3, t0[n], 3 * sizeof *tri);
            ntri += 2;
        }
    }
    rc = 0;
done:
    *trip = tri; *ntrip = ntri; *capp = cap;
    return rc;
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
    int8_t *sd = NULL;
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
    /* the part's surface lies about half a cell from the centre of the last
     * solid cell, so a cell is wall_mm deep when its distance to the nearest
     * air cell centre is wall + 0.5 cells */
    double w = o->wall_mm / c + 0.5;
    int32_t w2 = (int32_t)floor(w * w);
    /* cavity: deeper than the wall; reuse g: 2 = cavity. sd: how far past the
     * wall a cell lies, in 1/32 cells (sign = cavity or not), for the smooth
     * cavity surface; SD_HALF marks a cell made solid here (lattice, a dropped
     * piece), whose surface lies halfway */
    sd = malloc(N);
    if (!sd) { snprintf(err, SS_ERRLEN, "out of memory (hollow grid)"); goto done; }
    for (size_t i = 0; i < N; i++) {
        if (g[i] && f[i] > w2) g[i] = 2;
        double q = floor((sqrt((double)f[i]) - w) * 32 + 0.5);
        if (q > 120) q = 120;
        if (q < -120) q = -120;
        if (g[i] == 2 && q < 1) q = 1;
        if (g[i] != 2 && q > -1) q = -1;
        sd[i] = (int8_t)q;
    }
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
    for (size_t i = 0; i < N; i++) if (g[i] == 2 && !keep[lab[i]]) { g[i] = 1; sd[i] = SD_HALF; }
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
                g[i] = 1; sd[i] = SD_HALF; nl++; break;
            }
        }
        free(kz);
        info->lattice_mm3 = nl * c3;
        info->cavity_mm3 -= nl * c3;
    }
    /* inward-facing shell, smooth (surface nets): one vertex per dual cell (the
     * cube between 8 cell centres) that the surface passes, at the mean of the
     * points where its edges cross the wall depth; a quad around every edge
     * from a cavity cell to another cell, its normal into the cavity. Each
     * vertex is computed the same way wherever it is used, so the shell is
     * closed. */
    int flipw = ss_mesh_volume(m) < 0;                     /* an inside-out part: the cavity flips too */
    if (net_shell(g, sd, gw, gh, gd, c, ox, oy, oz, flipw, &tri, &ntri, &cap, err)) goto done;
    if (ntri) {
        ss_mesh cm = {tri, ntri, {0, 0, 0}, {0, 0, 0}};
        ss_mesh_bounds(&cm);
        info->cavity_mm3 = fabs(ss_mesh_volume(&cm));      /* what the smooth shell takes out (struts excluded) */
        if (ss_mesh_append(cavity, &cm, err)) goto done;
    }
    rc = 0;
done:
    free(g); free(f); free(d); free(v); free(zb); free(lab); free(stack); free(tri); free(sd);
    return rc;
}

/* ---- drain and vent holes ---- */

/* After printing, the part hangs from the plate: gravity points along +z.
 * Which cells of piece id still hold resin when it has drained through the
 * cuts cu[0 .. n)? Resin at a cell runs out when some path to a hole never
 * climbs above it (to a lower z): a bottleneck flood from the holes, by
 * buckets of the highest level reachable, from the bottom (high z) up.
 * hang: 1 = drains, 2 = stays. next is scratch (one int32 per cell), heads
 * one per layer. Returns the cells that stay. */
static size_t hang_flood(const int32_t *lab, int32_t id, int zlo, int zhi, int gw, int gh, int gd, size_t plane,
                         double c, double ox, double oy, const double *cu, size_t n, uint8_t *hang,
                         int32_t *next, int32_t *heads) {
    static const int dx6[6] = {1, -1, 0, 0, 0, 0}, dy6[6] = {0, 0, 1, -1, 0, 0}, dz6[6] = {0, 0, 0, 0, 1, -1};
    for (int z = zlo; z <= zhi; z++) for (size_t q = (size_t)z * plane; q < (size_t)(z + 1) * plane; q++) if (lab[q] == id) hang[q] = 0;
    for (int b = 0; b < gd; b++) heads[b] = -1;
    /* seeds: piece cells the holes pass through */
    for (size_t h = 0; h < n; h++) {
        const double *k = cu + 7 * h;
        double rr = k[6] + 0.5 * c, ex = k[3] - k[0], ey = k[4] - k[1], ez = k[5] - k[2], ee = ex * ex + ey * ey + ez * ez;
        double lo[3], hi[3];
        for (int a = 0; a < 3; a++) { lo[a] = (k[a] < k[a + 3] ? k[a] : k[a + 3]) - rr; hi[a] = (k[a] > k[a + 3] ? k[a] : k[a + 3]) + rr; }
        int x0 = (int)floor((lo[0] - ox) / c), x1 = (int)floor((hi[0] - ox) / c), y0 = (int)floor((lo[1] - oy) / c), y1 = (int)floor((hi[1] - oy) / c);
        int z0 = (int)floor(lo[2] / c), z1 = (int)floor(hi[2] / c);
        if (x0 < 0) x0 = 0;
        if (y0 < 0) y0 = 0;
        if (z0 < zlo) z0 = zlo;
        if (x1 >= gw) x1 = gw - 1;
        if (y1 >= gh) y1 = gh - 1;
        if (z1 > zhi) z1 = zhi;
        for (int z = z0; z <= z1; z++) for (int y = y0; y <= y1; y++) for (int x = x0; x <= x1; x++) {
            size_t q = (size_t)z * plane + (size_t)y * gw + x;
            if (lab[q] != id || hang[q]) continue;
            double px = ox + (x + 0.5) * c - k[0], py = oy + (y + 0.5) * c - k[1], pz = (z + 0.5) * c - k[2];
            double t = ee > 0 ? (px * ex + py * ey + pz * ez) / ee : 0;
            if (t < 0) t = 0;
            if (t > 1) t = 1;
            double dx = px - t * ex, dy = py - t * ey, dz = pz - t * ez;
            if (dx * dx + dy * dy + dz * dz > rr * rr) continue;
            hang[q] = 1; next[q] = heads[z]; heads[z] = (int32_t)q;
        }
    }
    for (int b = gd - 1; b >= 0; b--) {
        while (heads[b] >= 0) {
            size_t i = (size_t)heads[b]; heads[b] = next[i];
            int z = (int)(i / plane), rr = (int)(i % plane), y = rr / gw, x = rr % gw;
            for (int k = 0; k < 6; k++) {
                int X = x + dx6[k], Y = y + dy6[k], Z = z + dz6[k];
                if (X < 0 || Y < 0 || Z < 0 || X >= gw || Y >= gh || Z >= gd) continue;
                size_t q = (size_t)Z * plane + (size_t)Y * gw + X;
                if (lab[q] != id || hang[q]) continue;
                int sq = b < Z ? b : Z;
                hang[q] = sq < Z ? 2 : 1;
                next[q] = heads[sq]; heads[sq] = (int32_t)q;
            }
        }
    }
    size_t left = 0;
    for (int z = zlo; z <= zhi; z++) for (size_t q = (size_t)z * plane; q < (size_t)(z + 1) * plane; q++)
        if (lab[q] == id) { if (!hang[q]) hang[q] = 2; if (hang[q] == 2) left++; }
    return left;
}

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
    uint8_t *hang = NULL; int32_t *heads = NULL;          /* pockets while the part hangs (closed pieces) */
    int rc = -1;
    if (!g || !out || !stack || !lab) { snprintf(err, SS_ERRLEN, "out of memory (drain grid)"); goto done; }
    if (voxelize(m, c, ox, oy, 0, gw, gh, nz, g, err)) goto done;
    hang = calloc(N, 1); heads = malloc((size_t)gd * sizeof *heads);
    if (!hang || !heads) { snprintf(err, SS_ERRLEN, "out of memory (drain grid)"); goto done; }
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
        /* drain at the lowest layer, vent at the highest; then, while the part
         * hangs from the plate after printing (gravity along +z), a hole at the
         * low point (highest z) of every pocket that still keeps min_ml */
        size_t first = *ncuts;
        size_t failed[32]; int nfailed = 0;                   /* pockets with no way out: a cell of each */
        for (int pass = 0; pass < 2 + 32; pass++) {
            int vent = pass > 0, zl = pass == 0 ? zlo : zhi;
            if (pass == 1 && (is_cup || zhi - zlo < 2 * rcell)) continue;   /* a flat piece: one hole does both; a cup is open on top */
            if (pass >= 2) {
                if (is_cup || *ncuts == first) break;
                size_t left = hang_flood(lab, id, zlo, zhi, gw, gh, gd, plane, c, ox, oy, cuts + 7 * first, *ncuts - first, hang, stack, heads);
                /* pockets: 6-connected pieces of what stays (3 = seen); the largest of at least min_ml */
                size_t bseed = 0, bcnt = 0; int bz = -1;
                for (int z = zlo; z <= zhi; z++) for (size_t q0 = (size_t)z * plane; q0 < (size_t)(z + 1) * plane; q0++) {
                    if (lab[q0] != id || hang[q0] != 2) continue;
                    size_t sp2 = 0, cnt2 = 0; int zmax = z, bad = 0;
                    hang[q0] = 3; stack[sp2++] = (int32_t)q0;
                    while (sp2) {
                        size_t j = (size_t)stack[--sp2]; cnt2++;
                        for (int f = 0; f < nfailed; f++) if (failed[f] == j) bad = 1;
                        int jz = (int)(j / plane), jr = (int)(j % plane), jy = jr / gw, jx = jr % gw;
                        if (jz > zmax) zmax = jz;
                        for (int k = 0; k < 6; k++) {
                            int X = jx + dx6[k], Y = jy + dy6[k], Z = jz + dz6[k];
                            if (X < 0 || Y < 0 || Z < 0 || X >= gw || Y >= gh || Z >= gd) continue;
                            size_t q = (size_t)Z * plane + (size_t)Y * gw + X;
                            if (lab[q] == id && hang[q] == 2) { hang[q] = 3; stack[sp2++] = (int32_t)q; }
                        }
                    }
                    if (!bad && cnt2 * c3 >= o->min_ml * 1000 && cnt2 > bcnt) { bcnt = cnt2; bseed = q0; bz = zmax; }
                }
                if (!bcnt) { info->hang_mm3 += left * c3; break; }
                if (*ncuts >= max_cuts || (int)*ncuts >= o->max_holes) { info->hang_mm3 += left * c3; break; }
                /* mark the chosen pocket 4: its cells at its low point are where the hole starts */
                size_t sp2 = 0; hang[bseed] = 4; stack[sp2++] = (int32_t)bseed;
                while (sp2) {
                    size_t j = (size_t)stack[--sp2];
                    int jz = (int)(j / plane), jr = (int)(j % plane), jy = jr / gw, jx = jr % gw;
                    for (int k = 0; k < 6; k++) {
                        int X = jx + dx6[k], Y = jy + dy6[k], Z = jz + dz6[k];
                        if (X < 0 || Y < 0 || Z < 0 || X >= gw || Y >= gh || Z >= gd) continue;
                        size_t q = (size_t)Z * plane + (size_t)Y * gw + X;
                        if (lab[q] == id && hang[q] == 3) { hang[q] = 4; stack[sp2++] = (int32_t)q; }
                    }
                }
                zl = bz;
                if (nfailed < 32) failed[nfailed] = bseed;   /* recorded as failed unless a hole is found below */
            }
            /* directions: drain +x -x +y -y -z; vent (and pocket) +x -x +y -y +z */
            int dirs[5] = {0, 1, 2, 3, vent ? 4 : 5};
            long long best = -1; size_t bi = 0; int bk = 0, bsteps = 0;
            int avoided[6] = {0};                             /* hole directions that leave through a cosmetic side */
            for (int k = 0; k < 6; k++) for (size_t a = 0; a < o->navoid; a++) {
                const double *v = o->avoid + 3 * a;
                if (dx6[k] * v[0] + dy6[k] * v[1] + dz6[k] * v[2] > 0.5) avoided[k] = 1;
            }
            for (int y = 0; y < gh; y++) for (int x = 0; x < gw; x++) {
                size_t i = (size_t)zl * plane + (size_t)y * gw + x;
                if (lab[i] != id || (pass >= 2 && hang[i] != 4)) continue;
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
                    int zc = k < 4 ? (vent ? zl - rcell : zl + rcell) : zl;   /* a side hole sits on the floor / under the roof */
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
            if (best < 0) { if (pass >= 2 && nfailed < 32) nfailed++; continue; }   /* no way out found: the check will say so */
            if (*ncuts >= max_cuts || (int)*ncuts >= o->max_holes) break;
            int x = (int)(bi % plane % gw), y = (int)(bi % plane / gw);
            double cx = ox + (x + 0.5) * c, cy = oy + (y + 0.5) * c, cz = (zl + 0.5) * c;
            if (bk < 4) {                                          /* a side hole: its bottom at the floor (drain) or its top at the roof (vent) */
                double zf = vent ? (zl + 1) * c - r : zl * c + r;
                if ((!vent && zf > cz) || (vent && zf < cz)) cz = zf;
            }
            double *cu = cuts + 7 * *ncuts;
            cu[0] = cx - dx6[bk] * c; cu[1] = cy - dy6[bk] * c; cu[2] = cz - dz6[bk] * c;
            double reach = bsteps * c + 1.0;                     /* to the exit, and 1 mm past it */
            cu[3] = cx + dx6[bk] * reach; cu[4] = cy + dy6[bk] * reach; cu[5] = cz + dz6[bk] * reach;
            cu[6] = r;
            if (is_cup && *ncuts < 32) info->cup_mask |= (uint32_t)1 << *ncuts;
            (*ncuts)++; info->holes++;
            if (bk == 5) info->down++;
            if (pass >= 2) info->pockets++;
        }
    }
    rc = 0;
done:
#undef PIECE
    free(g); free(out); free(stack); free(lab); free(low); free(cupc); free(zcnt); free(hang); free(heads);
    return rc;
}

/* ---- chamfers under flat overhangs (M11, a proposal for the user's own design) ----
 * On a voxel grid of the part as printed, each layer from the top down is the part's own solid plus what the
 * layer above holds less its edge farthest from the solid under it (one cell per layer: 45 deg). That fills under
 * every overhang that hangs off something; the sides of a ledge stay as they are. The added
 * cells fall into pieces (6-connected); a piece is a chamfer, and kept, when it
 *  - hangs off a wall: some cell below its top layer has part solid beside it (a pyramid under an island does not);
 *  - does not bridge: no cell has part solid right under it (it would fill a slot, a hole along the layers, or a
 *    closed cavity: openings of the design stay as they are);
 *  - stays off the plate: it does not reach the part's lowest layer;
 *  - is deeper than min_depth_mm (shorter overhangs print as they are) and at most max_depth_mm.
 * The kept pieces, with the part cells that touch them, are returned as a closed outward shell (surface nets);
 * added to the part, the non-zero rule unites them. */
void ss_chamfer_opts_default(ss_chamfer_opts *o) {
    o->cell_mm = 0; o->max_cells = 8000000; o->min_depth_mm = 3.0; o->max_depth_mm = 10.0;
}

int ss_chamfer_fill(const ss_mesh *m, const ss_chamfer_opts *o, ss_mesh *added, ss_chamfer_info *info, char *err) {
    memset(info, 0, sizeof *info);
    double c = grid_cell(m, o->cell_mm, o->max_cells, 0.25);
    double ox = m->min[0] - 2 * c, oy = m->min[1] - 2 * c, oz = m->min[2] - 2 * c;
    int gw = (int)ceil((m->max[0] - ox) / c) + 2, gh = (int)ceil((m->max[1] - oy) / c) + 2, gd = (int)ceil((m->max[2] - oz) / c) + 2;
    size_t plane = (size_t)gw * gh, N = plane * gd;
    info->cell_mm = c;
    if (N > o->max_cells * 2 + plane * 8) { snprintf(err, SS_ERRLEN, "chamfer grid too large (%zu cells)", N); return -1; }
    uint8_t *g = calloc(N, 1), *a = calloc(N, 1);
    int32_t *lab = NULL, *stack = NULL, *D = NULL, *Q = NULL;
    int8_t *sd = NULL;
    double *tri = NULL; size_t ntri = 0, cap = 0;
    int rc = -1;
    if (!g || !a) { snprintf(err, SS_ERRLEN, "out of memory (chamfer grid)"); goto done; }
    if (voxelize(m, c, ox, oy, oz, gw, gh, gd, g, err)) goto done;
    int zlow = -1;
    for (int z = 0; z < gd && zlow < 0; z++) for (size_t q = 0; q < plane; q++) if (g[(size_t)z * plane + q]) { zlow = z; break; }
    if (zlow < 0) { rc = 0; goto done; }
    /* a: 1 = part, 2 = added. Layer z under layer z + 1 (what it holds, added cells too): D = the distance within
     * that layer (4-neighbour steps) from the cells over solid of layer z; a cell is filled when a neighbour is
     * farther (so each layer gives up only its farthest edge: 45 deg, and the sides of a ledge stay vertical).
     * Cells with no way to a supported one are left (an island is not chamfered). Not below the part's lowest
     * layer */
    D = malloc(plane * sizeof *D); Q = malloc(plane * sizeof *Q);
    if (!D || !Q) { snprintf(err, SS_ERRLEN, "out of memory (chamfer grid)"); goto done; }
    for (size_t i = 0; i < N; i++) a[i] = g[i] ? 1 : 0;
    for (int z = gd - 2; z >= zlow; z--) {
        const uint8_t *up = a + (size_t)(z + 1) * plane;
        uint8_t *L = a + (size_t)z * plane;
        size_t qh = 0, qt = 0;
        for (size_t q = 0; q < plane; q++) {
            D[q] = INT32_MAX;
            if (up[q] && L[q] == 1) { D[q] = 0; Q[qt++] = (int32_t)q; }
        }
        if (!qt) continue;
        while (qh < qt) {
            size_t q = (size_t)Q[qh++];
            int x = (int)(q % gw), y = (int)(q / gw);
            const ptrdiff_t nb[4] = { -1, 1, -(ptrdiff_t)gw, (ptrdiff_t)gw };
            const int ok[4] = { x > 0, x < gw - 1, y > 0, y < gh - 1 };
            for (int k = 0; k < 4; k++) {
                if (!ok[k]) continue;
                size_t r = (size_t)((ptrdiff_t)q + nb[k]);
                if (up[r] && D[r] == INT32_MAX) { D[r] = D[q] + 1; Q[qt++] = (int32_t)r; }
            }
        }
        for (int y = 1; y < gh - 1; y++) for (int x = 1; x < gw - 1; x++) {
            size_t q = (size_t)y * gw + x;
            if (L[q] || !up[q] || D[q] == INT32_MAX) continue;
            int32_t dq = D[q];
            if ((up[q - 1] && D[q - 1] != INT32_MAX && D[q - 1] > dq) || (up[q + 1] && D[q + 1] != INT32_MAX && D[q + 1] > dq)
                || (up[q - gw] && D[q - gw] != INT32_MAX && D[q - gw] > dq) || (up[q + gw] && D[q + gw] != INT32_MAX && D[q + gw] > dq))
                L[q] = 2;
        }
    }
    lab = calloc(N, sizeof *lab); stack = malloc(N * sizeof *stack);
    if (!lab || !stack) { snprintf(err, SS_ERRLEN, "out of memory (chamfer grid)"); goto done; }
    static const int dx6[6] = {1, -1, 0, 0, 0, 0}, dy6[6] = {0, 0, 1, -1, 0, 0}, dz6[6] = {0, 0, 0, 0, 1, -1};
    double c3 = c * c * c;
    int32_t ncomp = 0;
    for (size_t i = 0; i < N; i++) {
        if (a[i] != 2 || lab[i]) continue;
        int32_t id = ++ncomp;
        size_t sp = 0, cnt = 0, n0 = 0;
        int zmin = gd, zmax = -1, bridge = 0;
        lab[i] = id; stack[sp++] = (int32_t)i;
        /* first pass: extent, bridging, size */
        while (sp) {
            size_t j = (size_t)stack[--sp]; cnt++;
            int z = (int)(j / plane), rr = (int)(j % plane), y = rr / gw, x = rr % gw;
            if (z < zmin) zmin = z;
            if (z > zmax) zmax = z;
            if (z > 0 && a[j - plane] == 1) bridge = 1;
            for (int k = 0; k < 6; k++) {
                int X = x + dx6[k], Y = y + dy6[k], Z = z + dz6[k];
                if (X < 0 || Y < 0 || Z < 0 || X >= gw || Y >= gh || Z >= gd) continue;
                size_t q = (size_t)Z * plane + (size_t)Y * gw + X;
                if (a[q] == 2 && !lab[q]) { lab[q] = id; stack[sp++] = (int32_t)q; }
            }
        }
        (void)n0;
        /* second pass over the piece's layers: does it hang off a wall below its top layer? */
        int wall = 0;
        for (int z = zmin; z < zmax && !wall; z++) for (int y = 1; y < gh - 1 && !wall; y++) for (int x = 1; x < gw - 1; x++) {
            size_t q = (size_t)z * plane + (size_t)y * gw + x;
            if (lab[q] != id) continue;
            if (a[q - 1] == 1 || a[q + 1] == 1 || a[q - gw] == 1 || a[q + gw] == 1) { wall = 1; break; }
        }
        double depth = (zmax - zmin + 1) * c;
        int keep = 0;
        info->pieces++;
        if (bridge) info->bridging++;
        else if (zmin <= zlow) info->to_plate++;
        else if (!wall) info->floating++;
        else if (depth <= o->min_depth_mm) info->shallow++;
        else if (depth > o->max_depth_mm) info->deep++;
        else keep = 1;
        if (keep) {
            info->kept++; info->added_mm3 += cnt * c3;
            if (depth > info->max_depth_mm) info->max_depth_mm = depth;
        } else {
            /* drop it: its cells go back to air (lab keeps the id, a marks it) */
            for (size_t q = (size_t)zmin * plane; q < (size_t)(zmax + 1) * plane; q++) if (lab[q] == id) a[q] = 0;
        }
    }
    if (info->kept) {
        /* the shell: kept cells and the part cells beside them (so the chamfer meets the part's surface inside it) */
        sd = malloc(N);
        if (!sd) { snprintf(err, SS_ERRLEN, "out of memory (chamfer grid)"); goto done; }
        memset(sd, SD_HALF, N);
        for (size_t i = 0; i < N; i++) g[i] = a[i] == 2 ? 2 : 0;
        for (int z = 1; z < gd - 1; z++) for (int y = 1; y < gh - 1; y++) for (int x = 1; x < gw - 1; x++) {
            size_t q = (size_t)z * plane + (size_t)y * gw + x;
            if (a[q] != 1) continue;
            if (a[q - 1] == 2 || a[q + 1] == 2 || a[q - gw] == 2 || a[q + gw] == 2 || a[q - plane] == 2 || a[q + plane] == 2) g[q] = 2;
        }
        int flip = ss_mesh_volume(m) < 0 ? 0 : 1;
        if (net_shell(g, sd, gw, gh, gd, c, ox, oy, oz, flip, &tri, &ntri, &cap, err)) goto done;
        ss_mesh cm = {tri, ntri, {0, 0, 0}, {0, 0, 0}};
        ss_mesh_bounds(&cm);
        if (ss_mesh_append(added, &cm, err)) goto done;
    }
    rc = 0;
done:
    free(g); free(a); free(lab); free(stack); free(sd); free(tri); free(D); free(Q);
    return rc;
}
