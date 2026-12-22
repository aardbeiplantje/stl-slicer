/* STL loading (binary and ASCII) and simple transforms. */
#include "stlslice.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <ctype.h>

static float le_f32(const unsigned char *b) {
    uint32_t u = (uint32_t)b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 | (uint32_t)b[3] << 24;
    float f; memcpy(&f, &u, 4); return f;
}

static int load_ascii(ss_mesh *m, const char *buf, size_t len, char *err) {
    size_t cap = 1024, nv = 0;
    double *v = malloc(cap * 9 * sizeof *v);
    if (!v) { snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
    const char *p = buf, *end = buf + len;
    while (p < end) {
        const char *q = p;
        while (q < end && isspace((unsigned char)*q)) q++;
        if (end - q > 6 && !strncmp(q, "vertex", 6)) {
            char tmp[256]; size_t n = 0; q += 6;
            while (q < end && *q != '\n' && n < sizeof tmp - 1) tmp[n++] = *q++;
            tmp[n] = 0;
            double x, y, z;
            if (sscanf(tmp, "%lf %lf %lf", &x, &y, &z) != 3) { free(v); snprintf(err, SS_ERRLEN, "bad ASCII STL vertex line"); return -1; }
            if (nv / 3 >= cap) {
                cap *= 2; double *nvp = realloc(v, cap * 9 * sizeof *v);
                if (!nvp) { free(v); snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
                v = nvp;
            }
            v[nv * 3] = x; v[nv * 3 + 1] = y; v[nv * 3 + 2] = z; nv++;
        }
        while (q < end && *q != '\n') q++;
        p = q + 1;
    }
    if (nv == 0 || nv % 3) { free(v); snprintf(err, SS_ERRLEN, "ASCII STL: %zu vertices, not a multiple of 3", nv); return -1; }
    m->v = v; m->ntri = nv / 3;
    return 0;
}

int ss_mesh_load(ss_mesh *m, const char *path, char *err) {
    memset(m, 0, sizeof *m);
    FILE *f = fopen(path, "rb");
    if (!f) { snprintf(err, SS_ERRLEN, "%s: %s", path, strerror(errno)); return -1; }
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); snprintf(err, SS_ERRLEN, "%s: cannot seek", path); return -1; }
    long sz = ftell(f);
    if (sz < 0 || fseek(f, 0, SEEK_SET) != 0) { fclose(f); snprintf(err, SS_ERRLEN, "%s: cannot seek", path); return -1; }
    unsigned char *buf = malloc((size_t)sz + 1);
    if (!buf) { fclose(f); snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) { fclose(f); free(buf); snprintf(err, SS_ERRLEN, "%s: short read", path); return -1; }
    fclose(f);
    buf[sz] = 0;
    int rc = -1;
    if (sz >= 84) {
        uint32_t n = (uint32_t)buf[80] | (uint32_t)buf[81] << 8 | (uint32_t)buf[82] << 16 | (uint32_t)buf[83] << 24;
        if ((uint64_t)84 + (uint64_t)50 * n == (uint64_t)sz && n > 0) {
            m->v = malloc((size_t)n * 9 * sizeof *m->v);
            if (!m->v) { free(buf); snprintf(err, SS_ERRLEN, "out of memory"); return -1; }
            for (uint32_t i = 0; i < n; i++) {
                const unsigned char *t = buf + 84 + (size_t)50 * i + 12; /* skip normal */
                for (int k = 0; k < 9; k++) m->v[(size_t)i * 9 + k] = le_f32(t + 4 * k);
            }
            m->ntri = n; rc = 0;
        }
    }
    if (rc != 0) {
        if (sz >= 5 && !strncmp((char *)buf, "solid", 5)) rc = load_ascii(m, (char *)buf, (size_t)sz, err);
        else snprintf(err, SS_ERRLEN, "%s: not a binary or ASCII STL", path);
    }
    free(buf);
    if (rc == 0) ss_mesh_bounds(m);
    return rc;
}

void ss_mesh_free(ss_mesh *m) { free(m->v); memset(m, 0, sizeof *m); }

void ss_mesh_bounds(ss_mesh *m) {
    for (int k = 0; k < 3; k++) { m->min[k] = 1e300; m->max[k] = -1e300; }
    for (size_t i = 0; i < m->ntri * 3; i++)
        for (int k = 0; k < 3; k++) {
            double c = m->v[i * 3 + k];
            if (c < m->min[k]) m->min[k] = c;
            if (c > m->max[k]) m->max[k] = c;
        }
}

void ss_mesh_translate(ss_mesh *m, double dx, double dy, double dz) {
    for (size_t i = 0; i < m->ntri * 3; i++) { m->v[i * 3] += dx; m->v[i * 3 + 1] += dy; m->v[i * 3 + 2] += dz; }
    ss_mesh_bounds(m);
}

void ss_mesh_rotate(ss_mesh *m, const double r[9]) {
    for (size_t i = 0; i < m->ntri * 3; i++) {
        double *p = m->v + i * 3, x = p[0], y = p[1], z = p[2];
        p[0] = r[0] * x + r[1] * y + r[2] * z;
        p[1] = r[3] * x + r[4] * y + r[5] * z;
        p[2] = r[6] * x + r[7] * y + r[8] * z;
    }
    ss_mesh_bounds(m);
}

double ss_mesh_volume(const ss_mesh *m) {
    double vol = 0;
    for (size_t i = 0; i < m->ntri; i++) {
        const double *a = m->v + i * 9, *b = a + 3, *c = a + 6;
        vol += a[0] * (b[1] * c[2] - b[2] * c[1]) - a[1] * (b[0] * c[2] - b[2] * c[0]) + a[2] * (b[0] * c[1] - b[1] * c[0]);
    }
    return vol / 6;
}

int ss_mesh_append(ss_mesh *dst, const ss_mesh *src, char *err) {
    if (src->ntri == 0) return 0;
    if (src->ntri > (SIZE_MAX / (9 * sizeof(double))) - dst->ntri) {
        snprintf(err, SS_ERRLEN, "mesh too large to append");
        return -1;
    }
    size_t n = dst->ntri + src->ntri;
    double *v = realloc(dst->v, n * 9 * sizeof *v);
    if (!v) { snprintf(err, SS_ERRLEN, "out of memory appending %zu triangles", src->ntri); return -1; }
    memcpy(v + dst->ntri * 9, src->v, src->ntri * 9 * sizeof *v);
    dst->v = v; dst->ntri = n;
    ss_mesh_bounds(dst);
    return 0;
}

static void put_le32(unsigned char *b, uint32_t u) { b[0] = u & 255; b[1] = u >> 8 & 255; b[2] = u >> 16 & 255; b[3] = u >> 24 & 255; }

int ss_mesh_save_stl(const ss_mesh *m, const char *path, char *err) {
    if (m->ntri > UINT32_MAX) { snprintf(err, SS_ERRLEN, "too many triangles for STL"); return -1; }
    FILE *f = fopen(path, "wb");
    if (!f) { snprintf(err, SS_ERRLEN, "cannot write %s: %s", path, strerror(errno)); return -1; }
    unsigned char hdr[84]; memset(hdr, 0, sizeof hdr);
    memcpy(hdr, "stl2goo supported part", 22);
    put_le32(hdr + 80, (uint32_t)m->ntri);
    int bad = fwrite(hdr, 1, 84, f) != 84;
    unsigned char rec[50];
    for (size_t i = 0; i < m->ntri && !bad; i++) {
        memset(rec, 0, sizeof rec);
        for (int k = 0; k < 9; k++) {
            float fv = (float)m->v[i * 9 + k]; uint32_t u; memcpy(&u, &fv, 4);
            put_le32(rec + 12 + 4 * k, u);
        }
        bad = fwrite(rec, 1, 50, f) != 50;
    }
    if (fclose(f) != 0) bad = 1;
    if (bad) { snprintf(err, SS_ERRLEN, "write failed: %s", path); remove(path); return -1; }
    return 0;
}
