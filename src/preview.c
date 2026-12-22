/* Preview: orthographic, z-buffered, Lambert-shaded grey render of the mesh on
 * black, viewed from the front-left and above. Output RGB565 (host order). */
#include "stlslice.h"
#include <stdlib.h>
#include <string.h>
#include <math.h>

void ss_preview(const ss_mesh *m, int w, int h, uint16_t *out) {
    memset(out, 0, (size_t)w * h * sizeof *out);
    float *zb = malloc((size_t)w * h * sizeof *zb);
    if (!zb || m->ntri == 0) { free(zb); return; }
    for (int i = 0; i < w * h; i++) zb[i] = -1e30f;
    /* camera: eye direction e (model -> camera), azimuth from the front (-y), elevation above */
    const double az = 35 * M_PI / 180, el = 25 * M_PI / 180;
    double e[3] = {sin(az) * cos(el), -cos(az) * cos(el), sin(el)};
    double f[3] = {-e[0], -e[1], -e[2]}, up[3] = {0, 0, 1};
    double rt[3] = {f[1] * up[2] - f[2] * up[1], f[2] * up[0] - f[0] * up[2], f[0] * up[1] - f[1] * up[0]};
    double rl = sqrt(rt[0] * rt[0] + rt[1] * rt[1] + rt[2] * rt[2]);
    for (int k = 0; k < 3; k++) rt[k] /= rl;
    double u[3] = {rt[1] * f[2] - rt[2] * f[1], rt[2] * f[0] - rt[0] * f[2], rt[0] * f[1] - rt[1] * f[0]};
    double c[3] = {(m->min[0] + m->max[0]) / 2, (m->min[1] + m->max[1]) / 2, (m->min[2] + m->max[2]) / 2};
    size_t nv = m->ntri * 3;
    double *s = malloc(nv * 3 * sizeof *s);
    if (!s) { free(zb); return; }
    double smin[2] = {1e300, 1e300}, smax[2] = {-1e300, -1e300};
    for (size_t i = 0; i < nv; i++) {
        const double *v = m->v + i * 3;
        double p[3] = {v[0] - c[0], v[1] - c[1], v[2] - c[2]};
        double sx = p[0] * rt[0] + p[1] * rt[1] + p[2] * rt[2];
        double sy = p[0] * u[0] + p[1] * u[1] + p[2] * u[2];
        double sz = p[0] * e[0] + p[1] * e[1] + p[2] * e[2];   /* larger = nearer */
        s[i * 3] = sx; s[i * 3 + 1] = sy; s[i * 3 + 2] = sz;
        for (int k = 0; k < 2; k++) { if (s[i * 3 + k] < smin[k]) smin[k] = s[i * 3 + k]; if (s[i * 3 + k] > smax[k]) smax[k] = s[i * 3 + k]; }
    }
    double span = fmax(smax[0] - smin[0], smax[1] - smin[1]);
    if (span <= 0) span = 1;
    double scale = 0.85 * (w < h ? w : h) / span;
    double ox = w / 2.0 - scale * (smin[0] + smax[0]) / 2, oy = h / 2.0 + scale * (smin[1] + smax[1]) / 2;
    /* light from the upper left, slightly in front, in camera space (right, up, toward viewer) */
    const double L[3] = {-0.40, 0.55, 0.73};
    for (size_t t = 0; t < m->ntri; t++) {
        const double *v = m->v + t * 9;
        double ax = v[3] - v[0], ay = v[4] - v[1], az2 = v[5] - v[2];
        double bx = v[6] - v[0], by = v[7] - v[1], bz = v[8] - v[2];
        double n[3] = {ay * bz - az2 * by, az2 * bx - ax * bz, ax * by - ay * bx};
        double nl = sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        if (nl == 0) continue;
        double nc[3] = {(n[0] * rt[0] + n[1] * rt[1] + n[2] * rt[2]) / nl,
                        (n[0] * u[0] + n[1] * u[1] + n[2] * u[2]) / nl,
                        (n[0] * e[0] + n[1] * e[1] + n[2] * e[2]) / nl};
        double lam = fabs(nc[0] * L[0] + nc[1] * L[1] + nc[2] * L[2]);
        double shade = 0.20 + 0.80 * lam;
        double P[3][3];
        for (int k = 0; k < 3; k++) {
            const double *q = s + (t * 3 + k) * 3;
            P[k][0] = ox + q[0] * scale; P[k][1] = oy - q[1] * scale; P[k][2] = q[2];
        }
        int minx = (int)floor(fmin(P[0][0], fmin(P[1][0], P[2][0]))), maxx = (int)ceil(fmax(P[0][0], fmax(P[1][0], P[2][0])));
        int miny = (int)floor(fmin(P[0][1], fmin(P[1][1], P[2][1]))), maxy = (int)ceil(fmax(P[0][1], fmax(P[1][1], P[2][1])));
        if (minx < 0) minx = 0;
        if (miny < 0) miny = 0;
        if (maxx > w - 1) maxx = w - 1;
        if (maxy > h - 1) maxy = h - 1;
        double area = (P[1][0] - P[0][0]) * (P[2][1] - P[0][1]) - (P[2][0] - P[0][0]) * (P[1][1] - P[0][1]);
        if (fabs(area) < 1e-12) continue;
        for (int y = miny; y <= maxy; y++) for (int x = minx; x <= maxx; x++) {
            double px = x + 0.5, py = y + 0.5;
            double w0 = ((P[1][0] - px) * (P[2][1] - py) - (P[2][0] - px) * (P[1][1] - py)) / area;
            double w1 = ((P[2][0] - px) * (P[0][1] - py) - (P[0][0] - px) * (P[2][1] - py)) / area;
            double w2 = 1 - w0 - w1;
            if (w0 < 0 || w1 < 0 || w2 < 0) continue;
            float z = (float)(w0 * P[0][2] + w1 * P[1][2] + w2 * P[2][2]);
            size_t i = (size_t)y * w + x;
            if (z <= zb[i]) continue;
            zb[i] = z;
            int g = (int)(shade * 240 + 0.5);
            out[i] = (uint16_t)(((g >> 3) << 11) | ((g >> 2) << 5) | (g >> 3));
        }
    }
    free(s); free(zb);
}
