/* libstlslice: STL -> GOO slicing engine. C99 + POSIX, no global state.
 * Units: mm, seconds, mm/min for speeds. See PLAN.md and docs/goo-format.md. */
#ifndef STLSLICE_H
#define STLSLICE_H

#include <stddef.h>
#include <stdint.h>

#define SS_VERSION "0.1.0"
#define SS_ERRLEN 256

/* ---- mesh ---- */
typedef struct {
    double *v;          /* 9 doubles per triangle: v0 v1 v2, xyz each */
    size_t ntri;
    double min[3], max[3];
} ss_mesh;

int  ss_mesh_load(ss_mesh *m, const char *path, char *err);
void ss_mesh_free(ss_mesh *m);
void ss_mesh_bounds(ss_mesh *m);
void ss_mesh_translate(ss_mesh *m, double dx, double dy, double dz);
/* rotate about the origin by a row-major 3x3 matrix */
void ss_mesh_rotate(ss_mesh *m, const double r[9]);
/* append src's triangles to dst (dst may be zeroed/empty); bounds updated */
int  ss_mesh_append(ss_mesh *dst, const ss_mesh *src, char *err);
/* signed volume (mm^3) */
double ss_mesh_volume(const ss_mesh *m);

/* ---- print parameters ---- */
typedef struct {
    double before_lift_s, after_lift_s, after_retract_s;
    double lift_mm, lift_speed, lift2_mm, lift2_speed;
    double retract_mm, retract_speed, retract2_mm, retract2_speed;
} ss_motion;

typedef struct {
    /* printer */
    int    res_x, res_y;
    double size_x, size_y, size_z;      /* platform mm */
    int    mirror_x, mirror_y;          /* header flags */
    int    flip_rows, flip_cols;        /* how plate mm map to image rows/columns */
    char   printer_name[33], printer_type[33];
    /* resin / job */
    char   profile_name[33];
    char   created[25];                 /* ISO-8601 UTC; empty = now (set it for reproducible output) */
    double layer_mm;
    double exposure_s, bottom_exposure_s;
    int    bottom_layers, transition_layers;
    int    aa_level, grey_level, blur_level;
    int    exposure_delay_mode;
    double light_off_s;
    ss_motion bottom, normal;
    int    pwm, bottom_pwm;
    double density_g_ml, price_per_l;
    char   currency[9];
    int    volume_in_mm3;               /* write the volume field in mm^3 (as Lychee does) */
    int    progress;                    /* print "progress: layer i/n" lines on stderr */
} ss_params;

void ss_params_default_saturn4(ss_params *p);

typedef struct {
    uint32_t layers;
    double   volume_mm3;                /* coverage weighted */
    double   max_area_mm2;
    uint32_t max_area_layer;
    double   base_area_mm2;             /* layer 0 */
    double   print_time_s;
    uint64_t file_bytes;
    double   seconds;                   /* wall time */
} ss_stats;

/* Slice a mesh (already placed in plate coordinates: x 0..size_x, y 0..size_y,
 * z from 0) and write a GOO file. Returns 0, or -1 with err set. */
int ss_slice_goo(const ss_mesh *m, const ss_params *p, const char *path,
                 ss_stats *st, char *err);

/* ---- raster (one layer -> RLE), exposed for tests and tools ---- */
typedef struct ss_raster ss_raster;
ss_raster *ss_raster_new(const ss_mesh *m, const ss_params *p, char *err);
void ss_raster_free(ss_raster *r);
/* rasterize the layer whose top is at z_top (sampled at its middle). On return
 * rle and len point to an internal buffer (valid until the next call). */
int ss_raster_layer(ss_raster *r, double z_top, const uint8_t **rle, size_t *len,
                    double *area_mm2, char *err);

/* ---- GOO reading (validation tools) ---- */
typedef struct {
    uint8_t *data; size_t size;
    uint32_t layers; int res_x, res_y;
    size_t layer_off;
} ss_goo;
int  ss_goo_open(ss_goo *g, const char *path, char *err);
void ss_goo_close(ss_goo *g);
/* decode layer i into a res_x*res_y buffer; returns 0 or -1 */
int  ss_goo_layer(const ss_goo *g, uint32_t i, uint8_t *img, float *z, char *err);

/* ---- preview ---- */
/* render a shaded view of the mesh into w*h RGB565 (host order) */
void ss_preview(const ss_mesh *m, int w, int h, uint16_t *out);

#endif
