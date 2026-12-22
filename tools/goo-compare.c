/* goo-compare: compare the layer images of two GOO files (dev tool).
 * usage: goo-compare a.goo b.goo [step]   (compares every step-th layer)
 * It finds the best integer shift of b onto a (from the bounding boxes of
 * the first compared layer, tried in all 4 flips), then reports per-layer
 * IoU of lit pixels (>= 128) and the mean absolute grey difference on
 * pixels lit in either file. Exit 0. */
#include "../src/stlslice.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { int r0, r1, c0, c1; } bbox_t;
static bbox_t bbox(const uint8_t *img, int W, int H) {
    bbox_t b = {H, -1, W, -1};
    for (int r = 0; r < H; r++) { const uint8_t *row = img + (size_t)r * W;
        for (int c = 0; c < W; c++) if (row[c] >= 128) { if (r < b.r0) b.r0 = r; if (r > b.r1) b.r1 = r; if (c < b.c0) b.c0 = c; if (c > b.c1) b.c1 = c; } }
    return b;
}

static void cmp(const uint8_t *a, const uint8_t *b, int W, int H, int fr, int fc, int dr, int dc,
                double *iou, double *mad, long *only_a, long *only_b) {
    long inter = 0, uni = 0, n = 0, oa = 0, ob = 0; double sad = 0;
    for (int r = 0; r < H; r++) for (int c = 0; c < W; c++) {
        int rb = fr ? H - 1 - r : r, cb = fc ? W - 1 - c : c;
        rb += dr; cb += dc;
        int vb = (rb >= 0 && rb < H && cb >= 0 && cb < W) ? b[(size_t)rb * W + cb] : 0;
        int va = a[(size_t)r * W + c];
        int la = va >= 128, lb = vb >= 128;
        if (la && lb) inter++;
        if (la || lb) uni++;
        if (la && !lb) oa++;
        if (lb && !la) ob++;
        if (va || vb) { n++; sad += abs(va - vb); }
    }
    *iou = uni ? (double)inter / uni : 1; *mad = n ? sad / n : 0; *only_a = oa; *only_b = ob;
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: %s a.goo b.goo [step]\n", argv[0]); return 2; }
    int step = argc > 3 ? atoi(argv[3]) : 100; if (step < 1) step = 1;
    char err[SS_ERRLEN]; ss_goo A, B;
    if (ss_goo_open(&A, argv[1], err) || ss_goo_open(&B, argv[2], err)) { fprintf(stderr, "%s\n", err); return 1; }
    if (A.res_x != B.res_x || A.res_y != B.res_y) { fprintf(stderr, "resolution differs\n"); return 1; }
    int W = A.res_x, H = A.res_y; size_t N = (size_t)W * H;
    uint8_t *a = malloc(N), *b = malloc(N);
    if (!a || !b) { fprintf(stderr, "oom\n"); return 1; }
    printf("layers: %u vs %u\n", A.layers, B.layers);
    uint32_t nl = A.layers < B.layers ? A.layers : B.layers;
    int fr = 0, fc = 0, dr = 0, dc = 0; int have = 0;
    double sum_iou = 0; int cnt = 0;
    for (uint32_t i = 0; i < nl; i += (uint32_t)step) {
        float za, zb;
        if (ss_goo_layer(&A, i, a, &za, err) || ss_goo_layer(&B, i, b, &zb, err)) { fprintf(stderr, "%s\n", err); return 1; }
        if (!have) {
            bbox_t ba = bbox(a, W, H), bb = bbox(b, W, H);
            if (ba.r1 < 0 || bb.r1 < 0) continue;
            double best = -1;
            for (int f = 0; f < 4; f++) {
                int tfr = f & 1, tfc = f >> 1;
                /* where does b's bbox land after flipping, then shift to a's bbox */
                int br0 = tfr ? H - 1 - bb.r1 : bb.r0, bc0 = tfc ? W - 1 - bb.c1 : bb.c0;
                int tdr = tfr ? -(ba.r0 - br0) : (bb.r0 - ba.r0), tdc = tfc ? -(ba.c0 - bc0) : (bb.c0 - ba.c0);
                double iou, mad; long oa, ob;
                cmp(a, b, W, H, tfr, tfc, tdr, tdc, &iou, &mad, &oa, &ob);
                printf("  try flip rows=%d cols=%d shift (%d,%d): IoU %.4f\n", tfr, tfc, tdr, tdc, iou);
                if (iou > best) { best = iou; fr = tfr; fc = tfc; dr = tdr; dc = tdc; }
            }
            /* refine shift +-3 px */
            int bdr = dr, bdc = dc;
            for (int y = -3; y <= 3; y++) for (int x = -3; x <= 3; x++) {
                double iou, mad; long oa, ob;
                cmp(a, b, W, H, fr, fc, dr + y, dc + x, &iou, &mad, &oa, &ob);
                if (iou > best) { best = iou; bdr = dr + y; bdc = dc + x; }
            }
            dr = bdr; dc = bdc; have = 1;
            printf("alignment: flip rows=%d cols=%d shift rows %d cols %d\n", fr, fc, dr, dc);
        }
        double iou, mad; long oa, ob;
        cmp(a, b, W, H, fr, fc, dr, dc, &iou, &mad, &oa, &ob);
        printf("L%-5u z %.3f/%.3f  IoU %.4f  grey MAD %.1f  only-a %ld  only-b %ld\n", i, za, zb, iou, mad, oa, ob);
        sum_iou += iou; cnt++;
    }
    if (cnt) printf("mean IoU %.4f over %d layers\n", sum_iou / cnt, cnt);
    free(a); free(b); ss_goo_close(&A); ss_goo_close(&B);
    return 0;
}
