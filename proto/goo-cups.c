/* Prototype (not the engine): decode a GOO, downsample to a coarse voxel grid, and find
 * suction cups / enclosed resin per layer for bottom-up printing.
 *
 * At printed layer n (the one against the FEP), an air region of that layer
 * that is not connected to the outside within the layer is a "hole". Follow
 * the air through already printed layers (z <= n) in 3D. If it reaches the
 * outside, the hole is vented. If not, the cavity is sealed toward the plate
 * and open only toward the FEP: a suction cup with the hole's area.
 * Air components with no cell in the current layer and no way out are
 * "enclosed" (trapped resin) once printing is done.
 */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>

static uint8_t *buf; static size_t blen, pos;
static uint32_t be32(size_t p){return (uint32_t)buf[p]<<24|buf[p+1]<<16|buf[p+2]<<8|buf[p+3];}
static uint16_t be16(size_t p){return (uint16_t)(buf[p]<<8|buf[p+1]);}

#define CX 8   /* pixels per cell in x */
#define CY 8   /* pixels per cell in y */
#define CZ 4   /* layers per cell in z */

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: %s file.goo\n", argv[0]); return 1; }
    FILE *f = fopen(argv[1], "rb"); if (!f) { perror(argv[1]); return 1; }
    fseek(f, 0, SEEK_END); blen = (size_t)ftell(f); fseek(f, 0, SEEK_SET);
    buf = malloc(blen); if (!buf || fread(buf, 1, blen, f) != blen) { perror("read"); return 1; } fclose(f);
    /* header offsets from the decoded layout */
    size_t p = 4+8+32+24+24+32+32+32+6 + 116*116*2+2 + 290*290*2+2;
    uint32_t nl = be32(p); uint16_t W = be16(p+4), H = be16(p+6);
    if (blen < p + 167 || memcmp(buf, "V3.0", 4)) { fprintf(stderr, "not a GOO V3.0 file\n"); return 1; }
    float layer_mm; { uint32_t u = be32(p+4+2+2+1+1+12); memcpy(&layer_mm, &u, 4); }
    /* layer content offset: find it via known header end = total header size */
    size_t off = be32(p + 160); /* layer_content_offset field */
    int gw = (W + CX - 1) / CX, gh = (H + CY - 1) / CY, gd = (int)((nl + CZ - 1) / CZ);
    uint32_t *cnt = calloc((size_t)gw * gh, sizeof *cnt);
    uint8_t *grid = calloc((size_t)gw * gh * gd, 1);
    if (!cnt || !grid) { fprintf(stderr, "oom\n"); return 1; }
    pos = off;
    int minx = gw, maxx = -1, miny = gh, maxy = -1;
    for (uint32_t L = 0; L < nl; L++) {
        pos += 2 + 4*15 + 2 + 2;
        uint32_t size = be32(pos); pos += 4;
        size_t q = pos + 1, end = pos + size - 1; /* skip 0x55, checksum */
        uint64_t px = 0; int prev = 0;
        while (q < end) {
            uint8_t b0 = buf[q++]; int t = b0 >> 6; int val; uint64_t len;
            if (t == 2) { int sub = (b0 >> 4) & 3, d = b0 & 15; val = (sub & 2) ? prev - d : prev + d; len = (sub & 1) ? buf[q++] : 1; }
            else { val = t == 0 ? 0 : t == 3 ? 255 : buf[q++]; int ls = (b0 >> 4) & 3; uint64_t hi = 0;
                   for (int k = 0; k < ls; k++) hi = hi << 8 | buf[q++]; len = hi << 4 | (b0 & 15); }
            if (val >= 128) { /* count lit pixels per cell */
                uint64_t s = px, e = px + len;
                while (s < e) { uint32_t row = (uint32_t)(s / W), col = (uint32_t)(s % W);
                    uint64_t rowend = (uint64_t)(row + 1) * W; uint64_t stop = e < rowend ? e : rowend;
                    uint32_t c0 = col, c1 = (uint32_t)(stop - (uint64_t)row * W); /* [c0,c1) */
                    for (uint32_t c = c0; c < c1; ) { uint32_t cell = c / CX, cend = (cell + 1) * CX; if (cend > c1) cend = c1;
                        cnt[(size_t)(row / CY) * gw + cell] += cend - c; c = cend; }
                    s = stop; }
            }
            px += len; prev = val;
        }
        pos += size + 2;
        if (L % CZ == CZ - 1 || L == nl - 1) {
            int z = (int)(L / CZ);
            for (int y = 0; y < gh; y++) for (int x = 0; x < gw; x++) {
                uint32_t c = cnt[(size_t)y * gw + x];
                if (c * 2 > (uint32_t)(CX * CY * CZ)) { grid[((size_t)z * gh + y) * gw + x] = 1;
                    if (x < minx) minx = x; if (x > maxx) maxx = x; if (y < miny) miny = y; if (y > maxy) maxy = y; }
            }
            memset(cnt, 0, (size_t)gw * gh * sizeof *cnt);
        }
    }
    /* crop with 1 cell of air margin */
    int x0 = minx - 1, y0 = miny - 1, cw = maxx - minx + 3, ch = maxy - miny + 3;
    fprintf(stderr, "grid %dx%dx%d cells (cell %.3f x %.3f x %.3f mm)\n", cw, ch, gd, CX*0.019, CY*0.024, CZ*layer_mm);
    size_t plane = (size_t)cw * ch, N = plane * gd;
    uint8_t *g = calloc(N, 1); int32_t *lab = malloc(N * sizeof *lab); int32_t *stack = malloc(N * sizeof *stack);
    if (!g || !lab || !stack) { fprintf(stderr, "oom\n"); return 1; }
    for (int z = 0; z < gd; z++) for (int y = 0; y < ch; y++) for (int x = 0; x < cw; x++) {
        int sx = x + x0, sy = y + y0;
        g[(size_t)z*plane + (size_t)y*cw + x] = (sx >= 0 && sx < gw && sy >= 0 && sy < gh) ? grid[((size_t)z*gh+sy)*gw+sx] : 0;
    }
    double cell_mm2 = CX*0.019 * CY*0.024;
    /* per layer n: flood air from the outside in 3D within z<=n; holes of layer n not reached are cups.
       Incremental: vented[] grows as n grows (a cell vented with z<=n stays vented). */
    uint8_t *vent = calloc(N, 1);
    double max_cup = 0; int max_cup_z = -1; int cup_layers = 0; int first_cup = -1, last_cup = -1;
    for (int n = 0; n < gd; n++) {
        /* seed: outside margin cells of layer n, plus air neighbours of already vented cells in layer n-1 */
        int sp = 0;
        for (int y = 0; y < ch; y++) for (int x = 0; x < cw; x++) {
            size_t i = (size_t)n*plane + (size_t)y*cw + x;
            if (g[i] || vent[i]) continue;
            int edge = (x == 0 || y == 0 || x == cw-1 || y == ch-1);
            int below = n > 0 && vent[i - plane];
            if (edge || below) { vent[i] = 1; stack[sp++] = (int32_t)i; }
        }
        /* also: anything newly vented in layer n can vent air in lower layers that was not vented yet */
        while (sp) {
            size_t i = (size_t)stack[--sp]; int z = (int)(i / plane), r = (int)(i % plane), y = r / cw, x = r % cw;
            const int dx[6] = {1,-1,0,0,0,0}, dy[6] = {0,0,1,-1,0,0}, dz[6] = {0,0,0,0,1,-1};
            for (int k = 0; k < 6; k++) { int X = x+dx[k], Y = y+dy[k], Z = z+dz[k];
                if (X < 0 || Y < 0 || X >= cw || Y >= ch || Z < 0 || Z > n) continue;
                size_t j = (size_t)Z*plane + (size_t)Y*cw + X; if (g[j] || vent[j]) continue;
                vent[j] = 1; stack[sp++] = (int32_t)j; }
        }
        double cup = 0;
        for (size_t r = 0; r < plane; r++) { size_t i = (size_t)n*plane + r; if (!g[i] && !vent[i]) cup += cell_mm2; }
        if (cup > 0) { cup_layers++; if (first_cup < 0) first_cup = n; last_cup = n; }
        if (cup > max_cup) { max_cup = cup; max_cup_z = n; }
        if (n % 25 == 0 || (cup > 0 && n % 5 == 0)) {
            double solid = 0; for (size_t r = 0; r < plane; r++) solid += g[(size_t)n*plane + r] ? cell_mm2 : 0;
            printf("z=%6.2f mm  solid=%7.1f mm2  unvented air at FEP=%7.1f mm2\n", (n+1)*CZ*layer_mm, solid, cup);
        }
    }
    printf("cup (unvented open-to-FEP air) in %d coarse layers, z %.2f..%.2f mm; max %.1f mm2 at z=%.2f mm\n",
           cup_layers, first_cup < 0 ? 0 : (first_cup+1)*CZ*layer_mm, last_cup < 0 ? 0 : (last_cup+1)*CZ*layer_mm,
           max_cup, (max_cup_z+1)*CZ*layer_mm);
    /* islands: solid components of layer n (2D, 8-connected) with no solid directly below in layer n-1 */
    { int islands = 0; double island_area = 0; memset(lab, 0, N * sizeof *lab);
      for (int n = 1; n < gd; n++) for (size_t r = 0; r < plane; r++) { size_t i = (size_t)n*plane + r; if (!g[i] || lab[i]) continue;
        int sp2 = 0, touches = 0; double a = 0; lab[i] = 1; stack[sp2++] = (int32_t)i;
        while (sp2) { size_t j = (size_t)stack[--sp2]; int rr = (int)(j % plane), y = rr / cw, x = rr % cw; a += cell_mm2; if (g[j - plane]) touches = 1;
          for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) { int X = x+dx, Y = y+dy; if (X < 0 || Y < 0 || X >= cw || Y >= ch) continue;
            size_t k = (size_t)n*plane + (size_t)Y*cw + X; if (g[k] && !lab[k]) { lab[k] = 1; stack[sp2++] = (int32_t)k; } } }
        if (!touches) { islands++; island_area += a; printf("island at z=%.2f mm, %.2f mm2\n", (n+1)*CZ*layer_mm, a); } }
      printf("islands: %d (total %.2f mm2)\n", islands, island_area); }
    /* after printing: enclosed air = air not vented at the end, with top open (z=gd is the vat) */
    double trapped = 0; for (size_t i = 0; i < N; i++) if (!g[i] && !vent[i]) trapped += cell_mm2 * CZ * layer_mm;
    printf("air never connected to the outside by the end (trapped resin, incl. what drains through the last layer): %.1f mm3\n", trapped);
    /* internal air volume: air not reachable from the outside margin in full 3D (ignores print order) */
    memset(lab, 0, N * sizeof *lab); int sp = 0; double inside = 0;
    for (size_t i = 0; i < N; i++) { int z = (int)(i / plane), r = (int)(i % plane), y = r / cw, x = r % cw;
        if (!g[i] && (x == 0 || y == 0 || x == cw-1 || y == ch-1 || z == gd-1)) { lab[i] = 1; stack[sp++] = (int32_t)i; } }
    while (sp) { size_t i = (size_t)stack[--sp]; int z = (int)(i / plane), r = (int)(i % plane), y = r / cw, x = r % cw;
        const int dx[6] = {1,-1,0,0,0,0}, dy[6] = {0,0,1,-1,0,0}, dz[6] = {0,0,0,0,1,-1};
        for (int k = 0; k < 6; k++) { int X = x+dx[k], Y = y+dy[k], Z = z+dz[k];
            if (X < 0 || Y < 0 || X >= cw || Y >= ch || Z < 0 || Z >= gd) continue;
            size_t j = (size_t)Z*plane + (size_t)Y*cw + X; if (g[j] || lab[j]) continue; lab[j] = 1; stack[sp++] = (int32_t)j; } }
    for (size_t i = 0; i < N; i++) if (!g[i] && !lab[i]) inside += cell_mm2 * CZ * layer_mm;
    printf("fully enclosed air (no opening at all, at this resolution): %.1f mm3\n", inside);
    return 0;
}
