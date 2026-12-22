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

/* ---- orientation analysis (orient.c) ---- */
#define SS_ORIENT_MAX_ISLANDS 16
typedef struct {
    double cell_mm;         /* grid pitch; 0 = from the mesh diagonal and max_cells */
    double min_cell_mm;
    size_t max_cells;
    double overhang_deg;    /* down-facing faces within this angle of straight down are overhangs */
    double ceiling_deg;     /* ... and within this angle, near-flat ceilings */
    double cantilever_mm;   /* new solid further than this from solid below is unsupported */
    double base_zone_mm;    /* below this height, such solid is a pocket roof at the plate (reported apart) */
    double slope_deg;       /* overhangs shallower than this (from horizontal) ... */
    double slope_window_mm; /* ... over this height need supports */
} ss_orient_opts;
typedef struct { double z_mm, area_mm2, x_mm, y_mm; } ss_island;
typedef struct {
    double cell_mm, height_mm, size_x, size_y;
    double base_area_mm2, max_solid_mm2;
    double overhang_mm2, ceiling_mm2;       /* projected areas, faces on the plate excluded */
    int    islands; double island_mm2;      /* coarse: may miss features smaller than a cell */
    double unsupported_mm2;                 /* sum over layers: new solid beyond cantilever_mm (islands excluded) */
    double max_cantilever_mm;               /* above the base zone */
    double base_pocket_mm2;                 /* unsupported roof area within the base zone */
    double shallow_mm2;                     /* overhang shallower than slope_deg over the window */
    ss_island island[SS_ORIENT_MAX_ISLANDS];/* the first ones, lowest first */
    double max_cup_mm2, max_cup_z_mm, cup_z0_mm, cup_z1_mm, cup_mm3;
    double peak_load_mm2, peak_load_z_mm;   /* solid + cup */
    double trapped_mm3;                     /* resin with no way out: needs drain holes */
} ss_orient_metrics;
void   ss_orient_opts_default(ss_orient_opts *o);
double ss_orient_cell(const ss_mesh *m, const ss_orient_opts *o);
/* evaluate the mesh rotated by rot (row-major 3x3, NULL = as is), standing on z = 0 */
int    ss_orient_eval(const ss_mesh *m, const double rot[9], const ss_orient_opts *o,
                      ss_orient_metrics *out, char *err);
/* up to k directions of large flat faces lying on the mesh's hull plane (unit
 * vectors pointing out of the face, i.e. the direction to turn down), with
 * their contact areas, largest first */
int    ss_mesh_flat_faces(const ss_mesh *m, int k, double *dirs, double *contact, int *found, char *err);

#endif
