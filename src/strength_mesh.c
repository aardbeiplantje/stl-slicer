/* stl-strength, the mesh side (PLAN M12). See strength.h.
 *
 * Voxels: one raster sample at each cell centre (ss_voxelize, shared with hollow.c). The grid is
 * padded by one cell and then cropped, so a mesh edge that lies a fraction of a cell past the grid
 * is still inside the raster window. Each axis takes n = round(extent / h) cells, centred on the
 * mesh's bounding box, so a size that is not a multiple of h is split evenly on both sides.
 *
 * Pieces: face-connected components of the solid cells (6 neighbours, explicit queue). A piece is
 * held when the fixed nodes that touch it (boxes with dofs == 7) include three that are not on one
 * line. Node indices are at most 2^30 per axis (the solver's 2^32 node limit with at least two
 * nodes on each of the other axes), so the 64-bit cross products cannot overflow.
 *
 * Deterministic: fixed scan orders, integer tests, no floating point in the piece logic. */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "stlslice.h"
#include "internal.h"
#include "strength.h"

#define NO_COMP UINT32_MAX

/* the solver's grid limit: ss_strength_bytes is SIZE_MAX when the nodes or cells do not fit */
static int grid_fits(int nx, int ny, int nz, double h)
{
    ss_vox t = { nx, ny, nz, h, NULL };
    return ss_strength_bytes(&t) != SIZE_MAX;
}

int ss_strength_voxels(const ss_mesh *m, double h, ss_vox *out, double origin[3], double *mesh_mm3,
                       double *vox_mm3, char *err)
{
    if (!out || !origin || !mesh_mm3 || !vox_mm3 || !err) return -1;
    out->solid = NULL;
    out->nx = out->ny = out->nz = 0;
    out->h = h;
    if (!m || m->ntri == 0 || !m->v) {
        snprintf(err, SS_ERRLEN, "voxels: the mesh is empty");
        return -1;
    }
    if (!(h > 0.0) || !isfinite(h)) {
        snprintf(err, SS_ERRLEN, "voxels: cell size %g must be above 0", h);
        return -1;
    }
    double lo[3] = { 1e300, 1e300, 1e300 }, hi[3] = { -1e300, -1e300, -1e300 };
    for (size_t i = 0; i < m->ntri * 3; i++)
        for (int k = 0; k < 3; k++) {
            double c = m->v[3 * i + k];
            if (!isfinite(c)) {
                snprintf(err, SS_ERRLEN, "voxels: the mesh has a coordinate that is not finite");
                return -1;
            }
            if (c < lo[k]) lo[k] = c;
            if (c > hi[k]) hi[k] = c;
        }
    int n[3];
    const char axn[3] = { 'x', 'y', 'z' };
    for (int k = 0; k < 3; k++) {
        double q = (hi[k] - lo[k]) / h;
        if (!(q < 1e6)) {
            snprintf(err, SS_ERRLEN, "voxels: axis %c needs %g cells of %g mm, over the solver's node limit",
                     axn[k], q, h);
            return -1;
        }
        double r = floor(q + 0.5);
        n[k] = r < 1.0 ? 1 : (int)r;
    }
    if (!grid_fits(n[0], n[1], n[2], h)) {
        snprintf(err, SS_ERRLEN, "voxels: grid %d x %d x %d cells is over the solver's node limit (2^32 nodes)",
                 n[0], n[1], n[2]);
        return -1;
    }
    double mid[3];
    for (int k = 0; k < 3; k++) {
        mid[k] = 0.5 * (lo[k] + hi[k]);
        origin[k] = mid[k] - n[k] * h / 2.0;
    }
    /* the padded raster: one extra cell on every side; cell p of the pad is at origin + (p-1) h */
    int gw = n[0] + 2, gh = n[1] + 2, gd = n[2] + 2;
    size_t plane = (size_t)gw * (size_t)gh, np = plane * (size_t)gd;
    uint8_t *g = calloc(np, 1);
    uint8_t *solid = calloc((size_t)n[0] * (size_t)n[1] * (size_t)n[2], 1);
    if (!g || !solid) {
        free(g);
        free(solid);
        snprintf(err, SS_ERRLEN, "voxels: out of memory for %d x %d x %d cells", n[0], n[1], n[2]);
        return -1;
    }
    if (ss_voxelize(m, h, origin[0] - h, origin[1] - h, origin[2] - h, gw, gh, gd, g, err) != 0) {
        free(g);
        free(solid);
        return -1;
    }
    size_t count = 0;
    for (int z = 0; z < n[2]; z++)
    for (int y = 0; y < n[1]; y++)
    for (int x = 0; x < n[0]; x++) {
        uint8_t s = g[(size_t)(x + 1) + (size_t)gw * ((size_t)(y + 1) + (size_t)gh * (size_t)(z + 1))];
        solid[(size_t)x + (size_t)n[0] * ((size_t)y + (size_t)n[1] * (size_t)z)] = s ? 1 : 0;
        count += s ? 1 : 0;
    }
    free(g);
    if (count == 0) {
        free(solid);
        snprintf(err, SS_ERRLEN, "voxels: no solid cell at cell size %g mm (the walls are thinner than a cell)", h);
        return -1;
    }
    out->nx = n[0];
    out->ny = n[1];
    out->nz = n[2];
    out->h = h;
    out->solid = solid;
    *mesh_mm3 = fabs(ss_mesh_volume(m));
    *vox_mm3 = (double)count * h * h * h;
    return 0;
}

double ss_strength_auto_cell(const ss_mesh *m, size_t max_cells)
{
    if (!m || m->ntri == 0 || !m->v) return 0.1;
    double lo[3] = { 1e300, 1e300, 1e300 }, hi[3] = { -1e300, -1e300, -1e300 };
    for (size_t i = 0; i < m->ntri * 3; i++)
        for (int k = 0; k < 3; k++) {
            double c = m->v[3 * i + k];
            if (!isfinite(c)) return 0.1;
            if (c < lo[k]) lo[k] = c;
            if (c > hi[k]) hi[k] = c;
        }
    double V = (hi[0] - lo[0]) * (hi[1] - lo[1]) * (hi[2] - lo[2]);
    double cells = max_cells < 1 ? 1.0 : (double)max_cells;
    double c = cbrt(V / cells);
    if (!(c > 0.0) || !isfinite(c)) return 0.1;
    /* up to 0.01 mm: the 1e-9 keeps an exact multiple (0.30 * 100 = 30.000000000000004) from rounding up */
    c = ceil(c * 100.0 - 1e-9) / 100.0;
    return c < 0.1 ? 0.1 : c;
}

int ss_strength_box_mm(const ss_vox *v, const double origin[3], const double lo[3], const double hi[3],
                       ss_box *b, char *err)
{
    if (!v || !origin || !lo || !hi || !b || !err) return -1;
    const char axn[3] = { 'x', 'y', 'z' };
    int n[3] = { v->nx, v->ny, v->nz };
    for (int k = 0; k < 3; k++) {
        if (!isfinite(lo[k]) || !isfinite(hi[k])) {
            snprintf(err, SS_ERRLEN, "box: axis %c has a value that is not finite", axn[k]);
            return -1;
        }
        if (lo[k] > hi[k]) {
            snprintf(err, SS_ERRLEN, "box: axis %c runs from %g to %g (lo above hi)", axn[k], lo[k], hi[k]);
            return -1;
        }
    }
    memset(b, 0, sizeof *b);
    for (int k = 0; k < 3; k++) {
        double h = v->h, o = origin[k];
        double gl = o, gh = o + n[k] * h;
        int outside = 0;
        if (lo[k] == hi[k]) {
            /* a plane: the nearest node plane */
            double r = floor((lo[k] - o) / h + 0.5);
            outside = !(r >= 0.0 && r <= n[k]);
            if (!outside) b->lo[k] = b->hi[k] = (int)r;
        } else {
            /* nodes within [lo - h/2, hi + h/2], clamped to the grid */
            double a = ceil((lo[k] - o) / h - 0.5), c = floor((hi[k] - o) / h + 0.5);
            if (a < 0.0) a = 0.0;
            if (c > n[k]) c = n[k];
            outside = !(a <= c);
            if (!outside) { b->lo[k] = (int)a; b->hi[k] = (int)c; }
        }
        if (outside) {
            snprintf(err, SS_ERRLEN, "box is outside the grid on axis %c: it runs from %g to %g mm, the grid from %g to %g mm",
                     axn[k], lo[k], hi[k], gl, gh);
            return -1;
        }
    }
    return 0;
}

/* does layer L (cells with coordinate L on axis) hold any solid? */
static int layer_solid(const ss_vox *v, int axis, int L)
{
    int n[3] = { v->nx, v->ny, v->nz };
    int a1 = (axis + 1) % 3, a2 = (axis + 2) % 3;
    for (int j = 0; j < n[a2]; j++)
        for (int i = 0; i < n[a1]; i++) {
            int c3[3];
            c3[axis] = L;
            c3[a1] = i;
            c3[a2] = j;
            if (v->solid[(size_t)c3[0] + (size_t)n[0] * ((size_t)c3[1] + (size_t)n[1] * (size_t)c3[2])]) return 1;
        }
    return 0;
}

int ss_strength_side(const ss_vox *v, int axis, int positive, ss_box *b)
{
    if (!v || !b || axis < 0 || axis > 2) return -1;
    int n[3] = { v->nx, v->ny, v->nz };
    int layer = -1;
    for (int t = 0; t < n[axis] && layer < 0; t++) {
        int L = positive ? n[axis] - 1 - t : t;
        if (layer_solid(v, axis, L)) layer = L;
    }
    if (layer < 0) return -1;
    memset(b, 0, sizeof *b);
    for (int k = 0; k < 3; k++) { b->lo[k] = 0; b->hi[k] = n[k]; }
    int plane = positive ? layer + 1 : layer;
    b->lo[axis] = b->hi[axis] = plane;
    return 0;
}

/* the cells that touch node (i, j, k): up to eight, clipped to the grid. returns the count */
static int node_cells(const ss_vox *v, int i, int j, int k, size_t out[8])
{
    int cnt = 0;
    for (int c = 0; c < 2; c++)
    for (int b = 0; b < 2; b++)
    for (int a = 0; a < 2; a++) {
        int x = i - 1 + a, y = j - 1 + b, z = k - 1 + c;
        if (x < 0 || y < 0 || z < 0 || x >= v->nx || y >= v->ny || z >= v->nz) continue;
        out[cnt++] = (size_t)x + (size_t)v->nx * ((size_t)y + (size_t)v->ny * (size_t)z);
    }
    return cnt;
}

/* node index of (i, j, k) */
static size_t node_id(const ss_vox *v, int i, int j, int k)
{
    return (size_t)i + (size_t)(v->nx + 1) * ((size_t)j + (size_t)(v->ny + 1) * (size_t)k);
}

/* box in range (inclusive node indices) */
static int box_in(const ss_vox *v, const ss_box *b, const char *what, size_t idx, char *err)
{
    int n[3] = { v->nx, v->ny, v->nz };
    for (int k = 0; k < 3; k++)
        if (b->lo[k] < 0 || b->hi[k] > n[k] || b->lo[k] > b->hi[k]) {
            snprintf(err, SS_ERRLEN, "%s box %zu: node range %d..%d on axis %d is outside 0..%d",
                     what, idx, b->lo[k], b->hi[k], k, n[k]);
            return -1;
        }
    return 0;
}

/* a piece's fixed nodes, streamed: three nodes that are not on one line hold it */
typedef struct {
    int32_t p0[3], p1[3];
    uint8_t stage;      /* 0 none, 1 p0 set, 2 p0 and p1 set */
    uint8_t held;       /* a node off the line p0 p1 was seen */
    uint8_t loaded;     /* a load box touches the piece */
} piece_t;

/* an unheld piece that a load touches is a crumb (dropped) when it holds less than this share of the
 * solid cells; a bigger one is refused */
#define CRUMB_SHARE 0.005

static void piece_add(piece_t *s, const int32_t p[3])
{
    if (s->stage == 0) {
        memcpy(s->p0, p, sizeof s->p0);
        s->stage = 1;
        return;
    }
    if (s->stage == 1) {
        if (memcmp(p, s->p0, sizeof s->p0) == 0) return;
        memcpy(s->p1, p, sizeof s->p1);
        s->stage = 2;
        return;
    }
    if (s->held) return;
    int64_t d[3], e[3];
    for (int k = 0; k < 3; k++) {
        d[k] = (int64_t)s->p1[k] - s->p0[k];
        e[k] = (int64_t)p[k] - s->p0[k];
    }
    int64_t c0 = d[1] * e[2] - d[2] * e[1], c1 = d[2] * e[0] - d[0] * e[2], c2 = d[0] * e[1] - d[1] * e[0];
    if (c0 != 0 || c1 != 0 || c2 != 0) s->held = 1;
}

int ss_strength_prepare(ss_vox *v, const ss_box *fix, size_t nfix, const ss_box *load, size_t nload,
                        ss_strength_setup *info, char *err)
{
    if (!v || !info || !err || (nfix && !fix) || (nload && !load)) return -1;
    memset(info, 0, sizeof *info);
    if (v->nx < 1 || v->ny < 1 || v->nz < 1 || !(v->h > 0.0) || !isfinite(v->h) || !v->solid) {
        snprintf(err, SS_ERRLEN, "grid: sizes must be at least 1 and the cell size above 0");
        return -1;
    }
    if (!grid_fits(v->nx, v->ny, v->nz, v->h)) {
        snprintf(err, SS_ERRLEN, "grid: too large (nodes must stay below 2^32)");
        return -1;
    }
    for (size_t i = 0; i < nfix; i++) {
        if (box_in(v, &fix[i], "fix", i, err)) return -1;
        if (fix[i].dofs < 1 || fix[i].dofs > 7) {
            snprintf(err, SS_ERRLEN, "fix box %zu: dofs must be 1..7 (bit 0 x, bit 1 y, bit 2 z)", i);
            return -1;
        }
    }
    for (size_t i = 0; i < nload; i++)
        if (box_in(v, &load[i], "load", i, err)) return -1;

    size_t nc = (size_t)v->nx * (size_t)v->ny * (size_t)v->nz;
    size_t nn = (size_t)(v->nx + 1) * (size_t)(v->ny + 1) * (size_t)(v->nz + 1);
    int nx = v->nx, ny = v->ny;

    /* 1. face-connected pieces, labelled in index order */
    uint32_t *comp = malloc(nc * sizeof *comp);
    uint32_t *queue = malloc(nc * sizeof *queue);
    uint8_t *thin = calloc(nc, 1);
    if (!comp || !queue || !thin) {
        free(comp); free(queue); free(thin);
        snprintf(err, SS_ERRLEN, "out of memory for %zu cells", nc);
        return -1;
    }
    uint32_t ncomp = 0;
    size_t nsolid = 0;
    for (size_t c = 0; c < nc; c++) {
        comp[c] = NO_COMP;
        if (v->solid[c]) nsolid++;
    }
    if (!nsolid) {
        free(comp); free(queue); free(thin);
        snprintf(err, SS_ERRLEN, "no solid cell in the grid");
        return -1;
    }
    for (size_t s = 0; s < nc; s++) {
        if (!v->solid[s] || comp[s] != NO_COMP) continue;
        size_t head = 0, tail = 0;
        comp[s] = ncomp;
        queue[tail++] = (uint32_t)s;
        while (head < tail) {
            size_t c = queue[head++];
            int x = (int)(c % (size_t)nx), y = (int)((c / (size_t)nx) % (size_t)ny), z = (int)(c / ((size_t)nx * (size_t)ny));
            size_t nb[6];
            int cnt = 0;
            if (x > 0) nb[cnt++] = c - 1;
            if (x + 1 < nx) nb[cnt++] = c + 1;
            if (y > 0) nb[cnt++] = c - (size_t)nx;
            if (y + 1 < ny) nb[cnt++] = c + (size_t)nx;
            if (z > 0) nb[cnt++] = c - (size_t)nx * (size_t)ny;
            if (z + 1 < v->nz) nb[cnt++] = c + (size_t)nx * (size_t)ny;
            for (int q = 0; q < cnt; q++) {
                size_t d = nb[q];
                if (!v->solid[d] || comp[d] != NO_COMP) continue;
                comp[d] = ncomp;
                queue[tail++] = (uint32_t)d;
            }
        }
        ncomp++;
    }
    free(queue);

    size_t *csize = calloc(ncomp, sizeof *csize);
    piece_t *ps = calloc(ncomp, sizeof *ps);
    if (!csize || !ps) {
        free(comp); free(thin); free(csize); free(ps);
        snprintf(err, SS_ERRLEN, "out of memory for %u pieces", (unsigned)ncomp);
        return -1;
    }
    for (size_t c = 0; c < nc; c++) if (comp[c] != NO_COMP) csize[comp[c]]++;

    /* 2. fixed nodes (boxes with all three dofs) and loaded nodes, per piece */
    for (size_t i = 0; i < nfix; i++) {
        if (fix[i].dofs != 7) continue;
        for (int z = fix[i].lo[2]; z <= fix[i].hi[2]; z++)
        for (int y = fix[i].lo[1]; y <= fix[i].hi[1]; y++)
        for (int x = fix[i].lo[0]; x <= fix[i].hi[0]; x++) {
            size_t cells[8];
            int cnt = node_cells(v, x, y, z, cells);
            int32_t p[3] = { x, y, z };
            for (int q = 0; q < cnt; q++)
                if (comp[cells[q]] != NO_COMP) piece_add(&ps[comp[cells[q]]], p);
        }
    }
    for (size_t i = 0; i < nload; i++)
        for (int z = load[i].lo[2]; z <= load[i].hi[2]; z++)
        for (int y = load[i].lo[1]; y <= load[i].hi[1]; y++)
        for (int x = load[i].lo[0]; x <= load[i].hi[0]; x++) {
            size_t cells[8];
            int cnt = node_cells(v, x, y, z, cells);
            for (int q = 0; q < cnt; q++)
                if (comp[cells[q]] != NO_COMP) ps[comp[cells[q]]].loaded = 1;
        }

    /* 3. decide: a loaded piece that is not held is an error, unless it is a crumb (under CRUMB_SHARE
     * of the solid cells, dropped below). Nothing held at all is an error. Every load box must still
     * touch a held piece; a box that touches only pieces that are not held is an error. */
    size_t held = 0, crumbs = 0;
    for (uint32_t k = 0; k < ncomp; k++) {
        if (ps[k].held) { held++; continue; }
        if (ps[k].loaded) {
            if ((double)csize[k] < CRUMB_SHARE * (double)nsolid) { crumbs++; continue; }
            snprintf(err, SS_ERRLEN, "a loaded piece is not held by any fixed face (a piece of %zu cells, %u pieces in all)",
                     csize[k], (unsigned)ncomp);
            free(comp); free(thin); free(csize); free(ps);
            return -1;
        }
    }
    if (!held) {
        snprintf(err, SS_ERRLEN, "nothing is fixed firmly: no piece has three fixed nodes that are not on one line");
        free(comp); free(thin); free(csize); free(ps);
        return -1;
    }
    for (size_t i = 0; i < nload; i++) {
        int any_solid = 0, any_held = 0;
        for (int z = load[i].lo[2]; z <= load[i].hi[2]; z++)
        for (int y = load[i].lo[1]; y <= load[i].hi[1]; y++)
        for (int x = load[i].lo[0]; x <= load[i].hi[0]; x++) {
            size_t cells[8];
            int cnt = node_cells(v, x, y, z, cells);
            for (int q = 0; q < cnt; q++) {
                size_t c = cells[q];
                if (!v->solid[c] || comp[c] == NO_COMP) continue;
                any_solid = 1;
                if (ps[comp[c]].held) any_held = 1;
            }
        }
        if (any_solid && !any_held) {
            snprintf(err, SS_ERRLEN, "a loaded piece is not held by any fixed face (load box %zu touches only pieces that are not held, %u pieces in all)",
                     i, (unsigned)ncomp);
            free(comp); free(thin); free(csize); free(ps);
            return -1;
        }
    }

    /* 4. drop the unheld pieces (void) */
    size_t dropped = 0;
    double dropped_mm3 = 0.0;
    for (size_t c = 0; c < nc; c++) {
        if (comp[c] == NO_COMP || ps[comp[c]].held) continue;
        v->solid[c] = 0;
    }
    for (uint32_t k = 0; k < ncomp; k++)
        if (!ps[k].held) {
            dropped++;
            dropped_mm3 += (double)csize[k] * v->h * v->h * v->h;
        }

    /* 5. info: remaining cells, thin share, fixed and loaded nodes that touch what is left */
    size_t cells = 0;
    for (size_t c = 0; c < nc; c++) if (v->solid[c]) cells++;
    for (int axis = 0; axis < 3; axis++) {
        int n[3] = { v->nx, v->ny, v->nz };
        int a1 = (axis + 1) % 3, a2 = (axis + 2) % 3;
        for (int j = 0; j < n[a2]; j++)
            for (int i = 0; i < n[a1]; i++) {
                int run = 0, start = 0;
                for (int t = 0; t <= n[axis]; t++) {
                    int solid = 0;
                    size_t c = 0;
                    if (t < n[axis]) {
                        int c3[3];
                        c3[axis] = t; c3[a1] = i; c3[a2] = j;
                        c = (size_t)c3[0] + (size_t)n[0] * ((size_t)c3[1] + (size_t)n[1] * (size_t)c3[2]);
                        solid = v->solid[c] != 0;
                    }
                    if (solid) { if (!run) start = t; run++; continue; }
                    if (run && run < 3) {
                        for (int u = start; u < start + run; u++) {
                            int c3[3];
                            c3[axis] = u; c3[a1] = i; c3[a2] = j;
                            thin[(size_t)c3[0] + (size_t)n[0] * ((size_t)c3[1] + (size_t)n[1] * (size_t)c3[2])] = 1;
                        }
                    }
                    run = 0;
                }
            }
    }
    size_t thin_cells = 0;
    for (size_t c = 0; c < nc; c++) if (v->solid[c] && thin[c]) thin_cells++;

    uint8_t *seen = calloc(nn, 1);
    if (!seen) {
        free(comp); free(thin); free(csize); free(ps);
        snprintf(err, SS_ERRLEN, "out of memory for %zu nodes", nn);
        return -1;
    }
    size_t fixed_nodes = 0, load_nodes = 0;
    for (int pass = 0; pass < 2; pass++) {
        const ss_box *bx = pass == 0 ? fix : load;
        size_t nb = pass == 0 ? nfix : nload;
        for (size_t i = 0; i < nb; i++)
            for (int z = bx[i].lo[2]; z <= bx[i].hi[2]; z++)
            for (int y = bx[i].lo[1]; y <= bx[i].hi[1]; y++)
            for (int x = bx[i].lo[0]; x <= bx[i].hi[0]; x++) {
                size_t id = node_id(v, x, y, z);
                if (seen[id] & (1 << pass)) continue;
                size_t cells2[8];
                int cnt = node_cells(v, x, y, z, cells2);
                int touch = 0;
                for (int q = 0; q < cnt && !touch; q++) touch = v->solid[cells2[q]] != 0;
                if (!touch) continue;
                seen[id] |= (uint8_t)(1 << pass);
                if (pass == 0) fixed_nodes++; else load_nodes++;
            }
    }
    free(seen);

    info->pieces = ncomp;
    info->dropped = dropped;
    info->crumbs_loaded = crumbs;
    info->dropped_mm3 = dropped_mm3;
    info->fixed_nodes = fixed_nodes;
    info->load_nodes = load_nodes;
    info->cells = cells;
    info->thin_share = cells ? (double)thin_cells / (double)cells : 0.0;
    free(comp); free(thin); free(csize); free(ps);
    return 0;
}

int ss_strength_marks(const ss_vox *v, const ss_box *fix, size_t nfix, const ss_box *load, size_t nload,
                      uint8_t *mark)
{
    if (!v || !mark || (nfix && !fix) || (nload && !load) || !v->solid) return -1;
    char err[SS_ERRLEN];
    for (size_t i = 0; i < nfix; i++) if (box_in(v, &fix[i], "fix", i, err)) return -1;
    for (size_t i = 0; i < nload; i++) if (box_in(v, &load[i], "load", i, err)) return -1;
    size_t nc = (size_t)v->nx * (size_t)v->ny * (size_t)v->nz;
    memset(mark, 0, nc);
    for (int pass = 0; pass < 2; pass++) {
        const ss_box *bx = pass == 0 ? fix : load;
        size_t nb = pass == 0 ? nfix : nload;
        for (size_t i = 0; i < nb; i++)
            for (int z = bx[i].lo[2]; z <= bx[i].hi[2]; z++)
            for (int y = bx[i].lo[1]; y <= bx[i].hi[1]; y++)
            for (int x = bx[i].lo[0]; x <= bx[i].hi[0]; x++) {
                size_t cells[8];
                int cnt = node_cells(v, x, y, z, cells);
                for (int q = 0; q < cnt; q++)
                    if (v->solid[cells[q]]) mark[cells[q]] |= (uint8_t)(1 << pass);
            }
    }
    return 0;
}

int ss_strength_render_view(const ss_vox *v, const double *val, const uint8_t *mark, int axis, int positive,
                            double smax, uint8_t *rgb, size_t w, size_t h, char *err)
{
    if (!v || !rgb || !err || axis < 0 || axis > 2 || !v->solid) {
        if (err) snprintf(err, SS_ERRLEN, "render: bad arguments");
        return -1;
    }
    int n[3] = { v->nx, v->ny, v->nz };
    int a1 = (axis + 1) % 3, a2 = (axis + 2) % 3;  /* image x = a1, image y = a2, as render_plane */
    if (w != (size_t)n[a1] || h != (size_t)n[a2]) {
        snprintf(err, SS_ERRLEN, "render: image is %zux%zu, the view is %dx%d", w, h, n[a1], n[a2]);
        return -1;
    }
    size_t nc = (size_t)n[0] * (size_t)n[1] * (size_t)n[2];
    if (val && !(smax > 0.0)) {
        smax = 0.0;
        for (size_t c = 0; c < nc; c++) if (v->solid[c] && val[c] > smax) smax = val[c];
    }
    for (size_t py = 0; py < h; py++)
        for (size_t px = 0; px < w; px++) {
            uint8_t *o = rgb + 3 * (py * w + px);
            o[0] = o[1] = o[2] = 255;
            /* seen from +axis the first solid is the highest layer; mirrored image x from the other side */
            for (int t = 0; t < n[axis]; t++) {
                int L = positive ? n[axis] - 1 - t : t;
                int c3[3];
                c3[axis] = L;
                c3[a1] = positive ? (int)px : n[a1] - 1 - (int)px;
                c3[a2] = (int)(h - 1 - py);   /* up is +a2 */
                size_t c = (size_t)c3[0] + (size_t)n[0] * ((size_t)c3[1] + (size_t)n[1] * (size_t)c3[2]);
                if (!v->solid[c]) continue;
                if (val) {
                    ss_strength_colour_of(val[c] / smax, o);
                } else {
                    double f = n[axis] > 1 ? (double)t / (double)(n[axis] - 1) : 0.0;
                    uint8_t g = (uint8_t)(220.0 - 130.0 * f + 0.5);
                    o[0] = o[1] = o[2] = g;
                }
                if (mark) {
                    uint8_t m = mark[c];
                    if (m == 1) { o[0] = 230; o[1] = 120; o[2] = 0; }
                    else if (m == 2) { o[0] = 150; o[1] = 0; o[2] = 200; }
                    else if (m == 3) { o[0] = o[1] = o[2] = 0; }
                }
                break;
            }
        }
    return 0;
}
