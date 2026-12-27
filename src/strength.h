/* stl-strength core (PLAN M12): linear static stress of a voxel solid.
 * 8-node hexahedra on a grid of equal cubes, full 2x2x2 Gauss integration,
 * matrix-free preconditioned conjugate gradients (Jacobi). The element product
 * is done in Hadamard form (see strength.c). Threads split the work by z planes
 * but every sum runs in a fixed order, so the bits do not depend on the thread
 * count. Units: mm, N, MPa. No global state. The caller owns every buffer.
 *
 * The mesh side (strength_mesh.c): voxelising an ss_mesh, boxes in model mm, the
 * floating-piece check, marks and a render of the solid seen from one side. */
#ifndef SS_STRENGTH_H
#define SS_STRENGTH_H

#include <stddef.h>
#include <stdint.h>
#include "stlslice.h"

#ifndef SS_ERRLEN
#define SS_ERRLEN 256
#endif

typedef struct {
    int nx, ny, nz;     /* cells along x, y, z (all >= 1) */
    double h;           /* cell edge, mm (> 0) */
    uint8_t *solid;     /* nx*ny*nz, cell c = x + nx*(y + ny*z); 1 = material */
} ss_vox;

typedef struct {
    double E;           /* Young's modulus, MPa (> 0) */
    double nu;          /* Poisson's ratio, 0 <= nu < 0.5 */
} ss_material;

/* a box of nodes (inclusive indices, 0..nx, 0..ny, 0..nz) */
typedef struct {
    int lo[3], hi[3];
    int dofs;           /* fix: bit 0 x, bit 1 y, bit 2 z; load: unused */
    double f[3];        /* load: total force, N, spread over the box's solid nodes */
} ss_box;

/* solver options. threads 1..SS_MAX_THREADS (internal.h), tol in (0, 1e-2] (relative residual),
 * max_iter >= 1, mem_max bytes (0 = no cap). layer_dir: the direction whose normal stress is
 * reported as sn (finite, not zero; normalised inside the solver). progress != 0: thread 0 writes
 * "progress: ..." lines to stderr every 200 iterations. */
typedef struct {
    int threads;
    double tol;
    int max_iter;
    size_t mem_max;
    double layer_dir[3];
    int progress;
} ss_strength_opts;

/* threads 4, tol 1e-8, max_iter 20000, mem_max 0, layer_dir (0, 0, 1), progress 0 */
void ss_strength_opts_default(ss_strength_opts *o);

typedef struct {
    double *u;          /* 3 per node: displacement, mm (node = x + (nx+1)*(y + (ny+1)*z)) */
    double *vm;         /* per cell: von Mises stress, MPa (0 for void) */
    double *s1;         /* per cell: largest principal stress, MPa (0 for void) */
    double *sn;         /* per cell: normal stress along layer_dir, MPa, + tension (0 for void) */
    double umax;        /* largest displacement magnitude, mm */
    double vmmax;       /* largest von Mises, MPa */
    double s1max;       /* largest principal stress over the solid cells (signed), MPa */
    double snmax;       /* largest sn over the solid cells (signed; + is tension), MPa */
    size_t peak_vm_cell, peak_s1_cell, peak_sn_cell;   /* cell index of each maximum; lowest index on ties */
    int iters;          /* CG iterations */
    double rel_res;     /* final relative residual */
} ss_strength_result;

/* upper bound, in bytes, of what ss_strength_solve allocates for this grid (every heap array it
 * holds at once, result arrays included; the caller's solid array is not counted). SIZE_MAX when
 * the grid is too large to represent. */
size_t ss_strength_bytes(const ss_vox *v);

/* solve: fixes and loads are boxes of nodes. opts NULL means the defaults. Returns 0, or -1 with
 * err set (a bad option, no solid cell, nothing fixed, a bad box, the memory cap, no convergence,
 * a thread failure). */
int ss_strength_solve(const ss_vox *v, const ss_material *m,
                      const ss_box *fix, size_t nfix,
                      const ss_box *load, size_t nload,
                      const ss_strength_opts *opts, ss_strength_result *out, char *err);

void ss_strength_result_free(ss_strength_result *r);

/* test only: the fast element product (Hadamard form) and the dense 24x24 product K*u of the unit
 * cube (E = 1, h = 1) for one nu. u and the outputs hold 24 values in local order (corner a,
 * component k) at index 3a+k. Returns 0, or -1 with err set. */
int ss_strength_test_elem(double nu, const double u[24], double y_fast[24], double y_dense[24], char *err);

/* colour render of one cutting plane: the plane perpendicular to axis (0 x, 1 y, 2 z) at cell index.
 * Image x runs along the first remaining axis (x, y or z order), image y runs up from the second.
 * field 0: von Mises, 1: largest principal stress. Colour is blue at 0 to green at half of smax to
 * red at smax (a negative value is blue); smax <= 0 means the largest value in the result.
 * Void cells are white. rgb holds w*h*3 bytes, row by row from the top. */
#define SS_RENDER_VM 0
#define SS_RENDER_S1 1
int ss_strength_render_plane(const ss_vox *v, const ss_strength_result *r, int axis, int index,
                             int field, double smax, uint8_t *rgb, size_t w, size_t h, char *err);

/* ---- mesh side (strength_mesh.c) ---- */

/* voxelise a mesh: cells of h mm, n = max(1, round(extent/h)) per axis, the grid centred on the
 * mesh's bounding box (origin = centre - n*h/2 on each axis, written to origin[3]). The raster
 * uses one sample at each cell centre, inside a one-cell pad that is then cropped. mesh_mm3 =
 * |mesh volume|, vox_mm3 = solid cells * h^3. Refuses an empty mesh, h <= 0 or not finite, a grid
 * over the solver's node limit, and a grid with no solid cell. The caller frees out->solid.
 * Returns 0, or -1 with err set (out->solid is NULL then). */
int ss_strength_voxels(const ss_mesh *m, double h, ss_vox *out, double origin[3], double *mesh_mm3,
                       double *vox_mm3, char *err);

/* cell size so that the bounding box holds about max_cells cells: the cube root of volume /
 * max_cells, rounded up to 0.01 mm and never below 0.1 mm. */
double ss_strength_auto_cell(const ss_mesh *m, size_t max_cells);

/* node box from a box in model mm (lo, hi per axis): the nodes within [lo - h/2, hi + h/2] per
 * axis, clamped to the grid. lo == hi on an axis takes the nearest node plane. Writes lo/hi of b
 * and clears dofs and f. Refuses lo > hi, non-finite values, and a box wholly outside the grid. */
int ss_strength_box_mm(const ss_vox *v, const double origin[3], const double lo[3], const double hi[3],
                       ss_box *b, char *err);

/* the extreme node plane of the solid on one side along axis (0, 1, 2): positive side = the
 * outermost layer that has solid, its high face; negative = the lowest layer's low face. The whole
 * plane (all nodes of the other two axes). dofs and f are cleared. Returns 0, or -1 (no solid). */
int ss_strength_side(const ss_vox *v, int axis, int positive, ss_box *b);

/* what prepare found; counts per solve */
typedef struct {
    size_t pieces;          /* face-connected pieces of solid cells, before any is dropped */
    size_t dropped;         /* pieces not held by a fixed face, now void */
    size_t crumbs_loaded;   /* of the dropped, the loaded crumbs (under 0.5 % of the solid cells) */
    double dropped_mm3;     /* their volume */
    size_t fixed_nodes;     /* nodes of the fix boxes that touch remaining solid */
    size_t load_nodes;      /* nodes of the load boxes that touch remaining solid */
    double thin_share;      /* share of remaining solid cells whose solid run is under 3 cells along an axis */
    size_t cells;           /* remaining solid cells */
} ss_strength_setup;

/* setup check: finds the face-connected pieces of the solid. A piece is held when its cells touch
 * at least three fixed nodes (boxes with dofs == 7) that are not collinear. A piece that is not
 * held is set to void and counted. A load that touches an unheld piece is an error ("a loaded
 * piece is not held by any fixed face"), unless the piece is a crumb: under 0.5 % of the solid
 * cells, then it is dropped like the others and counted in crumbs_loaded. Every load box must
 * still touch a held piece, or it is the same error. Nothing held at all is an error ("nothing is
 * fixed firmly"). Modifies v->solid. Returns 0, or -1 with err set. */
int ss_strength_prepare(ss_vox *v, const ss_box *fix, size_t nfix, const ss_box *load, size_t nload,
                        ss_strength_setup *info, char *err);

/* per cell: 1 = touches a fixed node, 2 = touches a loaded node, 3 = both, else 0 (solid cells
 * only). mark holds nx*ny*nz bytes. */
int ss_strength_marks(const ss_vox *v, const ss_box *fix, size_t nfix, const ss_box *load, size_t nload,
                      uint8_t *mark);

/* the solid seen from one side: from +axis when positive, else from -axis. Per pixel the first solid
 * cell along the view line; white where there is none. val != NULL colours by val (as
 * ss_strength_render_plane, smax <= 0 means the largest value); val == NULL is grey by depth
 * (near 220, far 90). mark (may be NULL) overrides: fixed 230,120,0 (orange), loaded 150,0,200
 * (purple), both 0,0,0. Image axes as ss_strength_render_plane for that axis; seen from the negative
 * side the image x is mirrored, so the view is not a mirror image. w, h must be the two other
 * axes' cell counts (x order, then y, then z). rgb holds w*h*3 bytes, row by row from the top. */
int ss_strength_render_view(const ss_vox *v, const double *val, const uint8_t *mark, int axis, int positive,
                            double smax, uint8_t *rgb, size_t w, size_t h, char *err);

#endif
