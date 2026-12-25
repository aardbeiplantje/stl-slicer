/* GOO V3.0 writer and reader. Layout: docs/goo-format.md (verified against a
 * Lychee-sliced Saturn 4 file that printed). Everything is big-endian. */
#include "stlslice.h"
#include "internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <time.h>
#include <sys/time.h>
#include <pthread.h>

#define GOO_HEADER_SIZE 195477u
#define GOO_SMALL 116
#define GOO_BIG 290

static const uint8_t GOO_MAGIC[8] = {0x07, 0x00, 0x00, 0x00, 0x44, 0x4C, 0x50, 0x00};
static const uint8_t GOO_TRAILER[11] = {0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x44, 0x4C, 0x50, 0x00};

void ss_params_default_saturn4(ss_params *p) {
    memset(p, 0, sizeof *p);
    p->res_x = 11520; p->res_y = 5120;
    p->size_x = 218.88; p->size_y = 122.88; p->size_z = 220;
    p->mirror_x = 0; p->mirror_y = 1;
    strcpy(p->printer_name, "Elegoo Saturn 4");
    strcpy(p->printer_type, "Elegoo Saturn 4");
    strcpy(p->profile_name, "default resin");
    p->layer_mm = 0.03;
    p->exposure_s = 2.6; p->bottom_exposure_s = 40;
    p->bottom_layers = 5; p->transition_layers = 5;
    p->aa_level = 8; p->grey_level = 1; p->blur_level = 1;
    p->exposure_delay_mode = 1;
    ss_motion b = {1, 0, 3, 3, 60, 4, 180, 4, 180, 3, 60};
    ss_motion n = {1, 0, 1, 3, 60, 4, 180, 4, 180, 3, 60};
    p->bottom = b; p->normal = n;
    p->pwm = 255; p->bottom_pwm = 255;
    p->density_g_ml = 1.1; p->price_per_l = 25;
    strcpy(p->currency, "EUR");
    p->volume_in_mm3 = 1;
    p->threads = 1;
    p->hole_comp_max_d_mm = 10;
}

/* ---- buffered big-endian writer ---- */
typedef struct { FILE *f; int bad; } wr_t;
static void w_bytes(wr_t *w, const void *b, size_t n) { if (!w->bad && fwrite(b, 1, n, w->f) != n) w->bad = 1; }
static void w_u8(wr_t *w, unsigned v) { uint8_t b = (uint8_t)v; w_bytes(w, &b, 1); }
static void w_u16(wr_t *w, unsigned v) { uint8_t b[2] = {(uint8_t)(v >> 8), (uint8_t)v}; w_bytes(w, b, 2); }
static void w_u32(wr_t *w, uint32_t v) { uint8_t b[4] = {(uint8_t)(v >> 24), (uint8_t)(v >> 16), (uint8_t)(v >> 8), (uint8_t)v}; w_bytes(w, b, 4); }
static void w_f32(wr_t *w, double d) { float f = (float)d; uint32_t u; memcpy(&u, &f, 4); w_u32(w, u); }
static void w_str(wr_t *w, const char *s, size_t width) {
    char buf[64] = {0}; size_t n = strlen(s); if (n > width) n = width;
    memcpy(buf, s, n); w_bytes(w, buf, width);
}
static void w_crlf(wr_t *w) { w_bytes(w, "\r\n", 2); }

/* Two-stage motion: lift_mm is the slow first stage and lift2_mm the total lift
 * height (the fast second stage covers lift2_mm - lift_mm); retract_mm is the
 * total retract and retract2_mm its slow last stage. This reproduces Lychee's
 * estimate for both reference jobs to within 0.01 s per layer (docs/goo-format.md). */
static double motion_time(const ss_motion *m) {
    double t = m->before_lift_s + m->after_lift_s + m->after_retract_s;
    double up2 = m->lift2_mm - m->lift_mm, down1 = m->retract_mm - m->retract2_mm;
    if (up2 < 0) up2 = 0;
    if (down1 < 0) down1 = 0;
    if (m->lift_speed > 0) t += m->lift_mm / m->lift_speed * 60;
    if (m->lift2_speed > 0) t += up2 / m->lift2_speed * 60;
    if (m->retract_speed > 0) t += down1 / m->retract_speed * 60;
    if (m->retract2_speed > 0) t += m->retract2_mm / m->retract2_speed * 60;
    return t;
}

static double layer_exposure(const ss_params *p, uint32_t i) {
    if ((int)i < p->bottom_layers) return p->bottom_exposure_s;
    int t = (int)i - p->bottom_layers;
    if (t < p->transition_layers) {
        double step = (p->bottom_exposure_s - p->exposure_s) / p->transition_layers; /* as Lychee: the last transition layer equals the normal exposure */
        return p->bottom_exposure_s - step * (t + 1);
    }
    return p->exposure_s;
}

static void write_motion(wr_t *w, const ss_motion *m) {
    w_f32(w, m->before_lift_s); w_f32(w, m->after_lift_s); w_f32(w, m->after_retract_s);
    w_f32(w, m->lift_mm); w_f32(w, m->lift_speed); w_f32(w, m->lift2_mm); w_f32(w, m->lift2_speed);
    w_f32(w, m->retract_mm); w_f32(w, m->retract_speed); w_f32(w, m->retract2_mm); w_f32(w, m->retract2_speed);
}

static void write_preview(wr_t *w, const ss_mesh *m, int size) {
    uint16_t *px = malloc((size_t)size * size * sizeof *px);
    if (!px) { w->bad = 1; return; }
    ss_preview(m, size, size, px);
    for (int i = 0; i < size * size; i++) w_u16(w, px[i]);
    free(px);
    w_crlf(w);
}

/* the motion of layer i (area: its cured area, prev: the layer below's), adaptive lift applied */
static ss_motion layer_motion(const ss_params *p, uint32_t i, double area, double prev) {
    if ((int)i < p->bottom_layers) return p->bottom;
    ss_motion m = p->normal;
    if (!p->adapt.on) return m;
    double z = p->layer_mm * (i + 1), load = area;
    for (size_t k = 0; k < p->nloads; k++) {
        const double *l = p->loads + 3 * k;
        if (z > l[0] && z <= l[1] + 1e-9) load += l[2];
    }
    double t = p->adapt.large_mm2 > p->adapt.small_mm2 ? (load - p->adapt.small_mm2) / (p->adapt.large_mm2 - p->adapt.small_mm2) : (load > p->adapt.small_mm2);
    if (p->adapt.jump_mm2 > 0 && i > 0 && area - prev > p->adapt.jump_mm2) t = 1;
    if (t < 0) t = 0;
    if (t > 1) t = 1;
    double f = p->adapt.fast + (p->adapt.slow - p->adapt.fast) * t;
    m.lift_speed *= f;
    if (m.lift2_speed > 0 && m.lift_speed > m.lift2_speed) m.lift_speed = m.lift2_speed;
    double e = p->adapt.extra_mm * t;
    m.lift_mm += e; m.lift2_mm += e; m.retract_mm += e;
    return m;
}

/* one layer record: settings, then the RLE with its checksum */
static void write_layer(wr_t *w, const ss_params *p, uint32_t i, const uint8_t *rle, size_t len, const ss_motion *mo) {
    double z = p->layer_mm * (i + 1);
    w_u16(w, 0);                              /* pause flag */
    w_f32(w, 0);                              /* pause z */
    w_f32(w, z);
    w_f32(w, layer_exposure(p, i));
    w_f32(w, p->light_off_s);
    write_motion(w, mo);
    w_u16(w, (unsigned)((int)i < p->bottom_layers ? p->bottom_pwm : p->pwm));
    w_crlf(w);
    w_u32(w, (uint32_t)(len + 2));
    w_u8(w, 0x55);
    w_bytes(w, rle, len);
    unsigned sum = 0;
    for (size_t k = 0; k < len; k++) sum += rle[k];
    w_u8(w, (~sum) & 0xFF);
    w_crlf(w);
}

/* the layers are written in order and summed in order, whichever thread made
 * them, so the file is the same for any thread count */
typedef struct { double prev, ptime; } acc_t;
static ss_motion account(const ss_params *p, uint32_t i, double area, double *vol, ss_stats *st, acc_t *a) {
    ss_motion m = layer_motion(p, i, area, a->prev);
    a->prev = area;
    a->ptime += layer_exposure(p, i) + p->light_off_s + motion_time(&m);
    *vol += area * p->layer_mm;
    if (i == 0) st->base_area_mm2 = area;
    if (area > st->max_area_mm2) { st->max_area_mm2 = area; st->max_area_layer = i; }
    return m;
}

#define SS_BATCH 8          /* layers per thread per round */


typedef struct {
    ss_raster *r;
    const ss_params *p;
    uint32_t first, n;               /* this round's layers */
    uint8_t *buf[SS_BATCH]; size_t len[SS_BATCH], cap[SS_BATCH];
    double area[SS_BATCH];
    int fail, joined;                /* joined: ran in the main thread (no thread could be made) */
    char err[SS_ERRLEN];
} worker_t;

static void *work(void *arg) {
    worker_t *k = arg;
    for (uint32_t j = 0; j < k->n && !k->fail; j++) {
        const uint8_t *rle; size_t len;
        if (ss_raster_layer(k->r, k->p->layer_mm * (k->first + j + 1), &rle, &len, &k->area[j], k->err)) { k->fail = 1; break; }
        if (len > k->cap[j]) {
            uint8_t *b = realloc(k->buf[j], len);
            if (!b) { snprintf(k->err, SS_ERRLEN, "out of memory"); k->fail = 1; break; }
            k->buf[j] = b; k->cap[j] = len;
        }
        memcpy(k->buf[j], rle, len); k->len[j] = len;
    }
    return NULL;
}

static int slice_layers(const ss_mesh *m, const ss_params *p, uint32_t nl, wr_t *w, double *vol, ss_stats *st, acc_t *acc, char *err) {
    int T = p->threads < 1 ? 1 : p->threads > SS_MAX_THREADS ? SS_MAX_THREADS : p->threads;
    if ((uint32_t)T > (nl + SS_BATCH - 1) / SS_BATCH) T = (int)((nl + SS_BATCH - 1) / SS_BATCH);
    if (T <= 1) {
        ss_raster *r = ss_raster_new(m, p, err);
        if (!r) return -1;
        ss_raster_bottom_comp(r, p->bottom_xy_comp_mm);
        ss_raster_hole_comp(r, p->hole_comp_mm, p->hole_comp_max_d_mm);
        for (uint32_t i = 0; i < nl && !w->bad; i++) {
            const uint8_t *rle; size_t len; double area;
            if (ss_raster_layer(r, p->layer_mm * (i + 1), &rle, &len, &area, err)) { ss_raster_free(r); return -1; }
            ss_motion mo = account(p, i, area, vol, st, acc);
            write_layer(w, p, i, rle, len, &mo);
            if (p->progress && (i % 100 == 0 || i + 1 == nl)) fprintf(stderr, "progress: layer %u/%u\n", i + 1, nl);
        }
        ss_raster_free(r);
        return 0;
    }
    /* rounds of T batches: thread t makes layers [base + t*B, base + (t+1)*B) with its own
     * rasterizer (z only increases for each), the main thread writes them in order */
    worker_t *k = calloc((size_t)T, sizeof *k);
    pthread_t *th = calloc((size_t)T, sizeof *th);
    int rc = -1;
    if (!k || !th) { snprintf(err, SS_ERRLEN, "out of memory"); goto done; }
    for (int t = 0; t < T; t++) {
        k[t].p = p;
        if (!(k[t].r = ss_raster_new(m, p, err))) goto done;
        ss_raster_bottom_comp(k[t].r, p->bottom_xy_comp_mm);
        ss_raster_hole_comp(k[t].r, p->hole_comp_mm, p->hole_comp_max_d_mm);
    }
    uint32_t next_progress = 0;
    for (uint32_t base = 0; base < nl && !w->bad; base += (uint32_t)T * SS_BATCH) {
        for (int t = 0; t < T; t++) {
            uint32_t first = base + (uint32_t)t * SS_BATCH;
            k[t].first = first;
            k[t].n = first >= nl ? 0 : (nl - first < SS_BATCH ? nl - first : SS_BATCH);
            k[t].joined = 0;
            if (k[t].n == 0) continue;
            if (pthread_create(&th[t], NULL, work, &k[t]) != 0) { work(&k[t]); k[t].joined = 1; }   /* same result */
        }
        int fail = 0;
        for (int t = 0; t < T; t++) {
            if (k[t].n == 0) continue;
            if (!k[t].joined && pthread_join(th[t], NULL) != 0 && !fail) { snprintf(err, SS_ERRLEN, "thread join failed"); fail = 1; }
            if (k[t].fail && !fail) { snprintf(err, SS_ERRLEN, "%s", k[t].err); fail = 1; }
        }
        if (fail) goto done;
        for (int t = 0; t < T && !w->bad; t++)
            for (uint32_t j = 0; j < k[t].n; j++) {
                uint32_t i = k[t].first + j;
                ss_motion mo = account(p, i, k[t].area[j], vol, st, acc);
                write_layer(w, p, i, k[t].buf[j], k[t].len[j], &mo);
                if (p->progress && (i >= next_progress || i + 1 == nl)) {
                    fprintf(stderr, "progress: layer %u/%u\n", i + 1, nl);
                    next_progress = (i / 100 + 1) * 100;
                }
            }
    }
    rc = 0;
done:
    if (k) for (int t = 0; t < T; t++) {
        ss_raster_free(k[t].r);
        for (int j = 0; j < SS_BATCH; j++) free(k[t].buf[j]);
    }
    free(k); free(th);
    return rc;
}

int ss_slice_goo(const ss_mesh *m, const ss_params *p, const char *path, ss_stats *st, char *err) {
    struct timeval t0, t1; gettimeofday(&t0, NULL);
    memset(st, 0, sizeof *st);
    if (p->layer_mm <= 0) { snprintf(err, SS_ERRLEN, "layer height must be > 0"); return -1; }
    if (m->min[0] < 0 || m->min[1] < 0 || m->max[0] > p->size_x || m->max[1] > p->size_y || m->max[2] > p->size_z) {
        snprintf(err, SS_ERRLEN, "model (%.2f..%.2f, %.2f..%.2f, z %.2f..%.2f mm) is not inside the platform %.2f x %.2f x %.2f mm",
                 m->min[0], m->max[0], m->min[1], m->max[1], m->min[2], m->max[2], p->size_x, p->size_y, p->size_z);
        return -1;
    }
    if (m->min[2] < -1e-6) { snprintf(err, SS_ERRLEN, "model goes below the plate (z min %.3f mm)", m->min[2]); return -1; }
    uint32_t nl = (uint32_t)(m->max[2] / p->layer_mm + 1 - 1e-9);
    if (nl == 0) nl = 1;

    char tmp[4096];
    if (snprintf(tmp, sizeof tmp, "%s.tmp", path) >= (int)sizeof tmp) { snprintf(err, SS_ERRLEN, "path too long"); return -1; }
    FILE *f = fopen(tmp, "wb");
    if (!f) { snprintf(err, SS_ERRLEN, "%.200s: %s", tmp, strerror(errno)); return -1; }
    wr_t w = {f, 0};

    /* estimated print time: exposure + waits + motion per layer */
    double ptime = 0;
    for (uint32_t i = 0; i < nl; i++)
        ptime += layer_exposure(p, i) + p->light_off_s + motion_time((int)i < p->bottom_layers ? &p->bottom : &p->normal);

    /* ---- header ---- */
    char created[32];
    if (p->created[0]) snprintf(created, sizeof created, "%s", p->created);
    else { time_t now = time(NULL); struct tm tmv; gmtime_r(&now, &tmv); strftime(created, sizeof created, "%Y-%m-%dT%H:%M:%SZ", &tmv); }
    w_bytes(&w, "V3.0", 4);
    w_bytes(&w, GOO_MAGIC, 8);
    w_str(&w, "stl2goo", 32);
    w_str(&w, SS_VERSION, 24);
    w_str(&w, created, 24);
    w_str(&w, p->printer_name, 32);
    w_str(&w, p->printer_type, 32);
    w_str(&w, p->profile_name, 32);
    w_u16(&w, (unsigned)p->aa_level); w_u16(&w, (unsigned)p->grey_level); w_u16(&w, (unsigned)p->blur_level);
    write_preview(&w, m, GOO_SMALL);
    write_preview(&w, m, GOO_BIG);
    w_u32(&w, nl);
    w_u16(&w, (unsigned)p->res_x); w_u16(&w, (unsigned)p->res_y);
    w_u8(&w, (unsigned)p->mirror_x); w_u8(&w, (unsigned)p->mirror_y);
    w_f32(&w, p->size_x); w_f32(&w, p->size_y); w_f32(&w, p->size_z);
    w_f32(&w, p->layer_mm); w_f32(&w, p->exposure_s);
    w_u8(&w, (unsigned)p->exposure_delay_mode);
    w_f32(&w, p->light_off_s);
    w_f32(&w, p->bottom.before_lift_s); w_f32(&w, p->bottom.after_lift_s); w_f32(&w, p->bottom.after_retract_s);
    w_f32(&w, p->normal.before_lift_s); w_f32(&w, p->normal.after_lift_s); w_f32(&w, p->normal.after_retract_s);
    w_f32(&w, p->bottom_exposure_s);
    w_u32(&w, (uint32_t)p->bottom_layers);
    w_f32(&w, p->bottom.lift_mm); w_f32(&w, p->bottom.lift_speed); w_f32(&w, p->normal.lift_mm); w_f32(&w, p->normal.lift_speed);
    w_f32(&w, p->bottom.retract_mm); w_f32(&w, p->bottom.retract_speed); w_f32(&w, p->normal.retract_mm); w_f32(&w, p->normal.retract_speed);
    w_f32(&w, p->bottom.lift2_mm); w_f32(&w, p->bottom.lift2_speed); w_f32(&w, p->normal.lift2_mm); w_f32(&w, p->normal.lift2_speed);
    w_f32(&w, p->bottom.retract2_mm); w_f32(&w, p->bottom.retract2_speed); w_f32(&w, p->normal.retract2_mm); w_f32(&w, p->normal.retract2_speed);
    w_u16(&w, (unsigned)p->bottom_pwm); w_u16(&w, (unsigned)p->pwm);
    w_u8(&w, 0);                                   /* advance mode */
    long time_off = ftell(f);
    w_u32(&w, (uint32_t)(ptime + 0.5));
    long vol_off = ftell(f);
    if (time_off < 0 || vol_off < 0) w.bad = 1;      /* the patches below need both places */
    w_f32(&w, 0); w_f32(&w, 0); w_f32(&w, 0);      /* volume, weight, price: patched below */
    w_str(&w, p->currency, 8);
    w_u32(&w, GOO_HEADER_SIZE);
    w_u8(&w, 1);                                   /* grayscale level */
    w_u16(&w, (unsigned)p->transition_layers);
    if (!w.bad && ftell(f) != (long)GOO_HEADER_SIZE) {
        long hs = ftell(f); fclose(f); remove(tmp);
        snprintf(err, SS_ERRLEN, "internal: header is %ld bytes, expected %u", hs, GOO_HEADER_SIZE);
        return -1;
    }

    /* ---- layers ---- */
    double vol = 0;
    acc_t acc = { 0, 0 };
    if (slice_layers(m, p, nl, &w, &vol, st, &acc, err)) { fclose(f); remove(tmp); return -1; }
    /* the time as written per layer (adaptive lift changes it; without it the same as estimated above) */
    if (p->adapt.on) {
        ptime = acc.ptime;
        if (!w.bad && fseek(f, time_off, SEEK_SET) == 0) w_u32(&w, (uint32_t)(ptime + 0.5)); else w.bad = 1;
        if (fseek(f, 0, SEEK_END) != 0) w.bad = 1;
    }
    w_bytes(&w, GOO_TRAILER, sizeof GOO_TRAILER);

    /* patch volume, weight, price */
    double ml = vol / 1000.0;
    if (!w.bad && fseek(f, vol_off, SEEK_SET) == 0) {
        w_f32(&w, p->volume_in_mm3 ? vol : ml);
        w_f32(&w, ml * p->density_g_ml);
        w_f32(&w, ml / 1000.0 * p->price_per_l);
    } else w.bad = 1;
    if (fseek(f, 0, SEEK_END) != 0) w.bad = 1;
    long size = ftell(f);
    if (fclose(f) != 0) w.bad = 1;
    if (w.bad) { remove(tmp); snprintf(err, SS_ERRLEN, "%.200s: write failed", tmp); return -1; }
    if (rename(tmp, path) != 0) { remove(tmp); snprintf(err, SS_ERRLEN, "rename to %s: %s", path, strerror(errno)); return -1; }

    gettimeofday(&t1, NULL);
    st->layers = nl; st->volume_mm3 = vol; st->print_time_s = ptime; st->file_bytes = (uint64_t)size;
    st->seconds = (double)(t1.tv_sec - t0.tv_sec) + (t1.tv_usec - t0.tv_usec) / 1e6;
    return 0;
}

/* ---- reader ---- */
static uint32_t be32(const uint8_t *b) { return (uint32_t)b[0] << 24 | (uint32_t)b[1] << 16 | (uint32_t)b[2] << 8 | b[3]; }
static uint16_t be16(const uint8_t *b) { return (uint16_t)(b[0] << 8 | b[1]); }

int ss_goo_open(ss_goo *g, const char *path, char *err) {
    memset(g, 0, sizeof *g);
    FILE *f = fopen(path, "rb");
    if (!f) { snprintf(err, SS_ERRLEN, "%s: %s", path, strerror(errno)); return -1; }
    fseek(f, 0, SEEK_END); long sz = ftell(f); fseek(f, 0, SEEK_SET);
    if (sz < (long)GOO_HEADER_SIZE) { fclose(f); snprintf(err, SS_ERRLEN, "%s: too small for GOO", path); return -1; }
    g->data = malloc((size_t)sz);
    if (!g->data || fread(g->data, 1, (size_t)sz, f) != (size_t)sz) { fclose(f); free(g->data); g->data = NULL; snprintf(err, SS_ERRLEN, "%s: read failed", path); return -1; }
    fclose(f);
    g->size = (size_t)sz;
    if (memcmp(g->data, "V3.0", 4) || memcmp(g->data + 4, GOO_MAGIC, 8)) { ss_goo_close(g); snprintf(err, SS_ERRLEN, "%s: not GOO V3.0", path); return -1; }
    g->layers = be32(g->data + 195310);
    g->res_x = be16(g->data + 195314); g->res_y = be16(g->data + 195316);
    g->layer_off = be32(g->data + 195470);
    return 0;
}

void ss_goo_close(ss_goo *g) { free(g->data); memset(g, 0, sizeof *g); }

int ss_goo_layer(const ss_goo *g, uint32_t idx, uint8_t *img, float *z, char *err) {
    size_t pos = g->layer_off, npx = (size_t)g->res_x * g->res_y;
    for (uint32_t i = 0; i <= idx; i++) {
        if (pos + 72 > g->size) { snprintf(err, SS_ERRLEN, "layer %u: truncated", i); return -1; }
        if (i == idx && z) { uint32_t u = be32(g->data + pos + 6); memcpy(z, &u, 4); }
        pos += 2 + 4 * 15 + 2 + 2;
        uint32_t n = be32(g->data + pos); pos += 4;
        if (pos + n + 2 > g->size || n < 2) { snprintf(err, SS_ERRLEN, "layer %u: bad size", i); return -1; }
        if (i == idx) {
            const uint8_t *b = g->data + pos;
            if (b[0] != 0x55) { snprintf(err, SS_ERRLEN, "layer %u: no 0x55", i); return -1; }
            size_t q = 1, end = n - 1, px = 0; int prev = 0; unsigned sum = 0;
            for (size_t k = 1; k < end; k++) sum += b[k];
            if (((~sum) & 0xFF) != b[end]) { snprintf(err, SS_ERRLEN, "layer %u: checksum", i); return -1; }
            while (q < end) {
                uint8_t b0 = b[q++]; int t = b0 >> 6, val; size_t len;
                if (t == 2) {
                    int sub = (b0 >> 4) & 3, d = b0 & 15;
                    val = (sub & 2) ? prev - d : prev + d;
                    len = (sub & 1) ? b[q++] : 1;
                } else {
                    val = t == 0 ? 0 : t == 3 ? 255 : b[q++];
                    int ls = (b0 >> 4) & 3; size_t hi = 0;
                    for (int k = 0; k < ls; k++) hi = hi << 8 | b[q++];
                    len = hi << 4 | (b0 & 15);
                }
                if (px + len > npx) { snprintf(err, SS_ERRLEN, "layer %u: too many pixels", i); return -1; }
                memset(img + px, val, len); px += len; prev = val;
            }
            if (px != npx) { snprintf(err, SS_ERRLEN, "layer %u: %zu pixels, expected %zu", i, px, npx); return -1; }
            return 0;
        }
        pos += n + 2;
    }
    snprintf(err, SS_ERRLEN, "layer %u out of range", idx);
    return -1;
}
