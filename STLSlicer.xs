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
    p->density_g_ml = h_num(aTHX_ h, "density_g_ml", p->density_g_ml);
    p->price_per_l = h_num(aTHX_ h, "price_per_l", p->price_per_l);
    h_str(aTHX_ h, "currency", p->currency, sizeof p->currency);
    p->volume_in_mm3 = h_int(aTHX_ h, "volume_in_mm3", p->volume_in_mm3);
    p->progress = h_int(aTHX_ h, "progress", p->progress);
}

static SV *vec3(pTHX_ const double *v) {
    AV *a = newAV();
    for (int k = 0; k < 3; k++) av_push(a, newSVnv(v[k]));
    return newRV_noinc((SV *)a);
}

MODULE = STLSlicer    PACKAGE = STLSlicer

PROTOTYPES: DISABLE

SV *
mesh_info(path)
    const char *path
  CODE:
    char err[SS_ERRLEN]; ss_mesh m;
    if (ss_mesh_load(&m, path, err)) croak("%s\n", err);
    HV *r = newHV();
    hv_stores(r, "triangles", newSVuv(m.ntri));
    hv_stores(r, "min", vec3(aTHX_ m.min));
    hv_stores(r, "max", vec3(aTHX_ m.max));
    hv_stores(r, "volume_mm3", newSVnv(ss_mesh_volume(&m)));
    ss_mesh_free(&m);
    RETVAL = newRV_noinc((SV *)r);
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
    if (ss_mesh_load(&m, stl, err)) croak("%s\n", err);
    /* rotation (row-major 3x3) about the mesh center, then put the bbox center at (at_x, at_y) and z min on the plate */
    SV **rot = hv_fetchs(place, "rotation", 0);
    if (rot && SvROK(*rot) && SvTYPE(SvRV(*rot)) == SVt_PVAV) {
        AV *a = (AV *)SvRV(*rot); double r[9];
        if (av_len(a) != 8) { ss_mesh_free(&m); croak("rotation must have 9 numbers\n"); }
        for (int k = 0; k < 9; k++) { SV **e = av_fetch(a, k, 0); r[k] = e ? SvNV(*e) : 0; }
        ss_mesh_rotate(&m, r);
    }
    double at_x = h_num(aTHX_ place, "at_x", p.size_x / 2), at_y = h_num(aTHX_ place, "at_y", p.size_y / 2);
    double lift = h_num(aTHX_ place, "z_mm", 0);
    ss_mesh_translate(&m, at_x - (m.min[0] + m.max[0]) / 2, at_y - (m.min[1] + m.max[1]) / 2, lift - m.min[2]);
    int rc = ss_slice_goo(&m, &p, out, &st, err);
    HV *r = newHV();
    if (rc == 0) {
        hv_stores(r, "layers", newSVuv(st.layers));
        hv_stores(r, "volume_mm3", newSVnv(st.volume_mm3));
        hv_stores(r, "base_area_mm2", newSVnv(st.base_area_mm2));
        hv_stores(r, "max_area_mm2", newSVnv(st.max_area_mm2));
        hv_stores(r, "max_area_layer", newSVuv(st.max_area_layer));
        hv_stores(r, "print_time_s", newSVnv(st.print_time_s));
        hv_stores(r, "file_bytes", newSVnv((NV)st.file_bytes));
        hv_stores(r, "seconds", newSVnv(st.seconds));
        hv_stores(r, "min", vec3(aTHX_ m.min));
        hv_stores(r, "max", vec3(aTHX_ m.max));
    }
    ss_mesh_free(&m);
    if (rc) { SvREFCNT_dec((SV *)r); croak("%s\n", err); }
    RETVAL = newRV_noinc((SV *)r);
  OUTPUT:
    RETVAL
