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

#define SS_MAX_COORD_MM 100000.0   /* a loaded corner beyond +-100 m (or not finite) is refused */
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
/* write a binary STL (float32, little-endian, zero normals) */
int  ss_mesh_save_stl(const ss_mesh *m, const char *path, char *err);
/* xy footprint on a cell_mm grid from m->min (bounds current): w*h bytes, 1 = covered; free() */
int  ss_mesh_footprint(const ss_mesh *m, double cell_mm, int *w, int *h, uint8_t **mask, char *err);
/* keep what is above z = z0 and close it with a flat cap facing down (a flat cut; z0 may move up by a few 1e-6 mm) */
int  ss_mesh_clip_below(ss_mesh *m, double z0, char *err);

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
    int    threads;                     /* rasterizer threads (1 = in the calling thread); the output does not depend on it */
    double bottom_xy_comp_mm;           /* elephant foot: the bottom layers' solid shrinks by this much in x and y (GOO output only) */
    double hole_comp_mm, hole_comp_max_d_mm;   /* every layer: enclosed holes up to max_d (as a circle of the same area) grow by this much in x and y (GOO output only) */
    /* cuts: cylinders removed from every layer after the mesh is rasterized
     * (drain and vent holes): 7 doubles each, axis start xyz, axis end xyz,
     * radius; plate coordinates. Not owned. */
    const double *cuts; size_t ncuts;
    /* dimmed areas (an exposure matrix): 5 doubles each, x0 y0 x1 y1 (plate mm) and a brightness 0..1 that scales
     * the pixel values inside, in layers above dim_from_mm (the base stays at full light). Not owned. */
    const double *dims; size_t ndims; double dim_from_mm;
    /* adaptive lift (normal layers): a layer's load is its cured area plus the extra loads over its z (suction cups
     * the plan found: 3 doubles each, z0 z1 mm2; not owned). At small_mm2 and below the first lift stage runs at
     * fast x its speed (at most the second stage's), at large_mm2 and above at slow x and extra_mm higher (the
     * retract follows), in between both blend linearly; a layer more than jump_mm2 larger than the one below counts
     * as large. Off unless on. */
    struct { int on; double small_mm2, large_mm2, fast, slow, extra_mm, jump_mm2; } adapt;
    const double *loads; size_t nloads;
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
    int    use_origin;      /* 1: grid cell (0,0) starts at origin_x/y (no rounding of the mesh's own bounds), */
    double origin_x, origin_y; /* so a supported part is checked on the grid its supports were planned on */
    const double *cuts; size_t ncuts;   /* holes (ss_params.cuts), in the mesh's frame */
} ss_orient_opts;
typedef struct { double z_mm, area_mm2, x_mm, y_mm; } ss_island;
typedef struct {
    double cell_mm, height_mm, size_x, size_y;
    double base_area_mm2, max_solid_mm2;
    double overhang_mm2, ceiling_mm2;       /* projected areas, faces on the plate excluded */
    double stair_mm2;                       /* faces neither flat nor vertical, projected on the plate: each layer
                                             * leaves a step there (the stair volume is stair_mm2 x layer / 2) */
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
/* n rotations (9 doubles each, or rots NULL: all as is) in up to `threads` threads; same results for any count */
int    ss_orient_eval_many(const ss_mesh *m, const double *rots, size_t n, const ss_orient_opts *o,
                           ss_orient_metrics *out, int threads, char *err);
/* up to k directions of large flat faces lying on the mesh's hull plane (unit
 * vectors pointing out of the face, i.e. the direction to turn down), with
 * their contact areas, largest first */
int    ss_mesh_flat_faces(const ss_mesh *m, int k, double *dirs, double *contact, int *found, char *err);

/* ---- supports (support.c, PLAN.md §5.5, M4) ----
 * Plan on a voxel grid of the part (in its print orientation, standing on z = 0
 * in its own frame): layer by layer, solid further than cantilever_mm from
 * what holds it (solid below, or a support tip) gets a tip; so does an
 * overhang shallower than slope_deg over slope_window_mm. Islands are the
 * case with nothing below. Then build the supports as closed meshes (base cone,
 * shaft, tip cone into the part) and, when the part is lifted, a raft: they
 * union with the part under the non-zero winding rule, so no CSG. */
enum { SS_SUP_ISLAND = 1, SS_SUP_CANTILEVER = 2, SS_SUP_SHALLOW = 3, SS_SUP_BASE = 4, SS_SUP_PEEL = 5 };
typedef struct {
    double cell_mm;         /* planning grid; 0 = max(0.5, the orientation cell) */
    size_t max_cells;
    double cantilever_mm, slope_deg, slope_window_mm, base_zone_mm;
    double lift_mm;         /* part bottom above the plate; 0 = on the plate (supports only where needed) */
    double raft_mm;         /* raft thickness when lifted (0 = none) */
    double raft_margin_mm;  /* raft past the base cones */
    double raft_chamfer_mm; /* the raft's edge slopes in at 45 deg by this much, so a scraper gets under it (clamped to raft_mm and raft_margin_mm) */
    double tip_d_mm, tip_len_mm, tip_depth_mm;  /* contact diameter, cone length, depth into the part */
    double shaft_d_mm;
    double base_d_mm, base_len_mm;
    double clear_mm;                            /* the gap a support keeps from the part away from its tip */
    double route_max_mm;    /* a support with no straight way down may go aside at 45 deg up to this far (0 = never) */
    double merge_mm;        /* tree: supports down to the raft or plate within this of each other share one trunk; each
                               goes in at 45 deg below its tip cone, up to 4 per trunk and no more tip area than one
                               shaft carries (0 = never) */
    int    merge_levels;    /* 2: trunks within merge2_mm (0: merge_mm) of each other join again in pairs (1 = one level) */
    double merge2_mm;
    int    max_points;
    int    min_tips;        /* lifted: at least this many tips standing on the raft (peel load); */
                            /* more are spread over the part's underside (farthest first) */
} ss_support_opts;
typedef struct {
    double x, y;            /* part frame, mm */
    double z_top;           /* contact (underside of the part), part frame (part bottom = 0) */
    double z_base;          /* foot: plate or raft top (negative when lifted), or the part's surface below */
    int    reason;          /* SS_SUP_* */
    int    on_part;         /* 1: the foot stands on the part (marks a surface) */
    int    internal;        /* 1: inside a closed cavity (holds an inner roof; no visible mark) */
    double n_top[3];        /* outward unit normal of the face the tip touches (part frame); 0 when it touches none */
    int    routed;          /* 1: from below its tip cone it goes down at 45 deg to (kx, ky, kz), then straight down */
    double kx, ky, kz;      /* the knee of a routed support (part frame) */
    int    trunk;           /* > 0: it goes into this shared trunk (its knee is on the trunk's axis); the trunk's column
                               is built once, from the highest knee */
    int    trunk2;          /* > 0: its trunk joins this second-level trunk: the trunk's column ends at tz, goes at
                               45 deg to (jx, jy, jz), and the joined column (radius jr) stands under (jx, jy) */
    double tz, jx, jy, jz, jr;
} ss_support_pt;
typedef struct {
    double cell_mm, origin_x, origin_y;   /* the planning grid (for a check on the same grid) */
    size_t npts;
    int    by_reason[6];
    int    on_part, internal;
    int    routed;          /* supports that go around the part instead of standing on it */
    int    trunks, merged;  /* tree: shared trunks, and the supports that go into one */
    int    trunks2;         /* tree: second-level trunks (each joins two trunks) */
    double raft_mm2;
    /* exact contacts (a vertical ray through each tip on the mesh, after the grid plan) */
    int    snapped;         /* tips and feet moved onto the mesh surface */
    double max_snap_mm;     /* the largest such move */
    int    no_contact;      /* tips with no underside within a cell: they would end in air */
    int    through_part;    /* supports whose shaft would pass through the part */
    int    touch_part;      /* supports whose base or shaft comes within clear_mm of the part away from the tip */
} ss_support_info;
void ss_support_opts_default(ss_support_opts *o);
/* plan for m (already rotated; any position: the frame is m's own, shifted so
 * its bottom is z = 0). *pts is malloc'd, free it. */
int  ss_support_plan(const ss_mesh *m, const ss_support_opts *o, ss_support_pt **pts,
                     ss_support_info *info, char *err);
/* append to out: the part (lifted by lift_mm, bottom at lift_mm), the
 * supports and the raft; z = 0 is the plate */
int  ss_support_build(const ss_mesh *m, const ss_support_pt *pts, size_t n,
                      const ss_support_opts *o, ss_mesh *out, ss_support_info *info, char *err);
/* the orientation measures of a supported part, on the grid its supports were planned on */
int  ss_support_check(const ss_mesh *m, const ss_support_info *info, const ss_orient_opts *base,
                      ss_orient_metrics *out, char *err);

/* ---- hollowing and drain holes (hollow.c, PLAN.md §5.4, M5) ---- */
typedef struct {
    double cell_mm;         /* 0 = from the diagonal, at least 0.25 */
    size_t max_cells;
    double wall_mm;
    double min_cavity_ml;   /* smaller cavity pieces stay solid */
    int    max_cavities;
    /* lattice (M5): struts along the four cube diagonals (+-1, +-1, 1), 54.7 deg from level so they hold
     * themselves, through every cavity, meeting on a cube grid of lattice_mm anchored at the mesh's minimum
     * corner; they hold the inner roof where they reach it (internal supports fill the rest). 0 = none */
    double lattice_mm, lattice_d_mm;
    /* > 0: the lattice follows the roof: a strut (one run of a line through the cavity, from the floor or a wall
     * up to where it meets solid) is kept only when no solid is within this reach of its top end in its last
     * layer, so it holds a roof that cannot hold itself; struts that end on a wall or under a steep roof go.
     * 0 = every strut */
    double lattice_roof_mm;
} ss_hollow_opts;
typedef struct { double cell_mm, cavity_mm3, lattice_mm3; int cavities; int lattice_runs, lattice_kept; } ss_hollow_info;
void ss_hollow_opts_default(ss_hollow_opts *o);
/* append to cavity the inward-facing shell of m's inside deeper than wall_mm */
/* the volume the printer cures: the mesh sliced into binary layers of cell mm (0 = about 20M cells, at least 0.1 mm),
 * so shells that overlap (supports into the part, trunks, the raft) count once, as on the plate */
int  ss_mesh_cured_mm3(const ss_mesh *m, double cell_mm, double *out, char *err);
int  ss_hollow(const ss_mesh *m, const ss_hollow_opts *o, ss_mesh *cavity, ss_hollow_info *info, char *err);

/* chamfers under flat overhangs (M11 proposal): 45 deg fills that hang off a wall, never bridging onto solid below
 * (slots, holes and cavities stay open) nor reaching the plate, deeper than min_depth_mm, at most max_depth_mm;
 * appended to added as a closed outward shell */
typedef struct { double cell_mm; size_t max_cells; double min_depth_mm, max_depth_mm; } ss_chamfer_opts;
typedef struct { double cell_mm, added_mm3, max_depth_mm; int pieces, kept, bridging, to_plate, floating, shallow, deep; } ss_chamfer_info;
void ss_chamfer_opts_default(ss_chamfer_opts *o);
int  ss_chamfer_fill(const ss_mesh *m, const ss_chamfer_opts *o, ss_mesh *added, ss_chamfer_info *info, char *err);

/* thin walls: solid thinner than min_mm across the layers (kind 1: a 2-D opening by a disc of min_mm/2, pieces with
 * air on both sides along x or y) or along z (kind 2: a run with air below and above); one spot per piece per layer
 * (cell_mm layers, 0 = min_mm/4; coarser so the grid stays within max_cells). *out: malloc'ed, free() */
typedef struct { int kind, layer; double x0, y0, x1, y1, z, t_mm; size_t cells; } ss_thin_spot;
typedef struct { double cell_mm, xy_mm3, z_mm2; size_t xy_spots, z_spots; } ss_thin_info;
int  ss_thin_walls(const ss_mesh *m, double min_mm, double cell_mm, size_t max_cells, ss_thin_spot **out, size_t *nout,
                   ss_thin_info *info, char *err);

typedef struct {
    double cell_mm;
    size_t max_cells;
    double hole_d_mm;
    double min_ml;          /* enclosed air smaller than this needs no hole */
    int    max_holes;
    /* directions (plate frame, unit vectors) a hole should not leave through: cosmetic sides. A hole whose
     * direction is within 60 deg of one is used only when the piece has no other way out */
    const double *avoid;    /* navoid x 3 */
    size_t navoid;
    /* cups mode (a design proposal, M11): besides closed air, open suction cups: air that, at the layer
     * being printed, reaches the outside only through the vat side (higher z). Each cup whose largest layer
     * is at least min_cup_mm2 gets one hole at its lowest layer, into air that is open at the side or below */
    int    cups;
    double min_cup_mm2;
} ss_drain_opts;
typedef struct { double cell_mm, enclosed_mm3; int enclosed, holes, down, cups; uint32_t cup_mask; /* bit i: cut i vents a cup */
                 int pockets;        /* holes added for pockets that keep resin while the part hangs from the plate */
                 double hang_mm3;    /* resin still kept in pockets while it hangs (no hole found or the hole limit) */
} ss_drain_info;
void ss_drain_opts_default(ss_drain_opts *o);
/* holes for every piece of enclosed air of m (plate frame, standing on z = 0):
 * up to max_cuts cylinders (7 doubles each, see ss_params.cuts) */
int  ss_drain_plan(const ss_mesh *m, const ss_drain_opts *o, double *cuts, size_t max_cuts, size_t *ncuts,
                   ss_drain_info *info, char *err);

/* small openings (holes through the part along x, y, z): one entry per section plane */
typedef struct { int axis; double x, y, z, d_mm; } ss_opening;   /* axis 0/1/2 = along x/y/z */
int ss_small_openings(const ss_mesh *m, double step_mm, double max_d_mm, int max_found,
                      ss_opening **found, size_t *nfound, char *err);


/* ---- mesh check and repair (check.c, PLAN.md §5.1) ---- */
typedef struct {
    double scale;           /* unit fix: every coordinate times this (1 = as given) */
    double weld_mm;         /* corners closer than this (on a grid of it) are one vertex */
    double close_mm;        /* open loops up to this perimeter ... */
    int    close_max_edges; /* ... and this many edges are closed with a fan; longer ones are reported */
} ss_check_opts;
typedef struct {
    size_t tris_in, tris_out, vertices, welded;
    int    degenerate;          /* two corners the same vertex: dropped */
    int    duplicate;           /* the same triangle again, same facing: dropped */
    int    inner_pairs;         /* the same triangle facing both ways (zero-thickness): both dropped */
    size_t open_edges;          /* used by one triangle (before closing) */
    size_t nonmanifold_edges;   /* used by more than two */
    int    shells, faces_flipped, nonorientable_edges, shells_flipped;
    int    cavities, nested;      /* shells inside another facing the other way (a cavity), or the same way */
    int    loops, loops_closed, tiny_closed;   /* tiny: closed loops within 10 weld steps (near-misses of the weld) */
    int    pairs_kept;          /* face pairs that cancelled on a surface: one copy kept (a hole otherwise) */
    int    nesting_skipped;     /* more than SS_CHECK_MAX_NEST shells: their facing is left as given */
    double closed_mm, open_mm, largest_open_mm;  /* perimeters: closed, left open, the longest left open */
    double volume_mm3;          /* of the result */
    int    changed;             /* the result prints differently from the input (scale, flips or fans; drops alone do not) */
} ss_check_info;
#define SS_CHECK_MAX_TRIS 3000000   /* the check's memory (about 450 B a triangle) stays near 1.4 GB */
#define SS_CHECK_MAX_NEST 2000      /* shells compared pairwise for nesting at most */
void ss_check_opts_default(ss_check_opts *o);
/* out: a new mesh (free it) */
int  ss_mesh_check(const ss_mesh *in, const ss_check_opts *o, ss_mesh *out, ss_check_info *info, char *err);

#endif
