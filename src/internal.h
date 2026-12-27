/* helpers shared between the engine's source files (not part of the API) */
#ifndef SS_INTERNAL_H
#define SS_INTERNAL_H
#include <stddef.h>
#include <stdint.h>
/* decode a GOO RLE layer into g (1 = pixel >= 128); 0 or -1 */
int ss_decode_binary(const uint8_t *rle, size_t len, uint8_t *g, size_t npx);
/* 3-4 chamfer distance from every cell to the nearest 0 cell (others start large); 0 if no seed */
int ss_chamfer(int32_t *dist, int gw, int gh);
/* raster: the bottom layers' solid shrinks by mm in x and y (set by the GOO writer) */
#include "stlslice.h"
void ss_raster_bottom_comp(ss_raster *r, double mm);
void ss_raster_hole_comp(ss_raster *r, double mm, double max_d_mm);
/* shared voxelizer (voxel.c): the raster of m0 on cells of c mm, cell (0,0,0) at (ox, oy, oz), gw x gh x nz
 * cells, one sample at each cell centre. g holds gw*gh*nz bytes, index x + gw*(y + gh*z), 1 = solid.
 * 0, or -1 with err set. */
int ss_voxelize(const ss_mesh *m0, double c, double ox, double oy, double oz, int gw, int gh, int nz,
                uint8_t *g, char *err);
/* blue-green-red colour of t (clamped to 0..1) into rgb (strength.c, shared with strength_mesh.c) */
void ss_strength_colour_of(double t, uint8_t *c);
#define SS_MAX_THREADS 64   /* worker threads at most (slicing, orientation) */

/* qsort with an empty (maybe NULL) array is undefined: sort only two or more */
#define SS_QSORT(b, n, sz, cmp) do { if ((n) > 1) qsort((b), (n), (sz), (cmp)); } while (0)

#endif
