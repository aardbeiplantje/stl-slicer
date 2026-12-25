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
#define SS_MAX_THREADS 64   /* worker threads at most (slicing, orientation) */

/* qsort with an empty (maybe NULL) array is undefined: sort only two or more */
#define SS_QSORT(b, n, sz, cmp) do { if ((n) > 1) qsort((b), (n), (sz), (cmp)); } while (0)

#endif
