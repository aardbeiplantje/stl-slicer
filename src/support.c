/* Supports (PLAN.md §5.5, M4 v0): plan support points on a voxel grid of the
 * part, then build them as closed meshes.
 *
 * Planning, layer by layer from the bottom (the part in its print orientation):
 *   - what holds layer n: solid of layer n-1 and support columns;
 *   - a solid cell further than cantilever_mm from that (3-4 chamfer, through
 *     air) needs a tip; an island is the case with nothing in reach;
 *   - with slope_deg > 0, a cell further than window * cot(slope) from what was
 *     there slope_window_mm lower needs one too (a long shallow overhang);
 *   - greedy: at the first uncovered cell in scan order, the tip goes to the
 *     cell near it (within 0.7 x reach) that covers most uncovered cells; every
 *     cell within reach of a tip is covered. The tip touches the underside of
 *     the solid run it is in; its foot is the plate (or raft), or the part
 *     below (flagged: it marks that surface).
 * Lifted (lift_mm > 0), the whole bottom layer is held by tips on a raft, and
 * the whole peel load goes through the tips: with min_tips, more tips are
 * added on the part's underside (cells with open space down to the raft),
 * each at the cell farthest (in x/y) from every tip so far.
 * On the plate (lift_mm = 0), roofs within base_zone_mm of the plate are left
 * alone (pockets, as in orient.c) and only islands there get tips.
 *
 * Building: each support is a base cone, a shaft and a tip cone that goes
 * tip_depth_mm into the part; 12-sided, with the corner table as literals so
 * the output does not depend on libm. The raft is the convex hull of the base
 * cones plus a margin, extruded. The shells overlap the part and each other,
 * and the rasterizer's non-zero winding rule unions them.
 * No threads, fixed scan orders: deterministic. */
#include "stlslice.h"
#include "internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

void ss_support_opts_default(ss_support_opts *o) {
    o->cell_mm = 0;
    o->max_cells = 8000000;
    o->cantilever_mm = 3.0;
    o->slope_deg = 25;
    o->slope_window_mm = 2.0;
    o->base_zone_mm = 1.0;
    o->lift_mm = 0;
    o->raft_mm = 1.0;
    o->raft_margin_mm = 2.0;
    o->raft_chamfer_mm = 1.0;
    o->tip_d_mm = 0.4;
    o->tip_len_mm = 2.0;
    o->tip_depth_mm = 0.2;
    o->shaft_d_mm = 1.0;
    o->base_d_mm = 3.0;
    o->base_len_mm = 1.0;
    o->clear_mm = 0.3;
    o->route_max_mm = 10.0;
    o->merge_mm = 0;
    o->merge_levels = 1; o->merge2_mm = 0;
    o->max_points = 5000;
    o->min_tips = 0;
}

static double plan_cell(const ss_mesh *m, const ss_support_opts *o) {
    if (o->cell_mm > 0) return o->cell_mm;
    double dx = m->max[0] - m->min[0], dy = m->max[1] - m->min[1], dz = m->max[2] - m->min[2];
    double c = sqrt(dx * dx + dy * dy + dz * dz) / cbrt((double)o->max_cells);
    c = ceil(c * 100) / 100;
    return c < 0.5 ? 0.5 : c;
}

static int push_pt(ss_support_pt **pts, size_t *n, size_t *cap, ss_support_pt p, char *err) {
    if (*n == *cap) {
        size_t nc = *cap ? *cap * 2 : 64;
        ss_support_pt *np = realloc(*pts, nc * sizeof *np);
        if (!np) { snprintf(err, SS_ERRLEN, "out of memory (support points)"); return -1; }
        *pts = np; *cap = nc;
    }
    (*pts)[(*n)++] = p;
    return 0;
}

/* ---- exact contacts ----
 * The grid puts a tip at a cell boundary, up to half a cell from the real
 * underside. A vertical ray through each tip finds the mesh surfaces at that
 * (x, y): the tip moves to the underside nearest it (a face whose normal points
 * down), an on-part foot to the first top surface under it, and a surface between
 * the two means the shaft would run through the part. Triangles are matched to
 * points through the planning grid's cells, in a fixed order. */
typedef struct { double best_t, best_b, n_t[3]; int has_t, has_b; } snap_t;

static int ray_z(const double *t, double x, double y, int flip, double *z, int *down) {
    double x0 = t[0], y0 = t[1], x1 = t[3], y1 = t[4], x2 = t[6], y2 = t[7];
    double a = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0);
    if (a == 0) return 0;                                   /* vertical face */
    double w0 = (x1 - x) * (y2 - y) - (x2 - x) * (y1 - y);
    double w1 = (x2 - x) * (y0 - y) - (x0 - x) * (y2 - y);
    double w2 = (x0 - x) * (y1 - y) - (x1 - x) * (y0 - y);
    if (a > 0 ? (w0 < 0 || w1 < 0 || w2 < 0) : (w0 > 0 || w1 > 0 || w2 > 0)) return 0;
    *z = (w0 * t[2] + w1 * t[5] + w2 * t[8]) / a;
    *down = flip ? a > 0 : a < 0;                           /* normal z < 0: the underside */
    return 1;
}

static int snap_contacts(const ss_mesh *m, ss_support_pt *pts, size_t np, double c, double o_tip_len, ss_support_info *info, char *err) {
    double ox = info->origin_x, oy = info->origin_y, z0 = m->min[2];
    int gw = (int)ceil((m->max[0] - ox) / c) + 2, gh = (int)ceil((m->max[1] - oy) / c) + 2;
    int32_t *head = malloc((size_t)gw * gh * sizeof *head), *nxt = malloc(np * sizeof *nxt);
    snap_t *sn = calloc(np, sizeof *sn);
    if (!head || !nxt || !sn) { free(head); free(nxt); free(sn); snprintf(err, SS_ERRLEN, "out of memory (support contacts)"); return -1; }
    for (size_t q = 0; q < (size_t)gw * gh; q++) head[q] = -1;
    for (size_t i = np; i-- > 0;) {                          /* lists in point order */
        int px = (int)floor((pts[i].x - ox) / c), py = (int)floor((pts[i].y - oy) / c);
        px = px < 0 ? 0 : px >= gw ? gw - 1 : px;
        py = py < 0 ? 0 : py >= gh ? gh - 1 : py;
        size_t q = (size_t)py * gw + px;
        nxt[i] = head[q]; head[q] = (int32_t)i;
    }
    int flip = ss_mesh_volume(m) < 0;
    for (int pass = 0; pass < 2; pass++) {
        for (size_t k = 0; k < m->ntri; k++) {
            const double *t = m->v + k * 9;
            double bx0 = fmin(t[0], fmin(t[3], t[6])), bx1 = fmax(t[0], fmax(t[3], t[6]));
            double by0 = fmin(t[1], fmin(t[4], t[7])), by1 = fmax(t[1], fmax(t[4], t[7]));
            int u0 = (int)floor((bx0 - ox) / c), u1 = (int)floor((bx1 - ox) / c);
            int v0 = (int)floor((by0 - oy) / c), v1 = (int)floor((by1 - oy) / c);
            u0 = u0 < 0 ? 0 : u0; v0 = v0 < 0 ? 0 : v0;
            u1 = u1 >= gw ? gw - 1 : u1; v1 = v1 >= gh ? gh - 1 : v1;
            for (int v = v0; v <= v1; v++) for (int u = u0; u <= u1; u++)
                for (int32_t i = head[(size_t)v * gw + u]; i >= 0; i = nxt[i]) {
                    ss_support_pt *s = &pts[i];
                    double z; int down;
                    if (!ray_z(t, s->x, s->y, flip, &z, &down)) continue;
                    z -= z0;
                    if (pass == 0) {
                        if (down && fabs(z - s->z_top) <= c && (!sn[i].has_t || fabs(z - s->z_top) < fabs(sn[i].best_t - s->z_top)
                                                                || (fabs(z - s->z_top) == fabs(sn[i].best_t - s->z_top) && z < sn[i].best_t))) {
                            sn[i].best_t = z; sn[i].has_t = 1;
                            /* the face's outward normal: its winding, turned when the mesh is inside out */
                            double ux = t[3] - t[0], uy = t[4] - t[1], uz = t[5] - t[2], wx = t[6] - t[0], wy = t[7] - t[1], wz = t[8] - t[2];
                            double nx = uy * wz - uz * wy, ny = uz * wx - ux * wz, nz = ux * wy - uy * wx;
                            double nl = sqrt(nx * nx + ny * ny + nz * nz) * (flip ? -1 : 1);
                            if (nl != 0) { sn[i].n_t[0] = nx / nl; sn[i].n_t[1] = ny / nl; sn[i].n_t[2] = nz / nl; }
                        }
                        /* the foot goes down to the first top surface under it: the grid found the part within the
                           base radius, but on a curved floor the surface on the axis can be more than a cell lower */
                        if (s->on_part && !down && z <= s->z_base + c && (!sn[i].has_b || z > sn[i].best_b)) {
                            sn[i].best_b = z; sn[i].has_b = 1;
                        }
                    } else if (z > (s->routed ? s->z_top - o_tip_len : s->z_base) + 0.05 && z < s->z_top - 0.05) {
                        sn[i].has_b |= 2;                       /* a surface between foot and tip */
                    }
                }
        }
        if (pass == 0) {
            for (size_t i = 0; i < np; i++) {
                ss_support_pt *s = &pts[i];
                if (sn[i].has_t) {
                    double d = fabs(sn[i].best_t - s->z_top);
                    if (d > 1e-9) { info->snapped++; if (d > info->max_snap_mm) info->max_snap_mm = d; }
                    s->z_top = sn[i].best_t;
                    memcpy(s->n_top, sn[i].n_t, sizeof s->n_top);
                } else info->no_contact++;
                if (sn[i].has_b) {
                    double d = fabs(sn[i].best_b - s->z_base);
                    if (d > 1e-9) { info->snapped++; if (d > info->max_snap_mm) info->max_snap_mm = d; }
                    s->z_base = sn[i].best_b;
                }
                sn[i].has_b = 0;
            }
        }
    }
    for (size_t i = 0; i < np; i++) if (sn[i].has_b & 2) info->through_part++;
    free(head); free(nxt); free(sn);
    return 0;
}

/* clearance: points on a ring around each support (its radius plus clear_mm,
 * 12 directions), over the height of its base and shaft but not its tip cone
 * (nor its foot when it stands on the part); a part surface crossing the ring's
 * vertical line in that height range, or the line being inside the part
 * there (an odd number of surfaces above), means the support fuses with the part, as a raft foot did on the rim of a Lychee-printed lid */
static int touch_check(const ss_mesh *m, const ss_support_pt *pts, size_t np, double c, const ss_support_opts *o,
                       ss_support_info *info, char *err) {
    static const double C12c[12][2] = {
        {1, 0}, {0.8660254037844387, 0.5}, {0.5, 0.8660254037844387}, {0, 1}, {-0.5, 0.8660254037844387}, {-0.8660254037844387, 0.5},
        {-1, 0}, {-0.8660254037844387, -0.5}, {-0.5, -0.8660254037844387}, {0, -1}, {0.5, -0.8660254037844387}, {0.8660254037844387, -0.5}};
    size_t nq = np * 36;
    double ox = info->origin_x - 4 * c, oy = info->origin_y - 4 * c, z0 = m->min[2];
    int gw = (int)ceil((m->max[0] - ox) / c) + 8, gh = (int)ceil((m->max[1] - oy) / c) + 8;
    typedef struct { double x, y, za, zb; int32_t sup; } q_t;
    q_t *q = malloc(nq * sizeof *q);
    int32_t *head = malloc((size_t)gw * gh * sizeof *head), *nxt = malloc(nq * sizeof *nxt);
    unsigned char *hit = calloc(np, 1);
    int32_t *above = calloc(nq, sizeof *above);         /* surfaces above the segment: odd = its top is inside the part */
    if (!q || !head || !nxt || !hit || !above) { free(q); free(head); free(nxt); free(hit); free(above); snprintf(err, SS_ERRLEN, "out of memory (support clearance)"); return -1; }
    size_t k = 0;
    for (size_t i = 0; i < np; i++) {
        const ss_support_pt *s = &pts[i];
        double rfoot = s->on_part ? o->shaft_d_mm * 0.75 : o->base_d_mm / 2;
        int j2 = s->trunk2 > 0;                             /* a second-level trunk: its joined column, and its own above tz */
        double ztip = j2 ? s->jz : s->routed ? s->kz : s->z_top - o->tip_len_mm, zb1 = s->z_base + o->base_len_mm;
        double sx = j2 ? s->jx : s->routed ? s->kx : s->x, sy = j2 ? s->jy : s->routed ? s->ky : s->y;   /* a routed one: its column under the knee */
        for (int seg = 0; seg < (j2 ? 3 : 2); seg++) {
            double r = (seg == 0 ? rfoot : seg == 1 && j2 && s->jr > o->shaft_d_mm / 2 ? s->jr : o->shaft_d_mm / 2) + o->clear_mm;
            double za = seg == 0 ? s->z_base : seg == 1 ? zb1 : s->tz, zb = seg == 0 ? zb1 : seg == 1 ? ztip : s->kz;
            if (seg == 0 && s->on_part) za = zb;            /* the foot stands on the part on purpose */
            if (seg < 2 && zb > ztip) zb = ztip;
            double cx0 = seg == 2 ? s->kx : sx, cy0 = seg == 2 ? s->ky : sy;
            for (int d = 0; d < 12; d++) {
                q_t *e = &q[k++];
                /* nudged off exact grid values, so a ray rarely runs along a shared edge (the parity count below) */
                e->x = cx0 + r * C12c[d][0] + 1.2345e-7; e->y = cy0 + r * C12c[d][1] + 0.7654e-7;
                e->za = za; e->zb = zb; e->sup = (int32_t)i;
            }
        }
    }
    nq = k;                                             /* a second-level trunk has a third segment */
    for (size_t g = 0; g < (size_t)gw * gh; g++) head[g] = -1;
    for (size_t i = nq; i-- > 0;) {
        int px = (int)floor((q[i].x - ox) / c), py = (int)floor((q[i].y - oy) / c);
        px = px < 0 ? 0 : px >= gw ? gw - 1 : px;
        py = py < 0 ? 0 : py >= gh ? gh - 1 : py;
        size_t g = (size_t)py * gw + px;
        nxt[i] = head[g]; head[g] = (int32_t)i;
    }
    int flip = ss_mesh_volume(m) < 0;
    for (size_t t = 0; t < m->ntri; t++) {
        const double *tv = m->v + t * 9;
        double bx0 = fmin(tv[0], fmin(tv[3], tv[6])), bx1 = fmax(tv[0], fmax(tv[3], tv[6]));
        double by0 = fmin(tv[1], fmin(tv[4], tv[7])), by1 = fmax(tv[1], fmax(tv[4], tv[7]));
        int u0 = (int)floor((bx0 - ox) / c), u1 = (int)floor((bx1 - ox) / c);
        int v0 = (int)floor((by0 - oy) / c), v1 = (int)floor((by1 - oy) / c);
        u0 = u0 < 0 ? 0 : u0; v0 = v0 < 0 ? 0 : v0;
        u1 = u1 >= gw ? gw - 1 : u1; v1 = v1 >= gh ? gh - 1 : v1;
        for (int v = v0; v <= v1; v++) for (int u = u0; u <= u1; u++)
            for (int32_t i = head[(size_t)v * gw + u]; i >= 0; i = nxt[i]) {
                double z; int down;
                if (q[i].za >= q[i].zb || !ray_z(tv, q[i].x, q[i].y, flip, &z, &down)) continue;
                z -= z0;
                if (z > q[i].za && z < q[i].zb) hit[q[i].sup] = 1;
                else if (z >= q[i].zb) above[i]++;
            }
    }
    for (size_t i = 0; i < nq; i++) if (q[i].za < q[i].zb && (above[i] & 1)) hit[q[i].sup] = 1;
    for (size_t i = 0; i < np; i++) info->touch_part += hit[i];
    free(q); free(head); free(nxt); free(hit); free(above);
    return 0;
}

/* a way around the part for a support that would stand on it: from (px, py) at z_from (the bottom of its tip
 * cone) down at 45 deg to a knee at (u, v, kz), then straight down to z_floor (raft top or plate). Every cell the
 * slanted rod and the column pass, widened by their radius plus clear_mm, must be air; below z = 0 (lifted) it is.
 * The nearest knee wins (Chebyshev ring, then distance, then scan order). Returns 1 when found. */
/* the slanted rod from (x0, y0, z_from) down to (x1, y1, z_from - hz), widened by the shaft radius plus clear_mm,
 * passes only air (samples every quarter cell along it) */
static int rod_clear(const uint8_t *g, int gw, int gh, int nz, size_t plane, double c, double ox, double oy,
                     double x0, double y0, double x1, double y1, double z_from, double hz, const ss_support_opts *o) {
    int rc_s = (int)ceil((o->shaft_d_mm / 2 * 1.2 + o->clear_mm) / c);
    int ns = (int)ceil(hz * 1.41421356 / (c * 0.25)); if (ns < 1) ns = 1;
    for (int i = 0; i <= ns; i++) {
        double t = (double)i / ns;
        double X = x0 + t * (x1 - x0), Y = y0 + t * (y1 - y0), Z = z_from - t * hz;
        if (Z < 0) continue;
        int zc = (int)floor(Z / c); if (zc >= nz) zc = nz - 1;
        int cx = (int)floor((X - ox) / c), cy = (int)floor((Y - oy) / c);
        for (int b = -rc_s; b <= rc_s; b++) for (int a = -rc_s; a <= rc_s; a++) {
            if (a * a + b * b > rc_s * rc_s) continue;
            int U = cx + a, V = cy + b;
            if (U < 0 || V < 0 || U >= gw || V >= gh) continue;
            if (g[(size_t)zc * plane + (size_t)V * gw + U] || (zc + 1 < nz && g[(size_t)(zc + 1) * plane + (size_t)V * gw + U])) return 0;
        }
    }
    return 1;
}

/* the column at cell (u, v) from height zk down to the floor, with the base cone at its bottom, passes only air */
static int column_clear(const uint8_t *g, int gw, int gh, int nz, size_t plane, double c, int u, int v,
                        double zk, double z_floor, const ss_support_opts *o) {
    int rc_s = (int)ceil((o->shaft_d_mm / 2 * 1.2 + o->clear_mm) / c), rc_b = (int)ceil((o->base_d_mm / 2 + o->clear_mm) / c);
    int ztop = (int)floor(zk / c); if (ztop >= nz) ztop = nz - 1;
    for (int z = 0; z <= ztop; z++) {
        int r = z * c < z_floor + o->base_len_mm + c ? rc_b : rc_s;
        for (int b = -r; b <= r; b++) for (int a = -r; a <= r; a++) {
            if (a * a + b * b > r * r) continue;
            int U = u + a, V = v + b;
            if (U < 0 || V < 0 || U >= gw || V >= gh) continue;
            if (g[(size_t)z * plane + (size_t)V * gw + U]) return 0;
        }
    }
    return 1;
}

/* tree: supports that stand on the raft or plate (straight down, not routed, not inside a cavity) are grouped in a
 * fixed order: the first one left and its nearest neighbours within merge_mm (distance, then index), at most nmax.
 * The trunk stands on the grid cell under the group's centre; each member goes from below its tip cone at 45 deg to
 * the trunk's axis (a knee one cell down for a member on the axis), and its column is the trunk, so the columns
 * coincide and union. The rods and the trunk must pass air with the clearance, and the knees must leave a trunk
 * of at least base_len + 0.5 mm; a group that does not fit drops its farthest member until it does or is one. */
static int merge_trunks(const uint8_t *g, int gw, int gh, int nz, size_t plane, double c, double ox, double oy,
                        ss_support_pt *pts, size_t np, double z_floor, const ss_support_opts *o, ss_support_info *info, char *err) {
    if (o->merge_mm <= 0 || np < 2) return 0;
    double ta = o->tip_d_mm * o->tip_d_mm, sa = o->shaft_d_mm * o->shaft_d_mm;      /* areas over pi/4 */
    int nmax = ta > 0 ? (int)floor(sa / ta + 1e-9) : 4;
    if (nmax > 4) nmax = 4;
    if (nmax < 2) return 0;
    uint8_t *done = calloc(np, 1);
    if (!done) { snprintf(err, SS_ERRLEN, "out of memory (trunks)"); return -1; }
    double m2 = o->merge_mm * o->merge_mm;
    for (size_t i = 0; i < np; i++) {
        ss_support_pt *a = &pts[i];
        if (done[i] || a->on_part || a->internal || a->routed) continue;
        /* the nearest eligible ones, by distance then index (insertion into a short list) */
        size_t grp[4]; double gd[4]; int k = 1; grp[0] = i; gd[0] = 0;
        for (size_t j = i + 1; j < np; j++) {
            ss_support_pt *b = &pts[j];
            if (done[j] || b->on_part || b->internal || b->routed) continue;
            double d2 = (b->x - a->x) * (b->x - a->x) + (b->y - a->y) * (b->y - a->y);
            if (d2 > m2) continue;
            int at = k;
            while (at > 1 && gd[at - 1] > d2) at--;
            if (at >= nmax) continue;
            for (int q = (k < nmax ? k : nmax - 1); q > at; q--) { grp[q] = grp[q - 1]; gd[q] = gd[q - 1]; }
            grp[at] = j; gd[at] = d2;
            if (k < nmax) k++;
        }
        done[i] = 1;
        for (; k >= 2; k--) {
            double cx = 0, cy = 0;
            for (int q = 0; q < k; q++) { cx += pts[grp[q]].x / k; cy += pts[grp[q]].y / k; }
            int u = (int)floor((cx - ox) / c), v = (int)floor((cy - oy) / c);
            double tx = ox + (u + 0.5) * c, ty = oy + (v + 0.5) * c, top = -1e30, kz[4];
            int ok = 1;
            for (int q = 0; q < k && ok; q++) {
                const ss_support_pt *s = &pts[grp[q]];
                double zf = s->z_top - o->tip_len_mm;
                double d = sqrt((s->x - tx) * (s->x - tx) + (s->y - ty) * (s->y - ty));
                if (d < c) d = c;
                kz[q] = zf - d;
                if (kz[q] < z_floor + o->base_len_mm + 0.5 ||
                    !rod_clear(g, gw, gh, nz, plane, c, ox, oy, s->x, s->y, tx, ty, zf, d, o)) ok = 0;
                if (kz[q] > top) top = kz[q];
            }
            if (!ok || !column_clear(g, gw, gh, nz, plane, c, u, v, top, z_floor, o)) continue;
            for (int q = 0; q < k; q++) {
                ss_support_pt *s = &pts[grp[q]];
                s->routed = 1; s->kx = tx; s->ky = ty; s->kz = kz[q]; s->z_base = z_floor; s->trunk = info->trunks + 1;
                done[grp[q]] = 1;
            }
            info->trunks++; info->merged += k;
            break;
        }
    }
    free(done);
    return 0;
}

/* tree, second level: trunks whose axes lie within merge_mm of each other join in pairs (the first one left and
 * its nearest, by distance then id). The joined axis is the grid cell under their midpoint; each trunk's column
 * ends one cell below its lowest knee and goes at 45 deg to that axis, and the joined column, of the tip area of
 * all its tips (at most 1.2 shafts across, which the clearance checks allow for), stands from there to the floor.
 * The rods and the column must pass air with the clearance. */
static int merge_trunks2(const uint8_t *g, int gw, int gh, int nz, size_t plane, double c, double ox, double oy,
                         ss_support_pt *pts, size_t np, double z_floor, const ss_support_opts *o, ss_support_info *info, char *err) {
    int nt = info->trunks;
    if (o->merge_mm <= 0 || o->merge_levels < 2 || nt < 2) return 0;
    double *ax = calloc((size_t)nt + 1, sizeof *ax), *ay = calloc((size_t)nt + 1, sizeof *ay), *kmin = malloc(((size_t)nt + 1) * sizeof *kmin);
    int *cnt = calloc((size_t)nt + 1, sizeof *cnt); uint8_t *used = calloc((size_t)nt + 1, 1);
    if (!ax || !ay || !kmin || !cnt || !used) { free(ax); free(ay); free(kmin); free(cnt); free(used); snprintf(err, SS_ERRLEN, "out of memory (trunks)"); return -1; }
    for (int t = 0; t <= nt; t++) kmin[t] = 1e30;
    for (size_t i = 0; i < np; i++) {
        int t = pts[i].trunk;
        if (t <= 0 || t > nt) continue;
        ax[t] = pts[i].kx; ay[t] = pts[i].ky; cnt[t]++;
        if (pts[i].kz < kmin[t]) kmin[t] = pts[i].kz;
    }
    double mr = o->merge2_mm > 0 ? o->merge2_mm : o->merge_mm;
    double m2 = mr * mr, ta = o->tip_d_mm * o->tip_d_mm, cap = 1.44 * o->shaft_d_mm * o->shaft_d_mm;
    for (int a = 1; a <= nt; a++) {
        if (used[a] || !cnt[a]) continue;
        int bb = 0; double bd = 0;
        for (int b2 = a + 1; b2 <= nt; b2++) {
            if (used[b2] || !cnt[b2]) continue;
            double d2 = (ax[b2] - ax[a]) * (ax[b2] - ax[a]) + (ay[b2] - ay[a]) * (ay[b2] - ay[a]);
            if (d2 > m2 || (cnt[a] + cnt[b2]) * ta > cap + 1e-12) continue;
            if (!bb || d2 < bd) { bb = b2; bd = d2; }
        }
        if (!bb) continue;
        double mx = (ax[a] + ax[bb]) / 2, my = (ay[a] + ay[bb]) / 2;
        int u = (int)floor((mx - ox) / c), v = (int)floor((my - oy) / c);
        double jx = ox + (u + 0.5) * c, jy = oy + (v + 0.5) * c;
        int tt[2] = {a, bb}, ok = 1; double tz[2], jz[2], top = -1e30;
        for (int q = 0; q < 2 && ok; q++) {
            int t = tt[q];
            tz[q] = kmin[t] - c;
            double d = sqrt((ax[t] - jx) * (ax[t] - jx) + (ay[t] - jy) * (ay[t] - jy));
            if (d < c) d = c;
            jz[q] = tz[q] - d;
            if (jz[q] < z_floor + o->base_len_mm + 0.5 || !rod_clear(g, gw, gh, nz, plane, c, ox, oy, ax[t], ay[t], jx, jy, tz[q], d, o)) ok = 0;
            if (jz[q] > top) top = jz[q];
        }
        if (!ok || !column_clear(g, gw, gh, nz, plane, c, u, v, top, z_floor, o)) continue;
        double jr = o->tip_d_mm / 2 * sqrt((double)(cnt[a] + cnt[bb]));
        if (jr < o->shaft_d_mm / 2) jr = o->shaft_d_mm / 2;
        info->trunks2++;
        for (size_t i = 0; i < np; i++) {
            int q = pts[i].trunk == a ? 0 : pts[i].trunk == bb ? 1 : -1;
            if (q < 0) continue;
            pts[i].trunk2 = info->trunks2; pts[i].tz = tz[q]; pts[i].jx = jx; pts[i].jy = jy; pts[i].jz = jz[q]; pts[i].jr = jr;
        }
        used[a] = used[bb] = 1;
    }
    free(ax); free(ay); free(kmin); free(cnt); free(used);
    return 0;
}

static int route(const uint8_t *g, int gw, int gh, int nz, size_t plane, double c, double ox, double oy,
                 int px, int py, double z_from, double z_floor, const ss_support_opts *o, double *kx, double *ky, double *kz) {
    int dmax = (int)floor(o->route_max_mm / c);
    double x0 = ox + (px + 0.5) * c, y0 = oy + (py + 0.5) * c;
    for (int d = 1; d <= dmax; d++) {
        long best2 = -1; int bu = 0, bv = 0;
        for (int dv = -d; dv <= d; dv++) for (int du = -d; du <= d; du++) {
            if ((du < 0 ? -du : du) != d && (dv < 0 ? -dv : dv) != d) continue;     /* the ring only */
            int u = px + du, v = py + dv;                  /* outside the grid is air: a knee may go there */
            long d2 = (long)du * du + (long)dv * dv;
            if (best2 >= 0 && d2 >= best2) continue;
            double hz = sqrt((double)d2) * c;
            double zk = z_from - hz;
            if (zk < z_floor + o->base_len_mm + 0.5) continue;
            if (!rod_clear(g, gw, gh, nz, plane, c, ox, oy, x0, y0, x0 + du * c, y0 + dv * c, z_from, hz, o) ||
                !column_clear(g, gw, gh, nz, plane, c, u, v, zk, z_floor, o)) continue;
            best2 = d2; bu = u; bv = v;
        }
        if (best2 >= 0) {
            *kx = ox + (bu + 0.5) * c; *ky = oy + (bv + 0.5) * c; *kz = z_from - sqrt((double)best2) * c;
            return 1;
        }
    }
    return 0;
}

/* a tip at cell pq of layer n would stand on the part one layer down (within the foot radius), with a gap of
 * less than a cell: too short to build, so it is never placed (the planner then skips it) */
static int short_tip(const uint8_t *g, size_t plane, int gw, int gh, int n, size_t pq, int foot_r) {
    if (n == 0 || g[(size_t)(n - 1) * plane + pq]) return 0;
    int px = (int)(pq % gw), py = (int)(pq / gw);
    for (int v = py - foot_r; v <= py + foot_r; v++) for (int u = px - foot_r; u <= px + foot_r; u++) {
        if (u < 0 || v < 0 || u >= gw || v >= gh) continue;
        if ((u - px) * (u - px) + (v - py) * (v - py) > foot_r * foot_r) continue;
        if (g[(size_t)(n - 1) * plane + (size_t)v * gw + u]) return 1;
    }
    return 0;
}

int ss_support_plan(const ss_mesh *m0, const ss_support_opts *o, ss_support_pt **pts_out,
                    ss_support_info *info, char *err) {
    memset(info, 0, sizeof *info);
    *pts_out = NULL;
    double c = plan_cell(m0, o);
    double lift = o->lift_mm > 0 ? ceil(o->lift_mm / c - 1e-9) * c : 0;   /* whole cells: the check samples the same layers */
    double ox = m0->min[0] - 2 * c, oy = m0->min[1] - 2 * c;
    int gw = (int)ceil((m0->max[0] - ox) / c) + 2, gh = (int)ceil((m0->max[1] - oy) / c) + 2;
    double H = m0->max[2] - m0->min[2];
    int nz = (int)ceil(H / c); if (nz < 1) nz = 1;
    size_t plane = (size_t)gw * gh, N = plane * nz;
    info->cell_mm = c; info->origin_x = ox; info->origin_y = oy;
    if (N > o->max_cells * 2 + plane * 4) { snprintf(err, SS_ERRLEN, "support grid too large (%zu cells)", N); return -1; }

    ss_mesh m; memset(&m, 0, sizeof m);
    if (ss_mesh_append(&m, m0, err)) return -1;
    ss_mesh_translate(&m, -ox, -oy, -m0->min[2]);
    uint8_t *g = calloc(N, 1), *S = calloc(N, 1), *cand = calloc(plane, 1), *cov = calloc(plane, 1), *lab = calloc(plane, 1);
    int32_t *dist = malloc(plane * sizeof *dist), *dist2 = malloc(plane * sizeof *dist2), *stack = malloc(plane * sizeof *stack);
    ss_support_pt *pts = NULL; size_t np = 0, cap = 0;
    ss_raster *r = NULL;
    uint8_t *outair = NULL;
    int rc = -1;
    if (!g || !S || !cand || !cov || !lab || !dist || !dist2 || !stack) { snprintf(err, SS_ERRLEN, "out of memory (support grid)"); goto done; }
    {
        ss_params p; ss_params_default_saturn4(&p);
        p.res_x = gw; p.res_y = gh; p.size_x = gw * c; p.size_y = gh * c;
        p.flip_rows = p.flip_cols = 0; p.aa_level = 1; p.layer_mm = c;
        r = ss_raster_new(&m, &p, err);
        if (!r) goto done;
        for (int z = 0; z < nz; z++) {
            const uint8_t *rle; size_t len;
            if (ss_raster_layer(r, (z + 1) * c, &rle, &len, NULL, err)) goto done;
            if (ss_decode_binary(rle, len, g + (size_t)z * plane, plane)) { snprintf(err, SS_ERRLEN, "support: bad raster layer %d", z); goto done; }
        }
        ss_raster_free(r); r = NULL;
    }
    /* air that reaches the outside (sides, top; below too when lifted): a support
     * whose tip is in other air stands inside a closed cavity and leaves no mark */
    outair = calloc(N, 1);
    int32_t *fl = malloc(N * sizeof *fl);
    if (!outair || !fl) { free(fl); snprintf(err, SS_ERRLEN, "out of memory (support grid)"); goto done; }
    {
        static const int dx6[6] = {1, -1, 0, 0, 0, 0}, dy6[6] = {0, 0, 1, -1, 0, 0}, dz6[6] = {0, 0, 0, 0, 1, -1};
        size_t sp = 0;
        for (size_t i = 0; i < N; i++) {
            if (g[i]) continue;
            int z = (int)(i / plane), q = (int)(i % plane), y = q / gw, x = q % gw;
            if (x == 0 || y == 0 || x == gw - 1 || y == gh - 1 || z == nz - 1 || (z == 0 && lift > 0)) { outair[i] = 1; fl[sp++] = (int32_t)i; }
        }
        while (sp) {
            size_t i = (size_t)fl[--sp]; int z = (int)(i / plane), q = (int)(i % plane), y = q / gw, x = q % gw;
            for (int k = 0; k < 6; k++) {
                int X = x + dx6[k], Y = y + dy6[k], Z = z + dz6[k];
                if (X < 0 || Y < 0 || Z < 0 || X >= gw || Y >= gh || Z >= nz) continue;
                size_t j = (size_t)Z * plane + (size_t)Y * gw + X;
                if (!g[j] && !outair[j]) { outair[j] = 1; fl[sp++] = (int32_t)j; }
            }
        }
    }
    free(fl);

    const int32_t INF = INT32_MAX / 2;
    double reach = o->cantilever_mm / c;                    /* cells */
    int32_t R3 = (int32_t)floor(reach * 3);                 /* chamfer units */
    int rr = (int)floor(reach), rw = (int)floor(reach * 0.7);
    if (rw < 1) rw = 1;
    int32_t reach2 = (int32_t)floor(reach * reach);
    int k_win = (int)ceil(o->slope_window_mm / c - 1e-9); if (k_win < 1) k_win = 1;
    double foot_raft = lift > 0 ? (o->raft_mm > 0 ? o->raft_mm : 0) - lift : 0;
    int foot_r = (int)floor(o->base_d_mm / 2 / c);           /* cells around the foot checked for the part below */

    for (int n = 0; n < nz; n++) {
        const uint8_t *L = g + (size_t)n * plane;
        if (n == 0 && lift <= 0) continue;                  /* on the plate */
        int base_zone = lift <= 0 && n * c < o->base_zone_mm;
        memset(cand, 0, plane); memset(cov, 0, plane);
        /* what holds layer n: solid or a support column in layer n-1 */
        for (size_t q = 0; q < plane; q++) {
            int below = n > 0 && (g[(size_t)(n - 1) * plane + q] || S[(size_t)(n - 1) * plane + q]);
            dist[q] = (L[q] && below) ? 0 : INF;
        }
        ss_chamfer(dist, gw, gh);
        /* islands: 8-connected components with nothing below */
        memset(lab, 0, plane);
        for (size_t q = 0; q < plane; q++) {
            if (!L[q] || lab[q]) continue;
            int sp = 0, held = 0; size_t first = q;
            lab[q] = 1; stack[sp++] = (int32_t)q;
            /* first pass: is any cell held? */
            size_t cnt = 0;
            while (sp) {
                size_t j = (size_t)stack[--sp]; int y = (int)(j / gw), x = (int)(j % gw);
                cnt++;
                if (dist[j] == 0) held = 1;
                for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) {
                    int X = x + dx, Y = y + dy;
                    if (X < 0 || Y < 0 || X >= gw || Y >= gh) continue;
                    size_t k = (size_t)Y * gw + X;
                    if (L[k] && !lab[k]) { lab[k] = 1; stack[sp++] = (int32_t)k; }
                }
            }
            if (held) continue;
            /* second pass: mark the island's cells */
            sp = 0; lab[first] = 2; stack[sp++] = (int32_t)first;
            while (sp) {
                size_t j = (size_t)stack[--sp]; int y = (int)(j / gw), x = (int)(j % gw);
                cand[j] = n == 0 ? SS_SUP_BASE : SS_SUP_ISLAND;
                for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) {
                    int X = x + dx, Y = y + dy;
                    if (X < 0 || Y < 0 || X >= gw || Y >= gh) continue;
                    size_t k = (size_t)Y * gw + X;
                    if (L[k] && lab[k] == 1) { lab[k] = 2; stack[sp++] = (int32_t)k; }
                }
            }
            (void)cnt;
        }
        /* cantilever beyond reach (not in the base zone: pocket roofs at the plate) */
        if (!base_zone)
            for (size_t q = 0; q < plane; q++)
                if (L[q] && !cand[q] && dist[q] > R3) cand[q] = SS_SUP_CANTILEVER;
        /* shallow overhangs over the window */
        if (o->slope_deg > 0 && n > 0 && !base_zone) {
            int nb = n - k_win < 0 ? 0 : n - k_win;
            for (size_t q = 0; q < plane; q++) {
                int below = g[(size_t)nb * plane + q] || S[(size_t)nb * plane + q];
                dist2[q] = below ? 0 : INF;                  /* any solid below, as orient.c */
            }
            if (ss_chamfer(dist2, gw, gh)) {
                double lim = (n - nb) * c / tan(o->slope_deg * M_PI / 180) / c * 3;
                for (size_t q = 0; q < plane; q++)
                    if (L[q] && !cand[q] && dist2[q] < INF && dist2[q] > lim) cand[q] = SS_SUP_SHALLOW;
            }
        }
        /* greedy tips */
        for (size_t q = 0; q < plane; q++) {
            if (!cand[q] || cov[q]) continue;
            int qy = (int)(q / gw), qx = (int)(q % gw);
            int reason = cand[q];
            /* the tip's cell: in layer n's solid; for holding layer n (island, cantilever, base) one with nothing below */
            long best = -1; size_t bp = q;
            for (int y = qy - rw; y <= qy + rw; y++) for (int x = qx - rw; x <= qx + rw; x++) {
                if (x < 0 || y < 0 || x >= gw || y >= gh) continue;
                if ((x - qx) * (x - qx) + (y - qy) * (y - qy) > rw * rw) continue;
                size_t pq = (size_t)y * gw + x;
                if (!L[pq]) continue;
                if (reason != SS_SUP_SHALLOW && dist[pq] == 0) continue;
                if (short_tip(g, plane, gw, gh, n, pq, foot_r)) continue;
                long cnt = 0;
                for (int v = y - rr; v <= y + rr; v++) for (int u = x - rr; u <= x + rr; u++) {
                    if (u < 0 || v < 0 || u >= gw || v >= gh) continue;
                    if ((u - x) * (u - x) + (v - y) * (v - y) > reach2) continue;
                    size_t k = (size_t)v * gw + u;
                    if (cand[k] && !cov[k]) cnt++;
                }
                if (cnt > best) { best = cnt; bp = pq; }
            }
            int px = (int)(bp % gw), py = (int)(bp / gw);
            cov[q] = 1;
            /* no cell near q takes a tip (each would stand on the part right below): q is left to that part, and
               its neighbours are not counted as covered, so they get their own tips (the maze cover, tilted) */
            if (best < 0 && short_tip(g, plane, gw, gh, n, bp, foot_r)) continue;
            for (int v = py - rr; v <= py + rr; v++) for (int u = px - rr; u <= px + rr; u++) {
                if (u < 0 || v < 0 || u >= gw || v >= gh) continue;
                if ((u - px) * (u - px) + (v - py) * (v - py) > reach2) continue;
                cov[(size_t)v * gw + u] = 1;
            }
            /* contact: the underside of the solid run at (bp, n) */
            int k = n;
            while (k > 0 && g[(size_t)(k - 1) * plane + bp]) k--;
            if (k == 0 && lift <= 0) continue;              /* stands on the plate already */
            /* foot: the part below (any cell within the base radius), else the plate / raft */
            int foot = -1;
            for (int z = k - 1; z >= 0 && foot < 0; z--) {
                for (int v = py - foot_r; v <= py + foot_r && foot < 0; v++) for (int u = px - foot_r; u <= px + foot_r; u++) {
                    if (u < 0 || v < 0 || u >= gw || v >= gh) continue;
                    if ((u - px) * (u - px) + (v - py) * (v - py) > foot_r * foot_r) continue;
                    if (g[(size_t)z * plane + (size_t)v * gw + u]) { foot = z; break; }
                }
            }
            ss_support_pt sp; memset(&sp, 0, sizeof sp);
            sp.x = ox + (px + 0.5) * c; sp.y = oy + (py + 0.5) * c;
            sp.z_top = k * c;
            sp.reason = reason;
            sp.on_part = foot >= 0;
            sp.z_base = foot >= 0 ? (foot + 1) * c : foot_raft;
            sp.internal = sp.on_part && k > 0 && !outair[(size_t)(k - 1) * plane + bp];
            if (sp.on_part && sp.z_top - sp.z_base < c * 0.5) continue;   /* a gap of less than a cell: holds itself */
            /* standing on the part would mark it: go around it when there is a way (not from inside a closed cavity) */
            if (sp.on_part && !sp.internal && o->route_max_mm > 0 && sp.z_top - o->tip_len_mm > 0 &&
                route(g, gw, gh, nz, plane, c, ox, oy, px, py, sp.z_top - o->tip_len_mm, foot_raft, o, &sp.kx, &sp.ky, &sp.kz)) {
                sp.routed = 1; sp.on_part = 0; sp.z_base = foot_raft;
            }
            if ((int)np >= o->max_points) {
                snprintf(err, SS_ERRLEN, "more than %d support points: choose another orientation", o->max_points);
                goto done;
            }
            if (push_pt(&pts, &np, &cap, sp, err)) goto done;
            {
                int z0 = sp.routed ? (int)floor((sp.z_top - o->tip_len_mm) / c) : foot >= 0 ? foot + 1 : 0;
                for (int z = z0 < 0 ? 0 : z0; z < k; z++) S[(size_t)z * plane + bp] = 1;
            }
            info->by_reason[reason]++;
            if (sp.on_part) info->on_part++;
            if (sp.routed) info->routed++;
            if (sp.internal) info->internal++;
            /* a tip in this layer holds layer n where it touches */
            if (k == n) dist[bp] = 0;
        }
    }
    /* peel load: enough tips on the raft for a lifted part */
    if (lift > 0 && o->min_tips > 0) {
        size_t held = 0;
        for (size_t i = 0; i < np; i++) if (!pts[i].on_part) held++;
        if (held < (size_t)o->min_tips) {
            /* the underside: solid cells with air below all the way down (the lowest solid cell of each column) */
            int32_t *low = malloc(plane * sizeof *low);
            double *md = malloc(plane * sizeof *md);
            if (!low || !md) { free(low); free(md); snprintf(err, SS_ERRLEN, "out of memory (support grid)"); goto done; }
            for (size_t q = 0; q < plane; q++) {
                low[q] = -1;
                for (int z = 0; z < nz; z++) if (g[(size_t)z * plane + q]) { low[q] = z; break; }
                md[q] = INFINITY;
            }
            for (size_t i = 0; i < np; i++) {
                if (pts[i].on_part) continue;
                double tx = (pts[i].x - ox) / c - 0.5, ty = (pts[i].y - oy) / c - 0.5;
                for (size_t q = 0; q < plane; q++) {
                    if (low[q] < 0) continue;
                    double dx = (double)(q % gw) - tx, dy = (double)(q / gw) - ty, d = dx * dx + dy * dy;
                    if (d < md[q]) md[q] = d;
                }
            }
            int bad = 0;
            while (held < (size_t)o->min_tips && !bad) {
                size_t bq = 0; double bd = -1;
                for (size_t q = 0; q < plane; q++) if (low[q] >= 0 && md[q] > bd) { bd = md[q]; bq = q; }
                if (bd < 1) break;                           /* every underside cell has a tip next to it */
                int px = (int)(bq % gw), py = (int)(bq / gw);
                ss_support_pt sp; memset(&sp, 0, sizeof sp);
                sp.x = ox + (px + 0.5) * c; sp.y = oy + (py + 0.5) * c;
                sp.z_top = low[bq] * c; sp.z_base = foot_raft; sp.reason = SS_SUP_PEEL; sp.on_part = 0; sp.internal = 0;
                if ((int)np >= o->max_points) { snprintf(err, SS_ERRLEN, "more than %d support points: choose another orientation", o->max_points); bad = 1; break; }
                if (push_pt(&pts, &np, &cap, sp, err)) { bad = 1; break; }
                info->by_reason[SS_SUP_PEEL]++; held++;
                for (size_t q = 0; q < plane; q++) {
                    if (low[q] < 0) continue;
                    double dx = (double)((int)(q % gw) - px), dy = (double)((int)(q / gw) - py), d = dx * dx + dy * dy;
                    if (d < md[q]) md[q] = d;
                }
            }
            free(low); free(md);
            if (bad) goto done;
        }
    }
    if (np && (snap_contacts(m0, pts, np, c, o->tip_len_mm, info, err) ||
               merge_trunks(g, gw, gh, nz, plane, c, ox, oy, pts, np, foot_raft, o, info, err) ||
               merge_trunks2(g, gw, gh, nz, plane, c, ox, oy, pts, np, foot_raft, o, info, err) ||
               touch_check(m0, pts, np, c, o, info, err))) goto done;
    info->npts = np;
    *pts_out = pts; pts = NULL;
    rc = 0;
done:
    if (r) ss_raster_free(r);
    free(pts); free(g); free(S); free(cand); free(cov); free(lab); free(dist); free(dist2); free(stack); free(outair);
    ss_mesh_free(&m);
    return rc;
}

/* ---- building ---- */

/* corners of a 12-gon, counter-clockwise from +x: literals, so no libm in the output */
static const double C12[12][2] = {
    {1, 0}, {0.8660254037844387, 0.5}, {0.5, 0.8660254037844387}, {0, 1},
    {-0.5, 0.8660254037844387}, {-0.8660254037844387, 0.5}, {-1, 0}, {-0.8660254037844387, -0.5},
    {-0.5, -0.8660254037844387}, {0, -1}, {0.5, -0.8660254037844387}, {0.8660254037844387, -0.5},
};

typedef struct { double *v; size_t n, cap; int flip; } tribuf;

static int tri(tribuf *b, const double a[3], const double p[3], const double q[3]) {
    if (b->n == b->cap) {
        size_t nc = b->cap ? b->cap * 2 : 1024;
        double *nv = realloc(b->v, nc * 9 * sizeof *nv);
        if (!nv) return -1;
        b->v = nv; b->cap = nc;
    }
    double *t = b->v + b->n * 9;
    const double *B = b->flip ? q : p, *C = b->flip ? p : q;
    memcpy(t, a, 3 * sizeof *t); memcpy(t + 3, B, 3 * sizeof *t); memcpy(t + 6, C, 3 * sizeof *t);
    b->n++;
    return 0;
}

/* a closed prism between two convex rings (same count, counter-clockwise from above) */
static int prism(tribuf *b, const double (*bot)[3], const double (*top)[3], int k) {
    double cb[3] = {0, 0, bot[0][2]}, ct[3] = {0, 0, top[0][2]};
    for (int i = 0; i < k; i++) { cb[0] += bot[i][0] / k; cb[1] += bot[i][1] / k; ct[0] += top[i][0] / k; ct[1] += top[i][1] / k; }
    for (int i = 0; i < k; i++) {
        int j = (i + 1) % k;
        if (tri(b, cb, bot[j], bot[i]) || tri(b, ct, top[i], top[j]) ||
            tri(b, bot[i], bot[j], top[j]) || tri(b, bot[i], top[j], top[i])) return -1;
    }
    return 0;
}

static int frustum(tribuf *b, double x, double y, double z0, double r0, double z1, double r1) {
    double bot[12][3], top[12][3];
    for (int i = 0; i < 12; i++) {
        bot[i][0] = x + r0 * C12[i][0]; bot[i][1] = y + r0 * C12[i][1]; bot[i][2] = z0;
        top[i][0] = x + r1 * C12[i][0]; top[i][1] = y + r1 * C12[i][1]; top[i][2] = z1;
    }
    return prism(b, (const double (*)[3])bot, (const double (*)[3])top, 12);
}

static double cross2(const double *o, const double *a, const double *b) {
    return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0]);
}
static int cmp_xy(const void *pa, const void *pb) {
    const double *a = pa, *b = pb;
    if (a[0] != b[0]) return a[0] < b[0] ? -1 : 1;
    if (a[1] != b[1]) return a[1] < b[1] ? -1 : 1;
    if (a[2] != b[2]) return a[2] < b[2] ? -1 : 1;    /* the same point around two feet: a fixed order */
    if (a[3] != b[3]) return a[3] < b[3] ? -1 : 1;
    return 0;
}

/* convex hull (Andrew), counter-clockwise; pts is n x 4, sorted in place; hull gets at most n+1 points */
/* each point is x, y and the foot it is around (carried along) */
static int hull2(double *pts, int n, double *hull) {
    SS_QSORT(pts, (size_t)n, 4 * sizeof *pts, cmp_xy);
    int k = 0;
    for (int i = 0; i < n; i++) {
        while (k >= 2 && cross2(hull + 4 * (k - 2), hull + 4 * (k - 1), pts + 4 * i) <= 0) k--;
        memcpy(hull + 4 * k, pts + 4 * i, 4 * sizeof *pts); k++;
    }
    for (int i = n - 2, t = k + 1; i >= 0; i--) {
        while (k >= t && cross2(hull + 4 * (k - 2), hull + 4 * (k - 1), pts + 4 * i) <= 0) k--;
        memcpy(hull + 4 * k, pts + 4 * i, 4 * sizeof *pts); k++;
    }
    return k > 1 ? k - 1 : k;
}

int ss_support_build(const ss_mesh *m0, const ss_support_pt *pts, size_t n,
                     const ss_support_opts *o, ss_mesh *out, ss_support_info *info, char *err) {
    double c = info->cell_mm > 0 ? info->cell_mm : plan_cell(m0, o);
    double lift = o->lift_mm > 0 ? ceil(o->lift_mm / c - 1e-9) * c : 0;
    ss_mesh part; memset(&part, 0, sizeof part);
    if (ss_mesh_append(&part, m0, err)) return -1;
    ss_mesh_translate(&part, 0, 0, lift - m0->min[2]);
    tribuf b = {NULL, 0, 0, ss_mesh_volume(&part) < 0};    /* same winding as the part, so the shells add up */
    int raft = lift > 0 && o->raft_mm > 0 && n > 0;
    double rt = o->tip_d_mm / 2, rs = o->shaft_d_mm / 2, rb = o->base_d_mm / 2;
    double *hp = NULL, *hull = NULL;
    size_t *ttop = NULL, *t2top = NULL;
    /* a shared trunk's column comes with its highest member (the lowest index on a tie) */
    int ntr = 0;
    for (size_t i = 0; i < n; i++) if (pts[i].trunk > ntr) ntr = pts[i].trunk;
    if (ntr) ttop = malloc(((size_t)ntr + 1) * sizeof *ttop);
    if (ntr && !ttop) { snprintf(err, SS_ERRLEN, "out of memory (trunks)"); goto fail; }
    for (int t = 0; ntr && t <= ntr; t++) ttop[t] = SIZE_MAX;
    for (size_t i = 0; i < n; i++) {
        int t = pts[i].trunk;
        if (t > 0 && (ttop[t] == SIZE_MAX || pts[i].kz > pts[ttop[t]].kz)) ttop[t] = i;
    }
    /* a second-level trunk's joined column comes with the member whose trunk arrives highest */
    int nt2 = 0;
    for (size_t i = 0; i < n; i++) if (pts[i].trunk2 > nt2) nt2 = pts[i].trunk2;
    if (nt2) t2top = malloc(((size_t)nt2 + 1) * sizeof *t2top);
    if (nt2 && !t2top) { snprintf(err, SS_ERRLEN, "out of memory (trunks)"); goto fail; }
    for (int t = 0; nt2 && t <= nt2; t++) t2top[t] = SIZE_MAX;
    for (size_t i = 0; i < n; i++) {
        int t = pts[i].trunk2;                              /* among the members that build their trunk's column */
        if (t > 0 && pts[i].trunk > 0 && ttop[pts[i].trunk] == i && (t2top[t] == SIZE_MAX || pts[i].jz > pts[t2top[t]].jz)) t2top[t] = i;
    }
    for (size_t i = 0; i < n; i++) {
        const ss_support_pt *s = &pts[i];
        double zt = s->z_top + lift + o->tip_depth_mm;     /* into the part */
        double zb = s->z_base + lift;
        if (s->on_part) zb -= o->tip_depth_mm;              /* into the part below */
        else if (raft) zb -= 0.2;                            /* into the raft */
        else zb = 0;                                         /* on the plate */
        double h = zt - zb;
        if (h <= 0) continue;
        int bad;
        double rfoot = s->on_part ? rs * 1.5 : rb;          /* a smaller foot on the part */
        if (s->routed) {
            /* tip cone at (x, y); a rod at 45 deg to the knee (horizontal rings, widened so its true section is
               no thinner than the shaft); the column from the knee down, with its base cone */
            double ze = s->z_top + lift - o->tip_len_mm, zk = s->kz + lift, rr = rs * 1.42;
            if (rr < 1.2 * c) rr = 1.2 * c;                 /* the check's grid sees each layer of the rod overlap the one below */
            double bot[12][3], top[12][3];
            for (int j = 0; j < 12; j++) {
                bot[j][0] = s->kx + rr * C12[j][0]; bot[j][1] = s->ky + rr * C12[j][1]; bot[j][2] = zk;
                top[j][0] = s->x + rr * C12[j][0]; top[j][1] = s->y + rr * C12[j][1]; top[j][2] = ze + 0.05;
            }
            double z1 = zb + o->base_len_mm;
            int column = s->trunk <= 0 || ttop[s->trunk] == i;
            bad = frustum(&b, s->x, s->y, ze, rs, zt, rt) ||
                  prism(&b, (const double (*)[3])bot, (const double (*)[3])top, 12);
            if (!bad && column && s->trunk2 > 0) {
                /* the trunk's column down to tz, a rod at 45 deg to the joined axis; the joined column once */
                double tzl = s->tz + lift, jzl = s->jz + lift, jr = s->jr > rs ? s->jr : rs;
                double b2[12][3], t2[12][3];
                for (int j = 0; j < 12; j++) {
                    b2[j][0] = s->jx + rr * C12[j][0]; b2[j][1] = s->jy + rr * C12[j][1]; b2[j][2] = jzl;
                    t2[j][0] = s->kx + rr * C12[j][0]; t2[j][1] = s->ky + rr * C12[j][1]; t2[j][2] = tzl + 0.05;
                }
                bad = frustum(&b, s->kx, s->ky, tzl - 0.01, rs, zk + rr, rs) ||
                      prism(&b, (const double (*)[3])b2, (const double (*)[3])t2, 12) ||
                      (t2top[s->trunk2] == i && (frustum(&b, s->jx, s->jy, zb, rb, z1, jr) ||
                                                 frustum(&b, s->jx, s->jy, z1 - 0.01, jr, jzl + rr, jr)));
            } else if (!bad && column) {
                bad = frustum(&b, s->kx, s->ky, zb, rb, z1, rs) ||
                      frustum(&b, s->kx, s->ky, z1 - 0.01, rs, zk + rr, rs);
            }
        } else if (h < o->base_len_mm + o->tip_len_mm) {
            bad = frustum(&b, s->x, s->y, zb, rfoot, zt, rt);
        } else {
            double z1 = zb + o->base_len_mm, z2 = zt - o->tip_len_mm;
            bad = frustum(&b, s->x, s->y, zb, rfoot, z1, rs) ||
                  frustum(&b, s->x, s->y, z1 - 0.01, rs, z2 + 0.01, rs) ||
                  frustum(&b, s->x, s->y, z2, rs, zt, rt);
        }
        if (bad) { snprintf(err, SS_ERRLEN, "out of memory (support mesh)"); goto fail; }
    }
    info->raft_mm2 = 0;
    if (raft) {
        size_t nfoot = 0;
        for (size_t i = 0; i < n; i++) if (!pts[i].on_part) nfoot++;
        if (nfoot) {
            hp = malloc(nfoot * 12 * 4 * sizeof *hp); hull = malloc((nfoot * 12 + 2) * 4 * sizeof *hull);
            if (!hp || !hull) { snprintf(err, SS_ERRLEN, "out of memory (raft)"); goto fail; }
            int k = 0; double rr = rb + o->raft_margin_mm;
            /* chamfer: the top is the same hull at radius rr - ch around the same feet (a Minkowski sum keeps its
             * vertices when the radius changes, so top and bottom pair up one to one) */
            double ch = o->raft_chamfer_mm > 0 ? o->raft_chamfer_mm : 0;
            if (ch > o->raft_mm) ch = o->raft_mm;
            if (ch > o->raft_margin_mm) ch = o->raft_margin_mm;
            double sh = (rr - ch) / rr;
            for (size_t i = 0; i < n; i++) {
                if (pts[i].on_part) continue;
                double fx = pts[i].trunk2 > 0 ? pts[i].jx : pts[i].routed ? pts[i].kx : pts[i].x;
                double fy = pts[i].trunk2 > 0 ? pts[i].jy : pts[i].routed ? pts[i].ky : pts[i].y;
                for (int j = 0; j < 12; j++) {
                    hp[4 * k] = fx + rr * C12[j][0]; hp[4 * k + 1] = fy + rr * C12[j][1]; hp[4 * k + 2] = fx; hp[4 * k + 3] = fy; k++;
                }
            }
            int nh = hull2(hp, k, hull);
            double (*bot)[3] = malloc((size_t)nh * sizeof *bot), (*top)[3] = malloc((size_t)nh * sizeof *top);
            if (!bot || !top) { free(bot); free(top); snprintf(err, SS_ERRLEN, "out of memory (raft)"); goto fail; }
            for (int j = 0; j < nh; j++) {
                const double *h = hull + 4 * j, *hn = hull + 4 * ((j + 1) % nh);
                bot[j][0] = h[0]; bot[j][1] = h[1]; bot[j][2] = 0;
                top[j][0] = h[2] + (h[0] - h[2]) * sh; top[j][1] = h[3] + (h[1] - h[3]) * sh; top[j][2] = o->raft_mm;
                info->raft_mm2 += (h[0] * hn[1] - hn[0] * h[1]) / 2;
            }
            int bad = prism(&b, (const double (*)[3])bot, (const double (*)[3])top, nh);
            free(bot); free(top);
            if (bad) { snprintf(err, SS_ERRLEN, "out of memory (raft)"); goto fail; }
        }
    }
    {
        ss_mesh sup = {b.v, b.n, {0, 0, 0}, {0, 0, 0}};
        ss_mesh_bounds(&sup);
        if (ss_mesh_append(out, &part, err) || ss_mesh_append(out, &sup, err)) goto fail;
    }
    free(b.v); free(hp); free(hull); free(ttop); free(t2top); ss_mesh_free(&part);
    return 0;
fail:
    free(b.v); free(hp); free(hull); free(ttop); free(t2top); ss_mesh_free(&part);
    return -1;
}

/* check a supported part (from ss_support_build) on the grid its supports were planned on */
int ss_support_check(const ss_mesh *m, const ss_support_info *info, const ss_orient_opts *base,
                     ss_orient_metrics *out, char *err) {
    ss_orient_opts o = *base;
    double c = info->cell_mm;
    o.cell_mm = c; o.use_origin = 1;
    double kx = ceil((info->origin_x - (m->min[0] - c)) / c - 1e-9), ky = ceil((info->origin_y - (m->min[1] - c)) / c - 1e-9);
    if (kx < 0) kx = 0;
    if (ky < 0) ky = 0;
    o.origin_x = info->origin_x - kx * c; o.origin_y = info->origin_y - ky * c;
    return ss_orient_eval(m, NULL, &o, out, err);
}
