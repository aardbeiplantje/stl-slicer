/* Small openings: holes through the part along x, y or z, found as inner
 * loops (holes) of the mesh's cross-sections. A plane every step_mm along each
 * axis is cut with the mesh; the segments are oriented by the face normal
 * (outward on the right), linked into loops by their exact end points (the
 * shared-edge points are interpolated from a canonical end, so both triangles
 * give the same bits), and a loop with negative area is a hole in that section.
 * Holes smaller than max_d_mm (as the diameter of a circle of the same area)
 * are returned, one per plane; the caller groups them into openings. Only
 * plain double arithmetic in a fixed order. */
#include "stlslice.h"
#include "internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

typedef struct { double a[2], b[2]; } seg2;

static int cmp_start(const void *x, const void *y) {
    const seg2 *p = x, *q = y;
    if (p->a[0] != q->a[0]) return p->a[0] < q->a[0] ? -1 : 1;
    if (p->a[1] != q->a[1]) return p->a[1] < q->a[1] ? -1 : 1;
    if (p->b[0] != q->b[0]) return p->b[0] < q->b[0] ? -1 : 1;
    if (p->b[1] != q->b[1]) return p->b[1] < q->b[1] ? -1 : 1;
    return 0;
}

static int push_hole(ss_opening **out, size_t *n, size_t *cap, ss_opening h, char *err) {
    if (*n == *cap) {
        size_t nc = *cap ? *cap * 2 : 64;
        ss_opening *np = realloc(*out, nc * sizeof *np);
        if (!np) { snprintf(err, SS_ERRLEN, "out of memory (openings)"); return -1; }
        *out = np; *cap = nc;
    }
    (*out)[(*n)++] = h;
    return 0;
}

int ss_small_openings(const ss_mesh *m, double step_mm, double max_d_mm, int max_found,
                      ss_opening **found, size_t *nfound, char *err) {
    *found = NULL; *nfound = 0;
    if (step_mm <= 0 || max_d_mm <= 0) { snprintf(err, SS_ERRLEN, "openings: step and size must be > 0"); return -1; }
    static const int AX[3][3] = {{0, 1, 2}, {1, 2, 0}, {2, 0, 1}};   /* (u, v, w) for planes across z, x, y */
    static const int AXIS[3] = {2, 0, 1};
    double amax = 3.14159265358979 * max_d_mm * max_d_mm / 4;
    int flip = ss_mesh_volume(m) < 0;
    seg2 *seg = NULL; size_t cap = 0;
    unsigned char *used = NULL; size_t capu = 0;
    ss_opening *out = NULL; size_t nout = 0, capo = 0;
    int rc = -1;
    for (int k = 0; k < 3; k++) {
        int iu = AX[k][0], iv = AX[k][1], iw = AX[k][2];
        double w0 = m->min[iw], w1 = m->max[iw];
        int nplanes = (int)floor((w1 - w0) / step_mm);
        for (int pl = 0; pl < nplanes; pl++) {
            double w = w0 + step_mm * (pl + 0.5);
            size_t ns = 0;
            for (size_t t = 0; t < m->ntri; t++) {
                const double *tv = m->v + t * 9;
                int above[3], na = 0;
                for (int q = 0; q < 3; q++) { above[q] = tv[q * 3 + iw] > w; na += above[q]; }
                if (na == 0 || na == 3) continue;
                double pt[2][2]; int np = 0;
                for (int e = 0; e < 3 && np < 2; e++) {
                    int a = e, b = (e + 1) % 3;
                    if (above[a] == above[b]) continue;
                    const double *pa = tv + a * 3, *pb = tv + b * 3;
                    if (pa[iw] > pb[iw] || (pa[iw] == pb[iw] && (pa[iu] > pb[iu] || (pa[iu] == pb[iu] && pa[iv] > pb[iv])))) {
                        const double *tmp = pa; pa = pb; pb = tmp;
                    }
                    double s = (w - pa[iw]) / (pb[iw] - pa[iw]);
                    pt[np][0] = pa[iu] + s * (pb[iu] - pa[iu]);
                    pt[np][1] = pa[iv] + s * (pb[iv] - pa[iv]);
                    np++;
                }
                if (np != 2) continue;
                double ex[3] = {tv[3] - tv[0], tv[4] - tv[1], tv[5] - tv[2]}, fx[3] = {tv[6] - tv[0], tv[7] - tv[1], tv[8] - tv[2]};
                double nrm[3] = {ex[1] * fx[2] - ex[2] * fx[1], ex[2] * fx[0] - ex[0] * fx[2], ex[0] * fx[1] - ex[1] * fx[0]};
                double nu = flip ? -nrm[iu] : nrm[iu], nv = flip ? -nrm[iv] : nrm[iv];
                double du = pt[1][0] - pt[0][0], dv = pt[1][1] - pt[0][1];
                if (du == 0 && dv == 0) continue;
                if (ns == cap) {
                    size_t nc = cap ? cap * 2 : 1024;
                    seg2 *nsg = realloc(seg, nc * sizeof *nsg);
                    if (!nsg) { snprintf(err, SS_ERRLEN, "out of memory (openings)"); goto done; }
                    seg = nsg; cap = nc;
                }
                int fwd = dv * nu - du * nv > 0;          /* outward normal on the right of a -> b */
                seg2 *sg = &seg[ns++];
                memcpy(sg->a, pt[fwd ? 0 : 1], sizeof sg->a);
                memcpy(sg->b, pt[fwd ? 1 : 0], sizeof sg->b);
            }
            if (ns < 3) continue;
            SS_QSORT(seg, ns, sizeof *seg, cmp_start);
            if (ns > capu) {
                unsigned char *nu2 = realloc(used, ns);
                if (!nu2) { snprintf(err, SS_ERRLEN, "out of memory (openings)"); goto done; }
                used = nu2; capu = ns;
            }
            memset(used, 0, ns);
            for (size_t s0 = 0; s0 < ns; s0++) {
                if (used[s0]) continue;
                double area = 0, cu = 0, cv = 0; size_t len = 0, cur = s0; int closed = 0;
                while (!used[cur]) {
                    used[cur] = 1; len++;
                    const seg2 *g = &seg[cur];
                    double cr = g->a[0] * g->b[1] - g->b[0] * g->a[1];
                    area += cr; cu += (g->a[0] + g->b[0]) * cr; cv += (g->a[1] + g->b[1]) * cr;
                    /* the next segment starts where this one ends */
                    size_t lo = 0, hi = ns;
                    while (lo < hi) {
                        size_t mid = (lo + hi) / 2;
                        const seg2 *q = &seg[mid];
                        if (q->a[0] < g->b[0] || (q->a[0] == g->b[0] && q->a[1] < g->b[1])) lo = mid + 1; else hi = mid;
                    }
                    size_t nx = ns;
                    for (size_t j = lo; j < ns && seg[j].a[0] == g->b[0] && seg[j].a[1] == g->b[1]; j++) {
                        if (j == s0) { closed = 1; break; }
                        if (!used[j]) { nx = j; break; }
                    }
                    if (closed || nx == ns) break;
                    cur = nx;
                }
                if (!closed || len < 3) continue;
                area /= 2;
                if (area >= 0 || -area > amax) continue;    /* outer contour, or a big hole */
                ss_opening h;
                h.axis = AXIS[k];
                double c[3];
                c[iu] = cu / (6 * area); c[iv] = cv / (6 * area); c[iw] = w;
                h.x = c[0]; h.y = c[1]; h.z = c[2];
                h.d_mm = 2 * sqrt(-area / 3.14159265358979);
                if ((int)nout >= max_found) { snprintf(err, SS_ERRLEN, "more than %d small openings found", max_found); goto done; }
                if (push_hole(&out, &nout, &capo, h, err)) goto done;
            }
        }
    }
    *found = out; *nfound = nout; out = NULL;
    rc = 0;
done:
    free(seg); free(used); free(out);
    return rc;
}
