/* STL loading (binary and ASCII) and simple transforms. */
#include "stlslice.h"
#include "internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <ctype.h>

static float le_f32(const unsigned char *b) {
    uint32_t u = (uint32_t)b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 | (uint32_t)b[3] << 24;
    float f; memcpy(&f, &u, 4); return f;
}

static int load_ascii(ss_mesh *m, const char *buf, size_t len, char *err) {
    size_t cap = 1024, nv = 0;
    double *v = malloc(cap * 9 * sizeof *v);
    if (!v) { snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
    const char *p = buf, *end = buf + len;
    while (p < end) {
        const char *q = p;
        while (q < end && isspace((unsigned char)*q)) q++;
        if (end - q > 6 && !strncmp(q, "vertex", 6)) {
            char tmp[256]; size_t n = 0; q += 6;
            while (q < end && *q != '\n' && n < sizeof tmp - 1) tmp[n++] = *q++;
            tmp[n] = 0;
            double x, y, z;
            if (sscanf(tmp, "%lf %lf %lf", &x, &y, &z) != 3) { free(v); snprintf(err, SS_ERRLEN, "bad ASCII STL vertex line"); return -1; }
            if (nv / 3 >= cap) {
                cap *= 2; double *nvp = realloc(v, cap * 9 * sizeof *v);
                if (!nvp) { free(v); snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
                v = nvp;
            }
            v[nv * 3] = x; v[nv * 3 + 1] = y; v[nv * 3 + 2] = z; nv++;
        }
        while (q < end && *q != '\n') q++;
        p = q + 1;
    }
    if (nv == 0 || nv % 3) { free(v); snprintf(err, SS_ERRLEN, "ASCII STL: %zu vertices, not a multiple of 3", nv); return -1; }
    m->v = v; m->ntri = nv / 3;
    return 0;
}

int ss_mesh_load(ss_mesh *m, const char *path, char *err) {
    memset(m, 0, sizeof *m);
    FILE *f = fopen(path, "rb");
    if (!f) { snprintf(err, SS_ERRLEN, "%s: %s", path, strerror(errno)); return -1; }
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); snprintf(err, SS_ERRLEN, "%s: cannot seek", path); return -1; }
    long sz = ftell(f);
    if (sz < 0 || fseek(f, 0, SEEK_SET) != 0) { fclose(f); snprintf(err, SS_ERRLEN, "%s: cannot seek", path); return -1; }
    unsigned char *buf = malloc((size_t)sz + 1);
    if (!buf) { fclose(f); snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) { fclose(f); free(buf); snprintf(err, SS_ERRLEN, "%s: short read", path); return -1; }
    fclose(f);
    buf[sz] = 0;
    int rc = -1;
    if (sz >= 84) {
        uint32_t n = (uint32_t)buf[80] | (uint32_t)buf[81] << 8 | (uint32_t)buf[82] << 16 | (uint32_t)buf[83] << 24;
        if ((uint64_t)84 + (uint64_t)50 * n == (uint64_t)sz && n > 0) {
            m->v = malloc((size_t)n * 9 * sizeof *m->v);
            if (!m->v) { free(buf); snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
            for (uint32_t i = 0; i < n; i++) {
                const unsigned char *t = buf + 84 + (size_t)50 * i + 12; /* skip normal */
                for (int k = 0; k < 9; k++) m->v[(size_t)i * 9 + k] = le_f32(t + 4 * k);
            }
            m->ntri = n; rc = 0;
        }
    }
    if (rc != 0) {
        if (sz >= 5 && !strncmp((char *)buf, "solid", 5)) rc = load_ascii(m, (char *)buf, (size_t)sz, err);
        else snprintf(err, SS_ERRLEN, "%s: not a binary or ASCII STL", path);
    }
    free(buf);
    if (rc == 0) {
        /* every corner finite and within SS_MAX_COORD_MM: no stage has to meet NaN, infinity or a grid of 1e30 mm */
        for (size_t i = 0; i < m->ntri * 9; i++) {
            double v = m->v[i];
            if (!(v >= -SS_MAX_COORD_MM && v <= SS_MAX_COORD_MM)) {
                snprintf(err, SS_ERRLEN, "%s: triangle %zu has a coordinate that is %s (the limit is +-%.0f mm)", path, i / 9,
                         v != v ? "not a number" : isinf(v) ? "infinite" : "too large", SS_MAX_COORD_MM);
                free(m->v); memset(m, 0, sizeof *m);
                return -1;
            }
        }
        ss_mesh_bounds(m);
    }
    return rc;
}

void ss_mesh_free(ss_mesh *m) { free(m->v); memset(m, 0, sizeof *m); }

void ss_mesh_bounds(ss_mesh *m) {
    for (int k = 0; k < 3; k++) { m->min[k] = 1e300; m->max[k] = -1e300; }
    for (size_t i = 0; i < m->ntri * 3; i++)
        for (int k = 0; k < 3; k++) {
            double c = m->v[i * 3 + k];
            if (c < m->min[k]) m->min[k] = c;
            if (c > m->max[k]) m->max[k] = c;
        }
}

void ss_mesh_translate(ss_mesh *m, double dx, double dy, double dz) {
    for (size_t i = 0; i < m->ntri * 3; i++) { m->v[i * 3] += dx; m->v[i * 3 + 1] += dy; m->v[i * 3 + 2] += dz; }
    ss_mesh_bounds(m);
}

void ss_mesh_rotate(ss_mesh *m, const double r[9]) {
    for (size_t i = 0; i < m->ntri * 3; i++) {
        double *p = m->v + i * 3, x = p[0], y = p[1], z = p[2];
        p[0] = r[0] * x + r[1] * y + r[2] * z;
        p[1] = r[3] * x + r[4] * y + r[5] * z;
        p[2] = r[6] * x + r[7] * y + r[8] * z;
    }
    ss_mesh_bounds(m);
}

double ss_mesh_volume(const ss_mesh *m) {
    double vol = 0;
    for (size_t i = 0; i < m->ntri; i++) {
        const double *a = m->v + i * 9, *b = a + 3, *c = a + 6;
        vol += a[0] * (b[1] * c[2] - b[2] * c[1]) - a[1] * (b[0] * c[2] - b[2] * c[0]) + a[2] * (b[0] * c[1] - b[1] * c[0]);
    }
    return vol / 6;
}

int ss_mesh_append(ss_mesh *dst, const ss_mesh *src, char *err) {
    if (src->ntri == 0) return 0;
    if (src->ntri > (SIZE_MAX / (9 * sizeof(double))) - dst->ntri) {
        snprintf(err, SS_ERRLEN, "mesh too large to append");
        return -1;
    }
    size_t n = dst->ntri + src->ntri;
    double *v = realloc(dst->v, n * 9 * sizeof *v);
    if (!v) { snprintf(err, SS_ERRLEN, "out of memory appending %zu triangles", src->ntri); return -1; }
    memcpy(v + dst->ntri * 9, src->v, src->ntri * 9 * sizeof *v);
    dst->v = v; dst->ntri = n;
    ss_mesh_bounds(dst);
    return 0;
}

static void put_le32(unsigned char *b, uint32_t u) { b[0] = u & 255; b[1] = u >> 8 & 255; b[2] = u >> 16 & 255; b[3] = u >> 24 & 255; }

int ss_mesh_save_stl(const ss_mesh *m, const char *path, char *err) {
    if (m->ntri > UINT32_MAX) { snprintf(err, SS_ERRLEN, "too many triangles for STL"); return -1; }
    FILE *f = fopen(path, "wb");
    if (!f) { snprintf(err, SS_ERRLEN, "cannot write %s: %s", path, strerror(errno)); return -1; }
    unsigned char hdr[84]; memset(hdr, 0, sizeof hdr);
    memcpy(hdr, "stl2goo supported part", 22);
    put_le32(hdr + 80, (uint32_t)m->ntri);
    int bad = fwrite(hdr, 1, 84, f) != 84;
    unsigned char rec[50];
    for (size_t i = 0; i < m->ntri && !bad; i++) {
        memset(rec, 0, sizeof rec);
        for (int k = 0; k < 9; k++) {
            float fv = (float)m->v[i * 9 + k]; uint32_t u; memcpy(&u, &fv, 4);
            put_le32(rec + 12 + 4 * k, u);
        }
        bad = fwrite(rec, 1, 50, f) != 50;
    }
    if (fclose(f) != 0) bad = 1;
    if (bad) { snprintf(err, SS_ERRLEN, "write failed: %s", path); remove(path); return -1; }
    return 0;
}

/* Footprint: the cells of an xy grid (origin m->min, cell_mm square) that the
 * mesh's projection onto z = 0 touches. A solid's projection is the union of
 * its projected triangles, so each triangle marks every cell its 2D shape
 * meets (separating-axis test on the cell box; conservative, never misses a
 * cell). mask is w * h bytes, row-major (y rows), 1 = covered; free() it. */
static int edge_out(double ax, double ay, double bx, double by, double s,
                    double x0, double y0, double x1, double y1) {
    /* all four corners strictly on the outer side of edge a->b (s = +1 inside on the left) */
    double nx = -(by - ay) * s, ny = (bx - ax) * s;
    double cx[4] = { x0, x1, x0, x1 }, cy[4] = { y0, y0, y1, y1 };
    for (int k = 0; k < 4; k++)
        if (nx * (cx[k] - ax) + ny * (cy[k] - ay) >= 0) return 0;
    return 1;
}

int ss_mesh_footprint(const ss_mesh *m, double cell_mm, int *w, int *h, uint8_t **mask, char *err) {
    *mask = NULL; *w = *h = 0;
    if (!(cell_mm >= 0.05)) { snprintf(err, SS_ERRLEN, "footprint cell must be at least 0.05 mm"); return -1; }
    double sx = m->max[0] - m->min[0], sy = m->max[1] - m->min[1];
    if (!(sx >= 0 && sy >= 0) || m->ntri == 0) { snprintf(err, SS_ERRLEN, "footprint of an empty mesh"); return -1; }
    long W = (long)(sx / cell_mm) + 1, H = (long)(sy / cell_mm) + 1;
    if (W > 20000 || H > 20000) { snprintf(err, SS_ERRLEN, "footprint grid too large (%ld x %ld cells)", W, H); return -1; }
    uint8_t *g = calloc((size_t)W * (size_t)H, 1);
    if (!g) { snprintf(err, SS_ERRLEN, "out of memory for a %ld x %ld footprint", W, H); return -1; }
    for (size_t t = 0; t < m->ntri; t++) {
        const double *v = m->v + t * 9;
        double ax = v[0] - m->min[0], ay = v[1] - m->min[1];
        double bx = v[3] - m->min[0], by = v[4] - m->min[1];
        double qx = v[6] - m->min[0], qy = v[7] - m->min[1];
        double lx = ax < bx ? ax : bx, hx = ax > bx ? ax : bx, ly = ay < by ? ay : by, hy = ay > by ? ay : by;
        if (qx < lx) lx = qx;
        if (qx > hx) hx = qx;
        if (qy < ly) ly = qy;
        if (qy > hy) hy = qy;
        long i0 = (long)(lx / cell_mm), i1 = (long)(hx / cell_mm), j0 = (long)(ly / cell_mm), j1 = (long)(hy / cell_mm);
        if (i0 < 0) i0 = 0;
        if (j0 < 0) j0 = 0;
        if (i1 >= W) i1 = W - 1;
        if (j1 >= H) j1 = H - 1;
        double area = (bx - ax) * (qy - ay) - (by - ay) * (qx - ax);
        double s = area > 0 ? 1 : -1;
        for (long j = j0; j <= j1; j++) {
            double y0 = j * cell_mm, y1 = y0 + cell_mm;
            for (long i = i0; i <= i1; i++) {
                if (g[j * W + i]) continue;
                double x0 = i * cell_mm, x1 = x0 + cell_mm;
                if (area != 0) {
                    if (edge_out(ax, ay, bx, by, s, x0, y0, x1, y1) || edge_out(bx, by, qx, qy, s, x0, y0, x1, y1)
                        || edge_out(qx, qy, ax, ay, s, x0, y0, x1, y1)) continue;
                } else {
                    /* edge-on triangle: a segment; the cell must straddle its line (both sides tested) */
                    double ex = bx - ax, ey = by - ay, fx = qx - ax, fy = qy - ay;
                    double px = ax, py = ay, dx = ex, dy = ey;
                    if (fx * fx + fy * fy > dx * dx + dy * dy) { dx = fx; dy = fy; }
                    if (qx - bx != 0 || qy - by != 0) {
                        double gx = qx - bx, gy = qy - by;
                        if (gx * gx + gy * gy > dx * dx + dy * dy) { px = bx; py = by; dx = gx; dy = gy; }
                    }
                    if (dx != 0 || dy != 0)
                        if (edge_out(px, py, px + dx, py + dy, 1, x0, y0, x1, y1) || edge_out(px, py, px + dx, py + dy, -1, x0, y0, x1, y1)) continue;
                }
                g[j * W + i] = 1;
            }
        }
    }
    *mask = g; *w = (int)W; *h = (int)H;
    return 0;
}

/* ---- clip: keep what is above a plane z = z0, capped ----
 * Each triangle is clipped to z >= z0 (Sutherland-Hodgman); the edges the kept pieces have on the plane form the
 * outline of the cross-section, which is filled by trapezoids between its edges (nonzero winding), facing down.
 * A point on an edge is computed from the edge's ends in a fixed order, so neighbours share it. z0 is moved up by
 * 1e-6 mm steps until no vertex lies on it (no zero-area pieces and no edges in the plane). */
typedef struct { double x0, y0, x1, y1; } clip_seg;

static int vless(const double *a, const double *b) {
    for (int k = 0; k < 3; k++) if (a[k] != b[k]) return a[k] < b[k];
    return 0;
}
static void edge_at(const double *a, const double *b, double z0, double *o) {
    if (vless(b, a)) { const double *t = a; a = b; b = t; }
    double t = (z0 - a[2]) / (b[2] - a[2]);
    o[0] = a[0] + t * (b[0] - a[0]); o[1] = a[1] + t * (b[1] - a[1]); o[2] = z0;
}
static int cmp_dbl(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return (x > y) - (x < y); }

typedef struct { double xm, xa, xb; int w; } clip_cross;
static int cmp_cross(const void *a, const void *b) {
    const clip_cross *p = a, *q = b;
    if (p->xm != q->xm) return p->xm < q->xm ? -1 : 1;
    return (p->w > q->w) - (p->w < q->w);
}

static int push_tri(double **v, size_t *n, size_t *cap, const double *a, const double *b, const double *c, char *err) {
    if (*n == *cap) {
        size_t nc = *cap ? *cap * 2 : 1024;
        double *nv = realloc(*v, nc * 9 * sizeof *nv);
        if (!nv) { snprintf(err, SS_ERRLEN, "clip: out of memory"); return -1; }
        *v = nv; *cap = nc;
    }
    double *t = *v + *n * 9;
    memcpy(t, a, 3 * sizeof *t); memcpy(t + 3, b, 3 * sizeof *t); memcpy(t + 6, c, 3 * sizeof *t);
    (*n)++;
    return 0;
}

int ss_mesh_clip_below(ss_mesh *m, double z0, char *err) {
    for (int guard = 0; ; guard++) {
        int on = 0;
        for (size_t i = 0; i < m->ntri * 3 && !on; i++) if (m->v[i * 3 + 2] == z0) on = 1;
        if (!on) break;
        if (guard > 1000) { snprintf(err, SS_ERRLEN, "clip: no plane free of vertices near z %.6f", z0); return -1; }
        z0 += 1e-6;
    }
    double *nv = NULL; size_t nn = 0, cap = 0;
    clip_seg *seg = NULL; size_t ns = 0, scap = 0;
    int rc = -1;
    for (size_t i = 0; i < m->ntri; i++) {
        const double *p[3] = { m->v + i * 9, m->v + i * 9 + 3, m->v + i * 9 + 6 };
        int up[3], nup = 0;
        for (int k = 0; k < 3; k++) { up[k] = p[k][2] > z0; nup += up[k]; }
        if (nup == 3) { if (push_tri(&nv, &nn, &cap, p[0], p[1], p[2], err)) goto done; continue; }
        if (nup == 0) continue;
        /* rotate so that the lone vertex (above for 1, below for 2) is p[0] in cyclic order */
        int lone = 0;
        for (int k = 0; k < 3; k++) if (up[k] == (nup == 1)) lone = k;
        const double *a = p[lone], *b = p[(lone + 1) % 3], *c = p[(lone + 2) % 3];
        double pab[3], pca[3], s0[3], s1[3];
        edge_at(a, b, z0, pab); edge_at(c, a, z0, pca);
        if (nup == 1) {
            if (push_tri(&nv, &nn, &cap, a, pab, pca, err)) goto done;
            memcpy(s0, pab, sizeof s0); memcpy(s1, pca, sizeof s1);
        } else {
            /* a below: b c above; quad pab b c pca */
            if (push_tri(&nv, &nn, &cap, pab, b, c, err) || push_tri(&nv, &nn, &cap, pab, c, pca, err)) goto done;
            memcpy(s0, pca, sizeof s0); memcpy(s1, pab, sizeof s1);
        }
        if (ns == scap) {
            size_t nc = scap ? scap * 2 : 256;
            clip_seg *t = realloc(seg, nc * sizeof *t);
            if (!t) { snprintf(err, SS_ERRLEN, "clip: out of memory"); goto done; }
            seg = t; scap = nc;
        }
        seg[ns++] = (clip_seg){ s0[0], s0[1], s1[0], s1[1] };
    }
    if (ns) {
        /* the cap: slabs between the distinct y of the outline's ends; in each, the edges crossing it sorted by x,
         * and the spans of nonzero winding filled */
        double *ys = malloc(2 * ns * sizeof *ys);
        clip_cross *cr = malloc(ns * sizeof *cr);
        if (!ys || !cr) { free(ys); free(cr); snprintf(err, SS_ERRLEN, "clip: out of memory"); goto done; }
        for (size_t k = 0; k < ns; k++) { ys[2 * k] = seg[k].y0; ys[2 * k + 1] = seg[k].y1; }
        SS_QSORT(ys, 2 * ns, sizeof *ys, cmp_dbl);
        size_t ny = 0;
        for (size_t k = 0; k < 2 * ns; k++) if (!ny || ys[k] != ys[ny - 1]) ys[ny++] = ys[k];
        for (size_t s = 0; s + 1 < ny; s++) {
            double ya = ys[s], yb = ys[s + 1], ym = (ya + yb) / 2;
            size_t nc = 0;
            for (size_t k = 0; k < ns; k++) {
                const clip_seg *g = seg + k;
                double lo = g->y0 < g->y1 ? g->y0 : g->y1, hi = g->y0 < g->y1 ? g->y1 : g->y0;
                if (lo > ya || hi < yb || lo == hi) continue;
                double f = 1 / (g->y1 - g->y0);
                cr[nc].xa = g->x0 + (ya - g->y0) * f * (g->x1 - g->x0);
                cr[nc].xb = g->x0 + (yb - g->y0) * f * (g->x1 - g->x0);
                cr[nc].xm = g->x0 + (ym - g->y0) * f * (g->x1 - g->x0);
                cr[nc].w = g->y1 > g->y0 ? 1 : -1;
                nc++;
            }
            SS_QSORT(cr, nc, sizeof *cr, cmp_cross);
            int w = 0; size_t left = 0;
            for (size_t k = 0; k < nc; k++) {
                int w1 = w + cr[k].w;
                if (w == 0 && w1 != 0) left = k;
                else if (w != 0 && w1 == 0) {
                    const clip_cross *l = cr + left, *r = cr + k;
                    double q0[3] = { l->xa, ya, z0 }, q1[3] = { r->xa, ya, z0 }, q2[3] = { r->xb, yb, z0 }, q3[3] = { l->xb, yb, z0 };
                    /* facing down (-z): clockwise seen from above */
                    if ((q1[0] > q0[0] && push_tri(&nv, &nn, &cap, q0, q2, q1, err))
                        || (q2[0] > q3[0] && push_tri(&nv, &nn, &cap, q0, q3, q2, err))) { free(ys); free(cr); goto done; }
                }
                w = w1;
            }
        }
        free(ys); free(cr);
    }
    if (!nn) { snprintf(err, SS_ERRLEN, "clip: nothing is left above z %.3f", z0); goto done; }
    free(m->v); m->v = nv; m->ntri = nn; nv = NULL;
    ss_mesh_bounds(m);
    rc = 0;
done:
    free(nv); free(seg);
    return rc;
}
