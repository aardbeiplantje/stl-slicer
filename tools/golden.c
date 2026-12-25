/* golden: run the engine's stages on one STL and write what they produce, so two
 * builds (x86_64 and aarch64, PLAN.md M10) can be compared byte for byte.
 *
 *   golden IN.stl OUTDIR
 *
 * writes OUTDIR/numbers.txt (the mesh check, orientation metrics, support points, hollow, drain,
 * openings and thin-wall results as C99 hex floats, so nothing is lost to
 * rounding), OUTDIR/part.goo (the part on the plate), OUTDIR/supported.stl and
 * OUTDIR/supported.goo (the part tilted, hollowed, lifted on supports and a
 * raft; the drain holes are planned and listed, not cut). Fixed parameters and timestamp; 3 threads. */
#include "../src/stlslice.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void rot_xy(double ax_deg, double ay_deg, double r[9]) {
    /* X then Y, as STLSlicer::Plate::rotation_matrix (rz = 0); literal values for 0/30/45 deg keep libm out */
    double cx, sx, cy, sy;
    if (ax_deg == 0) { cx = 1; sx = 0; } else if (ax_deg == 30) { cx = 0.8660254037844387; sx = 0.5; } else { cx = 0.7071067811865476; sx = 0.7071067811865476; }
    if (ay_deg == 0) { cy = 1; sy = 0; } else if (ay_deg == 30) { cy = 0.8660254037844387; sy = 0.5; } else { cy = 0.7071067811865476; sy = 0.7071067811865476; }
    /* R = Ry * Rx */
    double m[9] = { cy, sy * sx, sy * cx,
                    0,  cx,      -sx,
                    -sy, cy * sx, cy * cx };
    memcpy(r, m, sizeof m);
}

static void put_metrics(FILE *f, const char *tag, const ss_orient_metrics *x) {
    fprintf(f, "%s cell %a h %a base %a solid %a over %a ceil %a stair %a isl %d %a unsup %a cant %a pocket %a shallow %a "
               "cup %a %a %a %a %a load %a %a trapped %a\n", tag,
            x->cell_mm, x->height_mm, x->base_area_mm2, x->max_solid_mm2, x->overhang_mm2, x->ceiling_mm2, x->stair_mm2,
            x->islands, x->island_mm2, x->unsupported_mm2, x->max_cantilever_mm, x->base_pocket_mm2, x->shallow_mm2,
            x->max_cup_mm2, x->max_cup_z_mm, x->cup_z0_mm, x->cup_z1_mm, x->cup_mm3, x->peak_load_mm2, x->peak_load_z_mm, x->trapped_mm3);
}

static int place(ss_mesh *m, const ss_params *p) {
    ss_mesh_bounds(m);
    ss_mesh_translate(m, p->size_x / 2 - (m->min[0] + m->max[0]) / 2, p->size_y / 2 - (m->min[1] + m->max[1]) / 2, -m->min[2]);
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 3) { fprintf(stderr, "usage: golden IN.stl OUTDIR\n"); return 2; }
    char err[SS_ERRLEN], path[4096];
    ss_mesh m; memset(&m, 0, sizeof m);
    if (ss_mesh_load(&m, argv[1], err)) { fprintf(stderr, "%s\n", err); return 1; }
    snprintf(path, sizeof path, "%s/numbers.txt", argv[2]);
    FILE *f = fopen(path, "w");
    if (!f) { perror(path); return 1; }
    fprintf(f, "volume %a tris %zu\n", ss_mesh_volume(&m), m.ntri);
    {
        ss_check_opts co; ss_check_opts_default(&co); ss_check_info ci; ss_mesh r;
        if (ss_mesh_check(&m, &co, &r, &ci, err)) { fprintf(stderr, "check: %s\n", err); return 1; }
        fprintf(f, "check %zu %zu %d %d %d %zu %zu %d %d %d %d %d %d %a %a %a %d\n", ci.tris_out, ci.welded, ci.degenerate, ci.duplicate,
                ci.inner_pairs, ci.open_edges, ci.nonmanifold_edges, ci.shells, ci.faces_flipped, ci.shells_flipped, ci.cavities,
                ci.loops, ci.loops_closed, ci.closed_mm, ci.open_mm, ci.volume_mm3, ci.changed);
        ss_mesh_free(&r);
    }

    /* orientation: as given and four tilts, in threads */
    ss_orient_opts oo; ss_orient_opts_default(&oo);
    static const double tilts[5][2] = { {0, 0}, {30, 0}, {0, 30}, {45, 0}, {45, 45} };
    double rots[45]; ss_orient_metrics om[5];
    for (int i = 0; i < 5; i++) rot_xy(tilts[i][0], tilts[i][1], rots + 9 * i);
    if (ss_orient_eval_many(&m, rots, 5, &oo, om, 3, err)) { fprintf(stderr, "orient: %s\n", err); return 1; }
    for (int i = 0; i < 5; i++) { char tag[32]; snprintf(tag, sizeof tag, "orient%d", i); put_metrics(f, tag, &om[i]); }
    double dirs[18], contact[6]; int found = 0;
    if (ss_mesh_flat_faces(&m, 6, dirs, contact, &found, err)) { fprintf(stderr, "flat: %s\n", err); return 1; }
    for (int i = 0; i < found; i++) fprintf(f, "flat %a %a %a %a\n", dirs[3 * i], dirs[3 * i + 1], dirs[3 * i + 2], contact[i]);

    /* openings and thin walls as given */
    ss_opening *op = NULL; size_t nop = 0;
    if (ss_small_openings(&m, 0.3, 0.8, 20000, &op, &nop, err)) { fprintf(stderr, "openings: %s\n", err); return 1; }
    fprintf(f, "openings %zu\n", nop);
    for (size_t i = 0; i < nop; i++) fprintf(f, " %d %a %a %a %a\n", op[i].axis, op[i].x, op[i].y, op[i].z, op[i].d_mm);
    free(op);
    ss_thin_spot *ts = NULL; size_t nts = 0; ss_thin_info ti;
    if (ss_thin_walls(&m, 0.6, 0, 20000000, &ts, &nts, &ti, err)) { fprintf(stderr, "walls: %s\n", err); return 1; }
    fprintf(f, "walls %zu cell %a xy %a z %a\n", nts, ti.cell_mm, ti.xy_mm3, ti.z_mm2);
    for (size_t i = 0; i < nts; i++) fprintf(f, " %d %d %a %a %a %a %a %a %zu\n", ts[i].kind, ts[i].layer, ts[i].x0, ts[i].y0, ts[i].x1, ts[i].y1, ts[i].z, ts[i].t_mm, ts[i].cells);
    free(ts);

    /* the part on the plate as given */
    ss_params p; ss_params_default_saturn4(&p);
    snprintf(p.created, sizeof p.created, "2026-12-25T00:00:00Z");
    p.threads = 3;
    ss_mesh plate; memset(&plate, 0, sizeof plate);
    if (ss_mesh_append(&plate, &m, err)) { fprintf(stderr, "%s\n", err); return 1; }
    place(&plate, &p);
    ss_stats st;
    snprintf(path, sizeof path, "%s/part.goo", argv[2]);
    if (ss_slice_goo(&plate, &p, path, &st, err)) { fprintf(stderr, "slice: %s\n", err); return 1; }
    fprintf(f, "part layers %u volume %a time %a\n", st.layers, st.volume_mm3, st.print_time_s);
    ss_mesh_free(&plate);

    /* tilted 45 deg about x, hollowed, on supports and a raft, with drain holes */
    ss_mesh t; memset(&t, 0, sizeof t);
    if (ss_mesh_append(&t, &m, err)) { fprintf(stderr, "%s\n", err); return 1; }
    ss_mesh_rotate(&t, rots + 27);
    ss_hollow_opts ho; ss_hollow_opts_default(&ho);
    ss_hollow_info hi; memset(&hi, 0, sizeof hi);
    ss_mesh cav; memset(&cav, 0, sizeof cav);
    if (ss_hollow(&t, &ho, &cav, &hi, err) || ss_mesh_append(&t, &cav, err)) { fprintf(stderr, "hollow: %s\n", err); return 1; }
    if (cav.v) ss_mesh_free(&cav);
    fprintf(f, "hollow cell %a cavity %a n %d\n", hi.cell_mm, hi.cavity_mm3, hi.cavities);
    ss_support_opts so; ss_support_opts_default(&so);
    so.lift_mm = 5; so.merge_mm = 6; so.merge_levels = 2; so.min_tips = 8;
    ss_support_pt *pts = NULL; ss_support_info si; memset(&si, 0, sizeof si);
    if (ss_support_plan(&t, &so, &pts, &si, err)) { fprintf(stderr, "supports: %s\n", err); return 1; }
    fprintf(f, "supports %zu trunks %d %d merged %d routed %d on_part %d\n", si.npts, si.trunks, si.trunks2, si.merged, si.routed, si.on_part);
    for (size_t i = 0; i < si.npts; i++)
        fprintf(f, " %d %a %a %a %a %d %a %a %a %d %d\n", pts[i].reason, pts[i].x, pts[i].y, pts[i].z_top, pts[i].z_base,
                pts[i].routed, pts[i].kx, pts[i].ky, pts[i].kz, pts[i].trunk, pts[i].trunk2);
    ss_mesh sup; memset(&sup, 0, sizeof sup);
    if (ss_support_build(&t, pts, si.npts, &so, &sup, &si, err)) { fprintf(stderr, "build: %s\n", err); return 1; }
    ss_orient_metrics cm;
    if (ss_support_check(&sup, &si, &oo, &cm, err)) { fprintf(stderr, "check: %s\n", err); return 1; }
    put_metrics(f, "check", &cm);
    double cuts[7 * 16]; size_t ncuts = 0; ss_drain_opts dop; ss_drain_opts_default(&dop); ss_drain_info di;
    if (ss_drain_plan(&sup, &dop, cuts, 16, &ncuts, &di, err)) { fprintf(stderr, "drains: %s\n", err); return 1; }
    fprintf(f, "drains %zu enclosed %a\n", ncuts, di.enclosed_mm3);
    for (size_t i = 0; i < ncuts * 7; i++) fprintf(f, " %a", cuts[i]);
    fprintf(f, "\n");
    place(&sup, &p);
    snprintf(path, sizeof path, "%s/supported.stl", argv[2]);
    if (ss_mesh_save_stl(&sup, path, err)) { fprintf(stderr, "save: %s\n", err); return 1; }
    ss_mesh chk; memset(&chk, 0, sizeof chk);    /* read back: the STL writer is compared too */
    if (ss_mesh_load(&chk, path, err)) { fprintf(stderr, "%s\n", err); return 1; }
    snprintf(path, sizeof path, "%s/supported.goo", argv[2]);
    p.hole_comp_mm = 0.08; p.bottom_xy_comp_mm = 0.05;       /* both compensations on this one */
    if (ss_slice_goo(&chk, &p, path, &st, err)) { fprintf(stderr, "slice: %s\n", err); return 1; }
    fprintf(f, "supported layers %u volume %a time %a\n", st.layers, st.volume_mm3, st.print_time_s);
    free(pts); ss_mesh_free(&sup); ss_mesh_free(&chk); ss_mesh_free(&t); ss_mesh_free(&m);
    return fclose(f) == 0 ? 0 : 1;
}
