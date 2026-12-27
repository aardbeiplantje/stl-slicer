/* stl-strength core (PLAN M12): linear static stress of a voxel solid.
 * 8-node hexahedra on a grid of equal cubes, full 2x2x2 Gauss integration,
 * matrix-free preconditioned conjugate gradients (Jacobi). The element product
 * is done in Hadamard form (see strength.c). Threads split the work by z planes
 * but every sum runs in a fixed order, so the bits do not depend on the thread
 * count. Units: mm, N, MPa. No global state. The caller owns every buffer. */
#ifndef SS_STRENGTH_H
#define SS_STRENGTH_H

#include <stddef.h>
#include <stdint.h>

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
 * max_iter >= 1, mem_max bytes (0 = no cap). */
typedef struct {
    int threads;
    double tol;
    int max_iter;
    size_t mem_max;
} ss_strength_opts;

/* threads 4, tol 1e-8, max_iter 20000, mem_max 0 */
void ss_strength_opts_default(ss_strength_opts *o);

typedef struct {
    double *u;          /* 3 per node: displacement, mm (node = x + (nx+1)*(y + (ny+1)*z)) */
    double *vm;         /* per cell: von Mises stress, MPa (0 for void) */
    double *s1;         /* per cell: largest principal stress, MPa (0 for void) */
    double umax;        /* largest displacement magnitude, mm */
    double vmmax;       /* largest von Mises, MPa */
    double s1max;       /* largest principal stress, MPa */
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

#endif
