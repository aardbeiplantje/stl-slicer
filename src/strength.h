/* stl-strength core (PLAN M12): linear static stress of a voxel solid.
 * 8-node hexahedra on a grid of equal cubes, full 2x2x2 Gauss integration,
 * matrix-free preconditioned conjugate gradients (Jacobi), fixed order so the
 * numbers do not depend on anything but the input. Units: mm, N, MPa.
 * No global state. The caller owns every buffer. */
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

#define SS_STRENGTH_MAX_ITER 200000
#define SS_STRENGTH_TOL 1e-10

/* bytes the solve needs for this grid (nodes, cells, vectors); for --mem-max */
size_t ss_strength_bytes(const ss_vox *v);

/* solve: fixes and loads are boxes of nodes. Returns 0, or -1 with err set
 * (no solid cell, nothing fixed, a bad box, the memory cap, no convergence). */
int ss_strength_solve(const ss_vox *v, const ss_material *m,
                      const ss_box *fix, size_t nfix,
                      const ss_box *load, size_t nload,
                      size_t mem_max, ss_strength_result *out, char *err);

void ss_strength_result_free(ss_strength_result *r);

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
