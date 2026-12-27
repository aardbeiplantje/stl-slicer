/* Shared voxelizer (internal, see internal.h): the engine's own rasterizer with one sample per
 * cell, used by hollow.c and strength_mesh.c. Moved unchanged from hollow.c. */
#include "stlslice.h"
#include "internal.h"
#include <stdio.h>
#include <string.h>

/* voxelize: cell (0,0,0) starts at (ox, oy, oz); gw x gh x nz cells */
int ss_voxelize(const ss_mesh *m0, double c, double ox, double oy, double oz, int gw, int gh, int nz,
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
