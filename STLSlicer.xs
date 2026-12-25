/* XS binding for libstlslice: a thin layer that turns Perl hashes into
 * ss_params and calls the engine. All policy (profiles, placement choices,
 * JSON output) lives in Perl. */
#define PERL_NO_GET_CONTEXT
#include "EXTERN.h"
#include "perl.h"
#include "XSUB.h"
#include "src/stlslice.h"

static SV **fetch(pTHX_ HV *h, const char *k) {
    SV **sv = hv_fetch(h, k, (I32)strlen(k), 0);
    return (sv && SvOK(*sv)) ? sv : NULL;
}
static double h_num(pTHX_ HV *h, const char *k, double def) { SV **sv = fetch(aTHX_ h, k); return sv ? SvNV(*sv) : def; }
static int h_int(pTHX_ HV *h, const char *k, int def) { SV **sv = fetch(aTHX_ h, k); return sv ? (int)SvIV(*sv) : def; }
static void h_str(pTHX_ HV *h, const char *k, char *dst, size_t n) {
    SV **sv = fetch(aTHX_ h, k);
    if (!sv) return;
    STRLEN len; const char *s = SvPV(*sv, len);
    if (len >= n) len = n - 1;
    memcpy(dst, s, len); dst[len] = 0;
}
static HV *h_hash(pTHX_ HV *h, const char *k) {
    SV **sv = fetch(aTHX_ h, k);
    return (sv && SvROK(*sv) && SvTYPE(SvRV(*sv)) == SVt_PVHV) ? (HV *)SvRV(*sv) : NULL;
}
static void h_motion(pTHX_ HV *h, const char *k, ss_motion *m) {
    HV *x = h_hash(aTHX_ h, k);
    if (!x) return;
    m->before_lift_s = h_num(aTHX_ x, "before_lift_s", m->before_lift_s);
    m->after_lift_s = h_num(aTHX_ x, "after_lift_s", m->after_lift_s);
    m->after_retract_s = h_num(aTHX_ x, "after_retract_s", m->after_retract_s);
    m->lift_mm = h_num(aTHX_ x, "lift_mm", m->lift_mm);
    m->lift_speed = h_num(aTHX_ x, "lift_speed", m->lift_speed);
    m->lift2_mm = h_num(aTHX_ x, "lift2_mm", m->lift2_mm);
    m->lift2_speed = h_num(aTHX_ x, "lift2_speed", m->lift2_speed);
    m->retract_mm = h_num(aTHX_ x, "retract_mm", m->retract_mm);
    m->retract_speed = h_num(aTHX_ x, "retract_speed", m->retract_speed);
    m->retract2_mm = h_num(aTHX_ x, "retract2_mm", m->retract2_mm);
    m->retract2_speed = h_num(aTHX_ x, "retract2_speed", m->retract2_speed);
}

static void to_params(pTHX_ HV *h, ss_params *p) {
    ss_params_default_saturn4(p);
    p->res_x = h_int(aTHX_ h, "res_x", p->res_x);
    p->res_y = h_int(aTHX_ h, "res_y", p->res_y);
    p->size_x = h_num(aTHX_ h, "size_x", p->size_x);
    p->size_y = h_num(aTHX_ h, "size_y", p->size_y);
    p->size_z = h_num(aTHX_ h, "size_z", p->size_z);
    p->mirror_x = h_int(aTHX_ h, "mirror_x", p->mirror_x);
    p->mirror_y = h_int(aTHX_ h, "mirror_y", p->mirror_y);
    p->flip_rows = h_int(aTHX_ h, "flip_rows", p->flip_rows);
    p->flip_cols = h_int(aTHX_ h, "flip_cols", p->flip_cols);
    h_str(aTHX_ h, "printer_name", p->printer_name, sizeof p->printer_name);
    h_str(aTHX_ h, "printer_type", p->printer_type, sizeof p->printer_type);
    h_str(aTHX_ h, "profile_name", p->profile_name, sizeof p->profile_name);
    h_str(aTHX_ h, "created", p->created, sizeof p->created);
    p->layer_mm = h_num(aTHX_ h, "layer_mm", p->layer_mm);
    p->exposure_s = h_num(aTHX_ h, "exposure_s", p->exposure_s);
    p->bottom_exposure_s = h_num(aTHX_ h, "bottom_exposure_s", p->bottom_exposure_s);
    p->bottom_layers = h_int(aTHX_ h, "bottom_layers", p->bottom_layers);
    p->transition_layers = h_int(aTHX_ h, "transition_layers", p->transition_layers);
    p->aa_level = h_int(aTHX_ h, "aa_level", p->aa_level);
    p->grey_level = h_int(aTHX_ h, "grey_level", p->grey_level);
    p->blur_level = h_int(aTHX_ h, "blur_level", p->blur_level);
    p->exposure_delay_mode = h_int(aTHX_ h, "exposure_delay_mode", p->exposure_delay_mode);
    p->light_off_s = h_num(aTHX_ h, "light_off_s", p->light_off_s);
    h_motion(aTHX_ h, "bottom", &p->bottom);
    h_motion(aTHX_ h, "normal", &p->normal);
    p->pwm = h_int(aTHX_ h, "pwm", p->pwm);
    p->bottom_pwm = h_int(aTHX_ h, "bottom_pwm", p->bottom_pwm);
    p->bottom_xy_comp_mm = h_num(aTHX_ h, "bottom_xy_comp_mm", p->bottom_xy_comp_mm);
    p->hole_comp_mm = h_num(aTHX_ h, "hole_comp_mm", p->hole_comp_mm);
    p->hole_comp_max_d_mm = h_num(aTHX_ h, "hole_comp_max_d_mm", p->hole_comp_max_d_mm);
    p->density_g_ml = h_num(aTHX_ h, "density_g_ml", p->density_g_ml);
    p->price_per_l = h_num(aTHX_ h, "price_per_l", p->price_per_l);
    h_str(aTHX_ h, "currency", p->currency, sizeof p->currency);
    p->volume_in_mm3 = h_int(aTHX_ h, "volume_in_mm3", p->volume_in_mm3);
    p->progress = h_int(aTHX_ h, "progress", p->progress);
    p->threads = h_int(aTHX_ h, "threads", p->threads);
    HV *ad = h_hash(aTHX_ h, "adaptive_lift");
    if (ad) {
        p->adapt.on = 1;
        p->adapt.small_mm2 = h_num(aTHX_ ad, "small_mm2", 0); p->adapt.large_mm2 = h_num(aTHX_ ad, "large_mm2", 0);
        p->adapt.fast = h_num(aTHX_ ad, "fast", 1); p->adapt.slow = h_num(aTHX_ ad, "slow", 1);
        p->adapt.extra_mm = h_num(aTHX_ ad, "extra_mm", 0); p->adapt.jump_mm2 = h_num(aTHX_ ad, "jump_mm2", 0);
    }
}

static SV *vec3(pTHX_ const double *v) {
    AV *a = newAV();
    for (int k = 0; k < 3; k++) av_push(a, newSVnv(v[k]));
    return newRV_noinc((SV *)a);
}

/* read an optional row-major 3x3 rotation; returns 1 if present, -1 if malformed */
static int get_rot(pTHX_ SV *sv, double r[9]) {
    if (!sv || !SvOK(sv)) return 0;
    if (!SvROK(sv) || SvTYPE(SvRV(sv)) != SVt_PVAV) return -1;
    AV *a = (AV *)SvRV(sv);
    if (av_len(a) != 8) return -1;
    for (int k = 0; k < 9; k++) { SV **e = av_fetch(a, k, 0); r[k] = e ? SvNV(*e) : 0; }
    return 1;
}

/* load an STL and place it: rotation (about the origin), then the bbox centre at
 * (at_x, at_y) (default plate centre) and z min at z_mm (default 0). */
static int load_placed(pTHX_ const char *stl, HV *place, const ss_params *p, ss_mesh *m, double *moved, char *err) {
    if (ss_mesh_load(m, stl, err)) return -1;
    double r[9];
    SV **rs = place ? hv_fetchs(place, "rotation", 0) : NULL;
    int rc = get_rot(aTHX_ rs ? *rs : NULL, r);
    if (rc < 0) { ss_mesh_free(m); snprintf(err, SS_ERRLEN, "rotation must have 9 numbers"); return -1; }
    if (rc > 0) ss_mesh_rotate(m, r);
    double at_x = place ? h_num(aTHX_ place, "at_x", p->size_x / 2) : p->size_x / 2;
    double at_y = place ? h_num(aTHX_ place, "at_y", p->size_y / 2) : p->size_y / 2;
    double lift = place ? h_num(aTHX_ place, "z_mm", 0) : 0;
    double t[3] = {at_x - (m->min[0] + m->max[0]) / 2, at_y - (m->min[1] + m->max[1]) / 2, lift - m->min[2]};
    ss_mesh_translate(m, t[0], t[1], t[2]);
    if (moved) memcpy(moved, t, sizeof t);
    return 0;
}

/* a list of cuts ([7 numbers] each) moved by t, appended to *buf */
static int get_cuts(pTHX_ SV *sv, const double *t, double **buf, size_t *n, char *err) {
    if (!sv || !SvOK(sv)) return 0;
    if (!SvROK(sv) || SvTYPE(SvRV(sv)) != SVt_PVAV) { snprintf(err, SS_ERRLEN, "cuts must be a list"); return -1; }
    AV *a = (AV *)SvRV(sv);
    SSize_t k = av_len(a) + 1;
    if (k <= 0) return 0;
    double *nb = realloc(*buf, (*n + (size_t)k) * 7 * sizeof *nb);
    if (!nb) { snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
    *buf = nb;
    for (SSize_t i = 0; i < k; i++) {
        SV **e = av_fetch(a, i, 0);
        if (!e || !SvROK(*e) || SvTYPE(SvRV(*e)) != SVt_PVAV || av_len((AV *)SvRV(*e)) != 6) { snprintf(err, SS_ERRLEN, "a cut must have 7 numbers"); return -1; }
        AV *c = (AV *)SvRV(*e);
        double *d = nb + (*n + (size_t)i) * 7;
        for (int j = 0; j < 7; j++) { SV **x = av_fetch(c, j, 0); d[j] = x ? SvNV(*x) : 0; }
        if (t) for (int j = 0; j < 3; j++) { d[j] += t[j]; d[3 + j] += t[j]; }
    }
    *n += (size_t)k;
    return 0;
}

/* a list of dimmed areas ([x0, y0, x1, y1, brightness] each) moved by t in x and y, appended to *buf */
static int get_dims(pTHX_ SV *sv, const double *t, double **buf, size_t *n, char *err) {
    if (!sv || !SvOK(sv)) return 0;
    if (!SvROK(sv) || SvTYPE(SvRV(sv)) != SVt_PVAV) { snprintf(err, SS_ERRLEN, "dims must be a list"); return -1; }
    AV *a = (AV *)SvRV(sv);
    SSize_t k = av_len(a) + 1;
    if (k <= 0) return 0;
    double *nb = realloc(*buf, (*n + (size_t)k) * 5 * sizeof *nb);
    if (!nb) { snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
    *buf = nb;
    for (SSize_t i = 0; i < k; i++) {
        SV **e = av_fetch(a, i, 0);
        if (!e || !SvROK(*e) || SvTYPE(SvRV(*e)) != SVt_PVAV || av_len((AV *)SvRV(*e)) != 4) { snprintf(err, SS_ERRLEN, "a dimmed area must have 5 numbers"); return -1; }
        AV *c = (AV *)SvRV(*e);
        double *d = nb + (*n + (size_t)i) * 5;
        for (int j = 0; j < 5; j++) { SV **x = av_fetch(c, j, 0); d[j] = x ? SvNV(*x) : 0; }
        if (d[4] < 0 || d[4] > 1) { snprintf(err, SS_ERRLEN, "a dimmed area's brightness must be 0..1"); return -1; }
        if (t) { d[0] += t[0]; d[2] += t[0]; d[1] += t[1]; d[3] += t[1]; }
    }
    *n += (size_t)k;
    return 0;
}

/* extra peel loads ([z0, z1, mm2] each, plate z) moved by t in z (if given), appended to *buf */
static int get_loads(pTHX_ SV *sv, const double *t, double **buf, size_t *n, char *err) {
    if (!sv || !SvOK(sv)) return 0;
    if (!SvROK(sv) || SvTYPE(SvRV(sv)) != SVt_PVAV) { snprintf(err, SS_ERRLEN, "loads must be a list"); return -1; }
    AV *a = (AV *)SvRV(sv);
    SSize_t k = av_len(a) + 1;
    if (k <= 0) return 0;
    double *nb = realloc(*buf, (*n + (size_t)k) * 3 * sizeof *nb);
    if (!nb) { snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
    *buf = nb;
    for (SSize_t i = 0; i < k; i++) {
        SV **e = av_fetch(a, i, 0);
        if (!e || !SvROK(*e) || SvTYPE(SvRV(*e)) != SVt_PVAV || av_len((AV *)SvRV(*e)) != 2) { snprintf(err, SS_ERRLEN, "a load must have 3 numbers"); return -1; }
        AV *c = (AV *)SvRV(*e);
        double *d = nb + (*n + (size_t)i) * 3;
        for (int j = 0; j < 3; j++) { SV **x = av_fetch(c, j, 0); d[j] = x ? SvNV(*x) : 0; }
        if (t) { d[0] += t[2]; d[1] += t[2]; }
    }
    *n += (size_t)k;
    return 0;
}

static HV *stats_hv(pTHX_ const ss_stats *st, const ss_mesh *m) {
    HV *r = newHV();
    hv_stores(r, "layers", newSVuv(st->layers));
    hv_stores(r, "volume_mm3", newSVnv(st->volume_mm3));
    hv_stores(r, "base_area_mm2", newSVnv(st->base_area_mm2));
    hv_stores(r, "max_area_mm2", newSVnv(st->max_area_mm2));
    hv_stores(r, "max_area_layer", newSVuv(st->max_area_layer));
    hv_stores(r, "print_time_s", newSVnv(st->print_time_s));
    hv_stores(r, "file_bytes", newSVnv((NV)st->file_bytes));
    hv_stores(r, "seconds", newSVnv(st->seconds));
    hv_stores(r, "min", vec3(aTHX_ m->min));
    hv_stores(r, "max", vec3(aTHX_ m->max));
    return r;
}

static HV *metrics_hv(pTHX_ const ss_orient_metrics *xp) {
    const ss_orient_metrics x = *xp;
    HV *h = newHV();
#define PUTN(k) hv_stores(h, #k, newSVnv(x.k))
    PUTN(cell_mm); PUTN(height_mm); PUTN(size_x); PUTN(size_y);
    PUTN(base_area_mm2); PUTN(max_solid_mm2); PUTN(overhang_mm2); PUTN(ceiling_mm2); PUTN(stair_mm2);
    PUTN(island_mm2); PUTN(max_cup_mm2); PUTN(max_cup_z_mm); PUTN(cup_z0_mm); PUTN(cup_z1_mm);
    PUTN(cup_mm3); PUTN(peak_load_mm2); PUTN(peak_load_z_mm); PUTN(trapped_mm3);
    PUTN(unsupported_mm2); PUTN(max_cantilever_mm); PUTN(base_pocket_mm2); PUTN(shallow_mm2);
#undef PUTN
    hv_stores(h, "islands", newSViv(x.islands));
    AV *il = newAV();
    for (int k = 0; k < x.islands && k < SS_ORIENT_MAX_ISLANDS; k++) {
        HV *ih = newHV();
        hv_stores(ih, "z_mm", newSVnv(x.island[k].z_mm));
        hv_stores(ih, "area_mm2", newSVnv(x.island[k].area_mm2));
        hv_stores(ih, "x_mm", newSVnv(x.island[k].x_mm));
        hv_stores(ih, "y_mm", newSVnv(x.island[k].y_mm));
        av_push(il, newRV_noinc((SV *)ih));
    }
    hv_stores(h, "island_list", newRV_noinc((SV *)il));
    return h;
}

static void orient_opts_hv(pTHX_ HV *opts, ss_orient_opts *o) {
    o->cell_mm = h_num(aTHX_ opts, "cell_mm", o->cell_mm);
    o->max_cells = (size_t)h_num(aTHX_ opts, "max_cells", (double)o->max_cells);
    o->overhang_deg = h_num(aTHX_ opts, "overhang_deg", o->overhang_deg);
    o->ceiling_deg = h_num(aTHX_ opts, "ceiling_deg", o->ceiling_deg);
    o->cantilever_mm = h_num(aTHX_ opts, "cantilever_mm", o->cantilever_mm);
    o->base_zone_mm = h_num(aTHX_ opts, "base_zone_mm", o->base_zone_mm);
    o->slope_deg = h_num(aTHX_ opts, "slope_deg", o->slope_deg);
    o->slope_window_mm = h_num(aTHX_ opts, "slope_window_mm", o->slope_window_mm);
}

MODULE = STLSlicer    PACKAGE = STLSlicer

PROTOTYPES: DISABLE

SV *
mesh_info(path, rotation = NULL)
    const char *path
    SV *rotation
  CODE:
    char err[SS_ERRLEN]; ss_mesh m; double r[9];
    int rc = get_rot(aTHX_ rotation, r);
    if (rc < 0) croak("rotation must have 9 numbers\n");
    if (ss_mesh_load(&m, path, err)) croak("%s\n", err);
    double vol = ss_mesh_volume(&m);
    if (rc > 0) ss_mesh_rotate(&m, r);
    HV *h = newHV();
    hv_stores(h, "triangles", newSVuv(m.ntri));
    hv_stores(h, "min", vec3(aTHX_ m.min));
    hv_stores(h, "max", vec3(aTHX_ m.max));
    hv_stores(h, "volume_mm3", newSVnv(vol));
    ss_mesh_free(&m);
    RETVAL = newRV_noinc((SV *)h);
  OUTPUT:
    RETVAL

SV *
mesh_footprint(path, rotation, cell_mm)
    const char *path
    SV *rotation
    double cell_mm
  CODE:
    /* { w, h, cell_mm, min => [x, y], mask => bytes (w*h, row-major by y, "\1" = covered) } */
    char err[SS_ERRLEN]; ss_mesh m; double r[9]; int w, h; uint8_t *g;
    int rc = get_rot(aTHX_ rotation, r);
    if (rc < 0) croak("rotation must have 9 numbers\n");
    if (ss_mesh_load(&m, path, err)) croak("%s\n", err);
    if (rc > 0) ss_mesh_rotate(&m, r);
    if (ss_mesh_footprint(&m, cell_mm, &w, &h, &g, err)) { ss_mesh_free(&m); croak("%s\n", err); }
    HV *hv = newHV();
    hv_stores(hv, "w", newSViv(w));
    hv_stores(hv, "h", newSViv(h));
    hv_stores(hv, "cell_mm", newSVnv(cell_mm));
    AV *mn = newAV(); av_push(mn, newSVnv(m.min[0])); av_push(mn, newSVnv(m.min[1]));
    hv_stores(hv, "min", newRV_noinc((SV *)mn));
    hv_stores(hv, "mask", newSVpvn((const char *)g, (STRLEN)w * (STRLEN)h));
    free(g); ss_mesh_free(&m);
    RETVAL = newRV_noinc((SV *)hv);
  OUTPUT:
    RETVAL

SV *
_slice_goo(stl, out, params, place)
    const char *stl
    const char *out
    HV *params
    HV *place
  CODE:
    char err[SS_ERRLEN]; ss_mesh m; ss_params p; ss_stats st;
    to_params(aTHX_ params, &p);
    if (load_placed(aTHX_ stl, place, &p, &m, NULL, err)) croak("%s\n", err);
    int rc = ss_slice_goo(&m, &p, out, &st, err);
    HV *r = rc == 0 ? stats_hv(aTHX_ &st, &m) : NULL;
    ss_mesh_free(&m);
    if (rc) croak("%s\n", err);
    RETVAL = newRV_noinc((SV *)r);
  OUTPUT:
    RETVAL

SV *
_slice_parts(out, params, parts)
    const char *out
    HV *params
    AV *parts
  CODE:
    /* parts: [ { stl => PATH, place => { rotation, at_x, at_y, z_mm } }, ... ]
     * Each part is loaded and placed on its own, then all triangles are sliced
     * as one set (non-zero winding = union). Returns the stats plus per-part
     * placed bounds in "parts". */
    char err[SS_ERRLEN]; ss_params p; ss_stats st; ss_mesh all;
    double *cuts = NULL; size_t ncuts = 0; double *dims = NULL; size_t ndims = 0; double *loads = NULL; size_t nloads = 0;
    memset(&all, 0, sizeof all);
    to_params(aTHX_ params, &p);
    SSize_t n = av_len(parts) + 1;
    if (n < 1) croak("no parts\n");
    AV *pb = newAV();
    for (SSize_t i = 0; i < n; i++) {
        SV **e = av_fetch(parts, i, 0);
        if (!e || !SvROK(*e) || SvTYPE(SvRV(*e)) != SVt_PVHV) { ss_mesh_free(&all); SvREFCNT_dec((SV *)pb); croak("part %ld is not a hash\n", (long)i); }
        HV *ph = (HV *)SvRV(*e);
        SV **stl = hv_fetchs(ph, "stl", 0);
        if (!stl || !SvOK(*stl)) { ss_mesh_free(&all); SvREFCNT_dec((SV *)pb); croak("part %ld has no stl\n", (long)i); }
        ss_mesh m; double moved[3];
        memset(&m, 0, sizeof m);
        SV **cs = hv_fetchs(ph, "cuts", 0), **ds = hv_fetchs(ph, "dims", 0), **ls = hv_fetchs(ph, "loads", 0);
        if (load_placed(aTHX_ SvPV_nolen(*stl), h_hash(aTHX_ ph, "place"), &p, &m, moved, err)
            || ss_mesh_append(&all, &m, err) || get_cuts(aTHX_ cs ? *cs : NULL, moved, &cuts, &ncuts, err)
            || get_dims(aTHX_ ds ? *ds : NULL, moved, &dims, &ndims, err) || get_loads(aTHX_ ls ? *ls : NULL, NULL, &loads, &nloads, err)) {
            if (m.v) ss_mesh_free(&m);
            ss_mesh_free(&all); free(cuts); free(dims); free(loads); SvREFCNT_dec((SV *)pb); croak("%s\n", err);
        }
        HV *b = newHV();
        hv_stores(b, "min", vec3(aTHX_ m.min));
        hv_stores(b, "max", vec3(aTHX_ m.max));
        av_push(pb, newRV_noinc((SV *)b));
        ss_mesh_free(&m);
    }
    p.cuts = cuts; p.ncuts = ncuts;
    p.dims = dims; p.ndims = ndims; p.dim_from_mm = h_num(aTHX_ params, "dim_from_mm", 0);
    p.loads = loads; p.nloads = nloads;
    int rc = ss_slice_goo(&all, &p, out, &st, err);
    HV *r = rc == 0 ? stats_hv(aTHX_ &st, &all) : NULL;
    ss_mesh_free(&all); free(cuts); free(dims); free(loads);
    if (rc) { SvREFCNT_dec((SV *)pb); croak("%s\n", err); }
    hv_stores(r, "parts", newRV_noinc((SV *)pb));
    RETVAL = newRV_noinc((SV *)r);
  OUTPUT:
    RETVAL

SV *
_mesh_check(stl, opts, out_stl)
    const char *stl
    HV *opts
    SV *out_stl
  CODE:
    /* check and repair a mesh (scale, weld, drops, facing, small gaps, inside-out shells); writes the result to
     * out_stl when given and something changed. Returns the counts */
    char err[SS_ERRLEN]; ss_mesh m, r; ss_check_opts o; ss_check_info ci;
    ss_check_opts_default(&o);
    o.scale = h_num(aTHX_ opts, "scale", o.scale); o.weld_mm = h_num(aTHX_ opts, "weld_mm", o.weld_mm);
    o.close_mm = h_num(aTHX_ opts, "close_mm", o.close_mm); o.close_max_edges = h_int(aTHX_ opts, "close_max_edges", o.close_max_edges);
    if (ss_mesh_load(&m, stl, err)) croak("%s\n", err);
    int rc = ss_mesh_check(&m, &o, &r, &ci, err);
    ss_mesh_free(&m);
    if (rc) croak("%s\n", err);
    if (ci.changed && out_stl && SvOK(out_stl) && ss_mesh_save_stl(&r, SvPV_nolen(out_stl), err)) { ss_mesh_free(&r); croak("%s\n", err); }
    HV *h = newHV();
#define PUTU(k) hv_stores(h, #k, newSVuv((UV)ci.k))
#define PUTI(k) hv_stores(h, #k, newSViv(ci.k))
#define PUTN(k) hv_stores(h, #k, newSVnv(ci.k))
    PUTU(tris_in); PUTU(tris_out); PUTU(vertices); PUTU(welded); PUTI(degenerate); PUTI(duplicate); PUTI(inner_pairs);
    PUTU(open_edges); PUTU(nonmanifold_edges); PUTI(shells); PUTI(faces_flipped); PUTI(nonorientable_edges);
    PUTI(shells_flipped); PUTI(cavities); PUTI(nested); PUTI(loops); PUTI(loops_closed); PUTI(tiny_closed); PUTI(pairs_kept); PUTI(nesting_skipped); PUTN(closed_mm); PUTN(open_mm);
    PUTN(largest_open_mm); PUTN(volume_mm3); PUTI(changed);
#undef PUTU
#undef PUTI
#undef PUTN
    hv_stores(h, "min", vec3(aTHX_ r.min));
    hv_stores(h, "max", vec3(aTHX_ r.max));
    ss_mesh_free(&r);
    RETVAL = newRV_noinc((SV *)h);
  OUTPUT:
    RETVAL

SV *
_orient(stl, rotations, opts)
    const char *stl
    AV *rotations
    HV *opts
  CODE:
    /* evaluate each rotation (9 numbers, or undef = as is); returns [ \%metrics, ... ] */
    char err[SS_ERRLEN]; ss_mesh m; ss_orient_opts o;
    ss_orient_opts_default(&o);
    orient_opts_hv(aTHX_ opts, &o);
    if (ss_mesh_load(&m, stl, err)) croak("%s\n", err);
    SSize_t n = av_len(rotations) + 1;
    int threads = h_int(aTHX_ opts, "threads", 1);
    double *rots = malloc(((size_t)n + 1) * 9 * sizeof *rots);
    ss_orient_metrics *xs = calloc((size_t)n + 1, sizeof *xs);
    if (!rots || !xs) { free(rots); free(xs); ss_mesh_free(&m); croak("out of memory\n"); }
    for (SSize_t i = 0; i < n; i++) {
        SV **e = av_fetch(rotations, i, 0);
        int rc = get_rot(aTHX_ e ? *e : NULL, rots + 9 * i);
        if (rc < 0) { free(rots); free(xs); ss_mesh_free(&m); croak("rotation %ld must have 9 numbers\n", (long)i); }
        if (rc == 0) { double *r = rots + 9 * i; memset(r, 0, 9 * sizeof *r); r[0] = r[4] = r[8] = 1; }
    }
    if (ss_orient_eval_many(&m, rots, (size_t)n, &o, xs, threads, err)) { free(rots); free(xs); ss_mesh_free(&m); croak("%s\n", err); }
    AV *res = newAV();
    for (SSize_t i = 0; i < n; i++) av_push(res, newRV_noinc((SV *)metrics_hv(aTHX_ &xs[i])));
    free(rots); free(xs);
    ss_mesh_free(&m);
    RETVAL = newRV_noinc((SV *)res);
  OUTPUT:
    RETVAL

SV *
_prepare(stl, rotation, opts, oopts, out_stl)
    const char *stl
    SV *rotation
    HV *opts
    HV *oopts
    SV *out_stl
  CODE:
    /* one part, in its print orientation: optional hollow (opts.hollow),
     * supports (opts.supports) and drain holes (opts.drains); the result (plate
     * frame: z = 0 is the plate) written to out_stl when given, and checked with
     * the orientation measures (holes cut). Returns
     * { points, info (supports), hollow, drains, cuts, check, volume_mm3, size } */
    char err[SS_ERRLEN]; ss_mesh m, all; double r[9];
    HV *hh = h_hash(aTHX_ opts, "hollow"), *sh = h_hash(aTHX_ opts, "supports"), *dh = h_hash(aTHX_ opts, "drains");
    ss_support_opts so; ss_orient_opts oo; ss_hollow_opts ho; ss_drain_opts dopt; double avoid_v[96];
    ss_support_opts_default(&so); ss_orient_opts_default(&oo); ss_hollow_opts_default(&ho); ss_drain_opts_default(&dopt);
    if (sh) {
#define SN(k) so.k = h_num(aTHX_ sh, #k, so.k)
        SN(cell_mm); SN(cantilever_mm); SN(slope_deg); SN(slope_window_mm); SN(base_zone_mm);
        SN(lift_mm); SN(raft_mm); SN(raft_margin_mm); SN(raft_chamfer_mm); SN(tip_d_mm); SN(tip_len_mm); SN(tip_depth_mm); SN(clear_mm);
        SN(shaft_d_mm); SN(base_d_mm); SN(base_len_mm); SN(route_max_mm); SN(merge_mm); SN(merge2_mm);
#undef SN
        so.max_cells = (size_t)h_num(aTHX_ sh, "max_cells", (double)so.max_cells);
        so.max_points = (int)h_num(aTHX_ sh, "max_points", so.max_points);
        so.min_tips = (int)h_num(aTHX_ sh, "min_tips", so.min_tips);
        so.merge_levels = (int)h_num(aTHX_ sh, "merge_levels", so.merge_levels);
    }
    if (hh) {
        ho.cell_mm = h_num(aTHX_ hh, "cell_mm", ho.cell_mm);
        ho.wall_mm = h_num(aTHX_ hh, "wall_mm", ho.wall_mm);
        ho.min_cavity_ml = h_num(aTHX_ hh, "min_cavity_ml", ho.min_cavity_ml);
        ho.max_cavities = (int)h_num(aTHX_ hh, "max_cavities", ho.max_cavities);
        ho.lattice_mm = h_num(aTHX_ hh, "lattice_mm", ho.lattice_mm);
        ho.lattice_d_mm = h_num(aTHX_ hh, "lattice_d_mm", ho.lattice_d_mm);
        ho.lattice_roof_mm = h_num(aTHX_ hh, "lattice_roof_mm", ho.lattice_roof_mm);
    }
    if (dh) {
        dopt.cell_mm = h_num(aTHX_ dh, "cell_mm", dopt.cell_mm);
        dopt.hole_d_mm = h_num(aTHX_ dh, "hole_d_mm", dopt.hole_d_mm);
        dopt.min_ml = h_num(aTHX_ dh, "min_ml", dopt.min_ml);
        dopt.max_holes = (int)h_num(aTHX_ dh, "max_holes", dopt.max_holes);
        dopt.cups = (int)h_num(aTHX_ dh, "cups", dopt.cups);
        dopt.min_cup_mm2 = h_num(aTHX_ dh, "min_cup_mm2", dopt.min_cup_mm2);
        SV **av = hv_fetchs(dh, "avoid", 0);
        if (av && SvROK(*av) && SvTYPE(SvRV(*av)) == SVt_PVAV) {
            AV *a = (AV *)SvRV(*av);
            SSize_t n = av_len(a) + 1;
            if (n > 32) croak("drains.avoid: at most 32 directions\n");
            for (SSize_t i = 0; i < n; i++) {
                SV **e = av_fetch(a, i, 0);
                if (!e || !SvROK(*e) || SvTYPE(SvRV(*e)) != SVt_PVAV || av_len((AV *)SvRV(*e)) != 2) croak("drains.avoid: each direction is [x, y, z]\n");
                for (int k = 0; k < 3; k++) { SV **c = av_fetch((AV *)SvRV(*e), k, 0); avoid_v[3 * i + k] = c ? SvNV(*c) : 0; }
            }
            dopt.avoid = avoid_v; dopt.navoid = (size_t)n;
        }
    }
    orient_opts_hv(aTHX_ oopts, &oo);
    int rc = get_rot(aTHX_ rotation, r);
    if (rc < 0) croak("rotation must have 9 numbers\n");
    if (ss_mesh_load(&m, stl, err)) croak("%s\n", err);
    if (rc > 0) ss_mesh_rotate(&m, r);
    ss_mesh_bounds(&m);
    /* a flat cut at the bottom (M11, a proposal for the user's own design): opts.flat_mm above the lowest point */
    double flat_mm = h_num(aTHX_ opts, "flat_mm", 0), flat_removed = 0;
    if (flat_mm > 0) {
        double v_before = ss_mesh_volume(&m);
        if (ss_mesh_clip_below(&m, m.min[2] + flat_mm, err)) { ss_mesh_free(&m); croak("%s\n", err); }
        flat_removed = v_before - ss_mesh_volume(&m);
    }
    /* chamfers under flat overhangs (M11): opts.chamfer = { cell_mm, min_depth_mm, max_depth_mm } */
    HV *chh = h_hash(aTHX_ opts, "chamfer");
    ss_chamfer_info chi; memset(&chi, 0, sizeof chi);
    if (chh) {
        ss_chamfer_opts co; ss_chamfer_opts_default(&co);
        co.cell_mm = h_num(aTHX_ chh, "cell_mm", co.cell_mm);
        co.min_depth_mm = h_num(aTHX_ chh, "min_depth_mm", co.min_depth_mm);
        co.max_depth_mm = h_num(aTHX_ chh, "max_depth_mm", co.max_depth_mm);
        ss_mesh add; memset(&add, 0, sizeof add);
        if (ss_chamfer_fill(&m, &co, &add, &chi, err) || ss_mesh_append(&m, &add, err)) { ss_mesh_free(&add); ss_mesh_free(&m); croak("%s\n", err); }
        ss_mesh_free(&add);
    }
    double vol0 = ss_mesh_volume(&m);
    ss_hollow_info hi; memset(&hi, 0, sizeof hi);
    if (hh) {
        ss_mesh cav; memset(&cav, 0, sizeof cav);
        if (ss_hollow(&m, &ho, &cav, &hi, err) || ss_mesh_append(&m, &cav, err)) { ss_mesh_free(&cav); ss_mesh_free(&m); croak("%s\n", err); }
        ss_mesh_free(&cav);
    }
    ss_support_pt *pts = NULL; ss_support_info info; memset(&info, 0, sizeof info);
    memset(&all, 0, sizeof all);
    if (sh) {
        if (ss_support_plan(&m, &so, &pts, &info, err)) { ss_mesh_free(&m); croak("%s\n", err); }
        if (ss_support_build(&m, pts, info.npts, &so, &all, &info, err)) { free(pts); ss_mesh_free(&m); croak("%s\n", err); }
    } else {
        if (ss_mesh_append(&all, &m, err)) { ss_mesh_free(&m); croak("%s\n", err); }
        ss_mesh_translate(&all, 0, 0, -all.min[2]);
    }
    double part_vol = ss_mesh_volume(&m);
    ss_mesh_free(&m);
    double cuts[7 * 32]; size_t ncuts = 0; ss_drain_info di; memset(&di, 0, sizeof di);
    if (dh && ss_drain_plan(&all, &dopt, cuts, 32, &ncuts, &di, err)) { free(pts); ss_mesh_free(&all); croak("%s\n", err); }
    if (SvOK(out_stl) && ss_mesh_save_stl(&all, SvPV_nolen(out_stl), err)) { free(pts); ss_mesh_free(&all); croak("%s\n", err); }
    ss_orient_metrics x;
    oo.cuts = ncuts ? cuts : NULL; oo.ncuts = ncuts;
    int crc;
    if (sh) crc = ss_support_check(&all, &info, &oo, &x, err);
    else crc = ss_orient_eval(&all, NULL, &oo, &x, err);
    if (crc) { free(pts); ss_mesh_free(&all); croak("%s\n", err); }
    double cured = 0;
    if (ss_mesh_cured_mm3(&all, 0, &cured, err)) { free(pts); ss_mesh_free(&all); croak("%s\n", err); }
    HV *res = newHV(), *ih = newHV(), *hv = newHV(), *dv = newHV();
    AV *pa = newAV(), *ca = newAV();
    static const char *reasons[6] = {"", "island", "cantilever", "shallow", "base", "peel"};
    for (size_t i = 0; i < info.npts; i++) {
        HV *ph = newHV();
        hv_stores(ph, "x", newSVnv(pts[i].x)); hv_stores(ph, "y", newSVnv(pts[i].y));
        hv_stores(ph, "z_top", newSVnv(pts[i].z_top)); hv_stores(ph, "z_base", newSVnv(pts[i].z_base));
        hv_stores(ph, "reason", newSVpv(reasons[pts[i].reason], 0));
        hv_stores(ph, "on_part", newSViv(pts[i].on_part));
        hv_stores(ph, "internal", newSViv(pts[i].internal));
        { AV *na = newAV(); for (int k = 0; k < 3; k++) av_push(na, newSVnv(pts[i].n_top[k])); hv_stores(ph, "n_top", newRV_noinc((SV *)na)); }
        if (pts[i].routed) { AV *ka = newAV(); av_push(ka, newSVnv(pts[i].kx)); av_push(ka, newSVnv(pts[i].ky)); av_push(ka, newSVnv(pts[i].kz)); hv_stores(ph, "knee", newRV_noinc((SV *)ka)); }
        if (pts[i].trunk2 > 0) { AV *ja = newAV(); av_push(ja, newSVnv(pts[i].jx)); av_push(ja, newSVnv(pts[i].jy)); av_push(ja, newSVnv(pts[i].jz)); hv_stores(ph, "joint", newRV_noinc((SV *)ja));
                                 hv_stores(ph, "turn_z", newSVnv(pts[i].tz)); hv_stores(ph, "trunk", newSViv(pts[i].trunk)); }
        av_push(pa, newRV_noinc((SV *)ph));
    }
    hv_stores(ih, "cell_mm", newSVnv(info.cell_mm));
    hv_stores(ih, "points", newSViv((IV)info.npts));
    hv_stores(ih, "routed", newSViv(info.routed));
    hv_stores(ih, "snapped", newSViv(info.snapped)); hv_stores(ih, "max_snap_mm", newSVnv(info.max_snap_mm));
    hv_stores(ih, "no_contact", newSViv(info.no_contact)); hv_stores(ih, "through_part", newSViv(info.through_part));
    hv_stores(ih, "touch_part", newSViv(info.touch_part));
    hv_stores(ih, "island", newSViv(info.by_reason[1])); hv_stores(ih, "cantilever", newSViv(info.by_reason[2]));
    hv_stores(ih, "shallow", newSViv(info.by_reason[3])); hv_stores(ih, "base", newSViv(info.by_reason[4]));
    hv_stores(ih, "peel", newSViv(info.by_reason[5]));
    hv_stores(ih, "on_part", newSViv(info.on_part));
    hv_stores(ih, "internal", newSViv(info.internal));
    hv_stores(ih, "trunks", newSViv(info.trunks)); hv_stores(ih, "trunks2", newSViv(info.trunks2)); hv_stores(ih, "merged", newSViv(info.merged));
    hv_stores(ih, "raft_mm2", newSVnv(info.raft_mm2));
    hv_stores(ih, "lift_mm", newSVnv(sh && so.lift_mm > 0 ? ceil(so.lift_mm / info.cell_mm - 1e-9) * info.cell_mm : 0));
    hv_stores(ih, "volume_mm3", newSVnv(ss_mesh_volume(&all)));
    hv_stores(hv, "cell_mm", newSVnv(hi.cell_mm)); hv_stores(hv, "cavity_mm3", newSVnv(hi.cavity_mm3)); hv_stores(hv, "lattice_mm3", newSVnv(hi.lattice_mm3));
    hv_stores(hv, "lattice_runs", newSViv(hi.lattice_runs)); hv_stores(hv, "lattice_kept", newSViv(hi.lattice_kept));
    hv_stores(hv, "cavities", newSViv(hi.cavities)); hv_stores(hv, "solid_mm3", newSVnv(vol0)); hv_stores(hv, "part_mm3", newSVnv(part_vol));
    hv_stores(dv, "cell_mm", newSVnv(di.cell_mm)); hv_stores(dv, "enclosed_mm3", newSVnv(di.enclosed_mm3));
    hv_stores(dv, "enclosed", newSViv(di.enclosed)); hv_stores(dv, "holes", newSViv(di.holes)); hv_stores(dv, "down", newSViv(di.down)); hv_stores(dv, "cups", newSViv(di.cups)); hv_stores(dv, "pockets", newSViv(di.pockets)); hv_stores(dv, "hang_mm3", newSVnv(di.hang_mm3));
    { AV *ck = newAV(); for (size_t i = 0; i < ncuts; i++) av_push(ck, newSViv((di.cup_mask >> i) & 1)); hv_stores(dv, "cup_cut", newRV_noinc((SV *)ck)); }
    for (size_t k = 0; k < ncuts; k++) {
        AV *c = newAV();
        for (int j = 0; j < 7; j++) av_push(c, newSVnv(cuts[7 * k + j]));
        av_push(ca, newRV_noinc((SV *)c));
    }
    hv_stores(res, "points", newRV_noinc((SV *)pa));
    hv_stores(res, "info", newRV_noinc((SV *)ih));
    hv_stores(res, "hollow", newRV_noinc((SV *)hv));
    hv_stores(res, "drains", newRV_noinc((SV *)dv));
    hv_stores(res, "cuts", newRV_noinc((SV *)ca));
    hv_stores(res, "check", newRV_noinc((SV *)metrics_hv(aTHX_ &x)));
    hv_stores(res, "volume_mm3", newSVnv(ss_mesh_volume(&all)));
    hv_stores(res, "cured_mm3", newSVnv(cured));
    if (chh) {
        HV *ch = newHV();
        hv_stores(ch, "cell_mm", newSVnv(chi.cell_mm)); hv_stores(ch, "added_mm3", newSVnv(chi.added_mm3)); hv_stores(ch, "max_depth_mm", newSVnv(chi.max_depth_mm));
        hv_stores(ch, "pieces", newSViv(chi.pieces)); hv_stores(ch, "kept", newSViv(chi.kept)); hv_stores(ch, "bridging", newSViv(chi.bridging));
        hv_stores(ch, "to_plate", newSViv(chi.to_plate)); hv_stores(ch, "floating", newSViv(chi.floating));
        hv_stores(ch, "shallow", newSViv(chi.shallow)); hv_stores(ch, "deep", newSViv(chi.deep));
        hv_stores(res, "chamfer", newRV_noinc((SV *)ch));
    }
    if (flat_mm > 0) { HV *fh = newHV(); hv_stores(fh, "mm", newSVnv(flat_mm)); hv_stores(fh, "removed_mm3", newSVnv(flat_removed)); hv_stores(res, "flat", newRV_noinc((SV *)fh)); }
    hv_stores(res, "size", vec3(aTHX_ (double[3]){all.max[0] - all.min[0], all.max[1] - all.min[1], all.max[2] - all.min[2]}));
    free(pts); ss_mesh_free(&all);
    RETVAL = newRV_noinc((SV *)res);
  OUTPUT:
    RETVAL

SV *
goo_layer(path, i)
    const char *path
    UV i
  CODE:
    /* layer i (0-based) of a GOO file, decoded: { z, w, h, pixels => res_x*res_y bytes, row 0 first } */
    char err[SS_ERRLEN]; ss_goo g; float z = 0;
    if (ss_goo_open(&g, path, err)) croak("%s\n", err);
    if (i >= g.layers) { ss_goo_close(&g); croak("layer %lu out of range (%u layers)\n", (unsigned long)i, g.layers); }
    SV *px = newSV((STRLEN)g.res_x * g.res_y + 1);
    SvPOK_on(px);
    if (ss_goo_layer(&g, (uint32_t)i, (uint8_t *)SvPVX(px), &z, err)) { SvREFCNT_dec(px); ss_goo_close(&g); croak("%s\n", err); }
    SvCUR_set(px, (STRLEN)g.res_x * g.res_y);
    HV *h = newHV();
    hv_stores(h, "z", newSVnv(z)); hv_stores(h, "w", newSViv(g.res_x)); hv_stores(h, "h", newSViv(g.res_y));
    hv_stores(h, "pixels", px);
    ss_goo_close(&g);
    RETVAL = newRV_noinc((SV *)h);
  OUTPUT:
    RETVAL

SV *
flat_faces(stl, k = 8)
    const char *stl
    int k
  CODE:
    /* [ { dir => [x,y,z], contact_mm2 => A }, ... ]: faces to put on the plate */
    char err[SS_ERRLEN]; ss_mesh m; int found = 0;
    if (k < 1 || k > 64) croak("k must be 1..64\n");
    double dirs[64 * 3], contact[64];
    if (ss_mesh_load(&m, stl, err)) croak("%s\n", err);
    int rc = ss_mesh_flat_faces(&m, k, dirs, contact, &found, err);
    ss_mesh_free(&m);
    if (rc) croak("%s\n", err);
    AV *res = newAV();
    for (int i = 0; i < found; i++) {
        HV *h = newHV();
        hv_stores(h, "dir", vec3(aTHX_ dirs + i * 3));
        hv_stores(h, "contact_mm2", newSVnv(contact[i]));
        av_push(res, newRV_noinc((SV *)h));
    }
    RETVAL = newRV_noinc((SV *)res);
  OUTPUT:
    RETVAL

SV *
render_rgb(stl, rotation, w, h)
    const char *stl
    SV *rotation
    int w
    int h
  CODE:
    /* shaded preview of the (rotated) part as packed RGB, w*h*3 bytes */
    char err[SS_ERRLEN]; ss_mesh m; double r[9];
    if (w < 16 || h < 16 || w > 2048 || h > 2048) croak("render size must be 16..2048\n");
    int rc = get_rot(aTHX_ rotation, r);
    if (rc < 0) croak("rotation must have 9 numbers\n");
    if (ss_mesh_load(&m, stl, err)) croak("%s\n", err);
    if (rc > 0) ss_mesh_rotate(&m, r);
    uint16_t *px = malloc((size_t)w * h * sizeof *px);
    if (!px) { ss_mesh_free(&m); croak("out of memory\n"); }
    ss_preview(&m, w, h, px);
    ss_mesh_free(&m);
    SV *out = newSV((STRLEN)w * h * 3 + 1);
    SvPOK_on(out);
    unsigned char *o = (unsigned char *)SvPVX(out);
    for (size_t i = 0; i < (size_t)w * h; i++) {
        uint16_t v = px[i];
        unsigned r5 = v >> 11, g6 = (v >> 5) & 63, b5 = v & 31;
        o[i * 3] = (unsigned char)((r5 * 527 + 23) >> 6);
        o[i * 3 + 1] = (unsigned char)((g6 * 259 + 33) >> 6);
        o[i * 3 + 2] = (unsigned char)((b5 * 527 + 23) >> 6);
    }
    SvCUR_set(out, (STRLEN)w * h * 3);
    free(px);
    RETVAL = out;
  OUTPUT:
    RETVAL

SV *
_openings(stl, rotation, step_mm, max_d_mm)
    const char *stl
    SV *rotation
    double step_mm
    double max_d_mm
  CODE:
    /* [ { axis => 0|1|2, at => [x,y,z], d_mm }, ... ]: small holes in the (rotated) part's sections */
    char err[SS_ERRLEN]; ss_mesh m; double r[9];
    int rc = get_rot(aTHX_ rotation, r);
    if (rc < 0) croak("rotation must have 9 numbers\n");
    if (ss_mesh_load(&m, stl, err)) croak("%s\n", err);
    if (rc > 0) { ss_mesh_rotate(&m, r); ss_mesh_bounds(&m); }
    ss_opening *o = NULL; size_t n = 0;
    rc = ss_small_openings(&m, step_mm, max_d_mm, 20000, &o, &n, err);
    ss_mesh_free(&m);
    if (rc) croak("%s\n", err);
    AV *res = newAV();
    for (size_t i = 0; i < n; i++) {
        HV *h = newHV();
        double at[3] = {o[i].x, o[i].y, o[i].z};
        hv_stores(h, "axis", newSViv(o[i].axis));
        hv_stores(h, "at", vec3(aTHX_ at));
        hv_stores(h, "d_mm", newSVnv(o[i].d_mm));
        av_push(res, newRV_noinc((SV *)h));
    }
    free(o);
    RETVAL = newRV_noinc((SV *)res);
  OUTPUT:
    RETVAL

SV *
_thin_walls(stl, rotation, min_mm, cell_mm)
    const char *stl
    SV *rotation
    double min_mm
    double cell_mm
  CODE:
    /* { cell_mm, xy_mm3, z_mm2, spots => [ { kind => xy|z, layer, box => [x0,y0,x1,y1], z, t_mm, cells } ] } */
    char err[SS_ERRLEN]; ss_mesh m; double r[9];
    int rc = get_rot(aTHX_ rotation, r);
    if (rc < 0) croak("rotation must have 9 numbers\n");
    if (ss_mesh_load(&m, stl, err)) croak("%s\n", err);
    if (rc > 0) ss_mesh_rotate(&m, r);
    ss_mesh_bounds(&m);
    ss_thin_spot *sp = NULL; size_t n = 0; ss_thin_info ti;
    rc = ss_thin_walls(&m, min_mm, cell_mm, 60000000, &sp, &n, &ti, err);
    ss_mesh_free(&m);
    if (rc) croak("%s\n", err);
    HV *res = newHV(); AV *a = newAV();
    for (size_t i = 0; i < n; i++) {
        HV *h = newHV(); AV *b = newAV();
        hv_stores(h, "kind", newSVpv(sp[i].kind == 1 ? "xy" : "z", 0));
        hv_stores(h, "layer", newSViv(sp[i].layer));
        av_push(b, newSVnv(sp[i].x0)); av_push(b, newSVnv(sp[i].y0)); av_push(b, newSVnv(sp[i].x1)); av_push(b, newSVnv(sp[i].y1));
        hv_stores(h, "box", newRV_noinc((SV *)b));
        hv_stores(h, "z", newSVnv(sp[i].z)); hv_stores(h, "t_mm", newSVnv(sp[i].t_mm)); hv_stores(h, "cells", newSVuv(sp[i].cells));
        av_push(a, newRV_noinc((SV *)h));
    }
    free(sp);
    hv_stores(res, "cell_mm", newSVnv(ti.cell_mm)); hv_stores(res, "xy_mm3", newSVnv(ti.xy_mm3)); hv_stores(res, "z_mm2", newSVnv(ti.z_mm2));
    hv_stores(res, "spots", newRV_noinc((SV *)a));
    RETVAL = newRV_noinc((SV *)res);
  OUTPUT:
    RETVAL
