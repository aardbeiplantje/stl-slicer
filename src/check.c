/* Mesh check and repair (PLAN.md §5.1).
 *
 * The rasterizer takes the non-zero winding of all triangles, so a mesh
 * prints as intended only when every shell faces outward (a cavity shell
 * inward) and has no gaps. This pass:
 *   - scales (unit fix) and welds vertices on a weld_mm grid (positions are
 *     kept: a weld only makes ids for the topology);
 *   - drops triangles with two equal corners, exact duplicates, and pairs of
 *     the same triangle facing both ways where the edges stay closed without
 *     them (zero-thickness inner walls; on a surface one copy stays);
 *   - counts edges by use: 1 = open (a gap), 2 = closed, more = non-manifold;
 *   - splits the triangles into shells (connected through edges) and makes
 *     the faces of each shell agree through its closed edges (the side with
 *     more faces wins);
 *   - closes open loops no longer than close_mm (and at most
 *     close_max_edges edges) with a fan from their centroid; longer gaps are
 *     reported, never invented over;
 *   - turns each tree of nested shells to face out at its root, keeping
 *     how each child faces relative to its parent (a cavity or a nested
 *     solid); a shell only partly inside another is a root of its own, so an
 *     inside-out solid that overlaps another is fixed too.
 * Fixed orders (sorts with index tie-breaks), so the result is deterministic.
 * Original triangles keep their own vertex positions (a flip only reorders
 * them); fans use the welded positions. */
#include "stlslice.h"
#include "internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

void ss_check_opts_default(ss_check_opts *o) {
    o->scale = 1;
    o->weld_mm = 0.001;
    o->close_mm = 2.0;
    o->close_max_edges = 64;
}

typedef struct { int64_t q[3]; uint32_t i; } vrec;
static int cmp_vrec(const void *a, const void *b) {
    const vrec *x = a, *y = b;
    for (int k = 0; k < 3; k++) if (x->q[k] != y->q[k]) return x->q[k] < y->q[k] ? -1 : 1;
    return (x->i > y->i) - (x->i < y->i);
}
typedef struct { double v; uint32_t k; } ord_rec;            /* a shell by size: larger first, then by index */
static int cmp_ord(const void *a, const void *b) {
    const ord_rec *x = a, *y = b;
    if (x->v != y->v) return x->v > y->v ? -1 : 1;
    return (x->k > y->k) - (x->k < y->k);
}
typedef struct { uint32_t k[3]; uint32_t t; } trec;          /* sorted corner ids */
static int cmp_trec(const void *a, const void *b) {
    const trec *x = a, *y = b;
    for (int j = 0; j < 3; j++) if (x->k[j] != y->k[j]) return x->k[j] < y->k[j] ? -1 : 1;
    return (x->t > y->t) - (x->t < y->t);
}
typedef struct { uint32_t lo, hi, t; uint8_t fwd, j; } erec;  /* fwd: the triangle runs lo -> hi; j: its edge number */
static int cmp_erec(const void *a, const void *b) {
    const erec *x = a, *y = b;
    if (x->lo != y->lo) return x->lo < y->lo ? -1 : 1;
    if (x->hi != y->hi) return x->hi < y->hi ? -1 : 1;
    if (x->t != y->t) return x->t < y->t ? -1 : 1;
    return (x->j > y->j) - (x->j < y->j);
}

static uint32_t uf_find(uint32_t *p, uint32_t x) { while (p[x] != x) { p[x] = p[p[x]]; x = p[x]; } return x; }
static void uf_join(uint32_t *p, uint32_t a, uint32_t b) {
    a = uf_find(p, a); b = uf_find(p, b);
    if (a == b) return;
    if (a < b) p[b] = a; else p[a] = b;                        /* the smaller index is the root: a fixed order */
}

static int push_v(double **v, size_t *n, size_t *cap, const double *a, const double *b, const double *c) {
    if (*n == *cap) {
        size_t nc = *cap ? *cap * 2 : 1024;
        double *nv = realloc(*v, nc * 9 * sizeof *nv);
        if (!nv) return -1;
        *v = nv; *cap = nc;
    }
    memcpy(*v + *n * 9, a, 3 * sizeof *a); memcpy(*v + *n * 9 + 3, b, 3 * sizeof *b); memcpy(*v + *n * 9 + 6, c, 3 * sizeof *c);
    (*n)++;
    return 0;
}

int ss_mesh_check(const ss_mesh *in, const ss_check_opts *o, ss_mesh *out, ss_check_info *info, char *err) {
    memset(info, 0, sizeof *info);
    size_t n = in->ntri;
    info->tris_in = n;
    /* about 450 bytes per triangle here: past SS_CHECK_MAX_TRIS it would leave the memory budget (AGENTS.md rule 4) */
    if (n > SS_CHECK_MAX_TRIS) { snprintf(err, SS_ERRLEN, "too many triangles for the mesh check (%zu, at most %d): reduce the mesh", n, SS_CHECK_MAX_TRIS); return -1; }
    double s = o->scale > 0 ? o->scale : 1, w = o->weld_mm > 0 ? o->weld_mm : 0.001;
    memset(out, 0, sizeof *out);
    if (n == 0) return 0;                                      /* nothing to check: an empty result */
    for (size_t i = 0; i < n * 9; i++)
        if (fabs(in->v[i] * s) > SS_MAX_COORD_MM) {
            snprintf(err, SS_ERRLEN, "scaled by %g the part reaches %.0f mm, beyond the +-%.0f mm limit", s, fabs(in->v[i] * s), SS_MAX_COORD_MM);
            return -1;
        }
    double *pos = malloc(n * 9 * sizeof *pos);                 /* scaled corners, as given */
    vrec *vr = malloc(n * 3 * sizeof *vr);
    uint32_t *id = malloc(n * 3 * sizeof *id);
    double *vp = malloc(n * 3 * 3 * sizeof *vp);               /* a welded vertex's position: its first corner */
    uint8_t *drop = calloc(n, 1), *flip = calloc(n, 1);
    uint32_t *lead = malloc((n / 2 + 1) * sizeof *lead); size_t nlead = 0;   /* the first of each pair group that cancelled */
    trec *tr = malloc(n * sizeof *tr);
    erec *er = malloc(n * 3 * sizeof *er);
    uint32_t *par = malloc(n * sizeof *par), *shell = malloc(n * sizeof *shell);
    int32_t *rel = malloc(n * sizeof *rel);                    /* orientation relative to the shell's seed: 0/1, -1 = not reached */
    uint32_t *queue = malloc(n * sizeof *queue);
    uint32_t *ebeg = malloc((n * 3 + 1) * sizeof *ebeg);       /* first erec of each edge group, by triangle edge */
    double *outv = NULL; size_t outn = 0, outcap = 0;
    uint8_t *eused = NULL; uint32_t *bnext = NULL, *bhead = NULL, *osh = NULL;
    double *svol = NULL; uint8_t *sflip = NULL;
    int rc = -1;
    if (!pos || !vr || !id || !vp || !drop || !flip || !lead || !tr || !er || !par || !shell || !rel || !queue || !ebeg) goto oom;

    /* scale and weld */
    for (size_t i = 0; i < n * 9; i++) pos[i] = in->v[i] * s;
    for (size_t i = 0; i < n * 3; i++) {
        for (int k = 0; k < 3; k++) vr[i].q[k] = (int64_t)llround(pos[i * 3 + k] / w);
        vr[i].i = (uint32_t)i;
    }
    SS_QSORT(vr, n * 3, sizeof *vr, cmp_vrec);
    uint32_t nv = 0;
    for (size_t i = 0; i < n * 3; i++) {
        if (i == 0 || vr[i].q[0] != vr[i - 1].q[0] || vr[i].q[1] != vr[i - 1].q[1] || vr[i].q[2] != vr[i - 1].q[2]) {
            memcpy(vp + (size_t)nv * 3, pos + (size_t)vr[i].i * 3, 3 * sizeof *vp);
            nv++;
        }
        id[vr[i].i] = nv - 1;
    }
    info->vertices = nv;
    info->welded = n * 3 - nv;

    /* triangles that collapse, duplicates and inner pairs */
    size_t nt = 0;
    for (size_t t = 0; t < n; t++) {
        uint32_t a = id[t * 3], b = id[t * 3 + 1], c = id[t * 3 + 2];
        if (a == b || b == c || a == c) { drop[t] = 1; info->degenerate++; continue; }
        uint32_t k[3] = {a, b, c};
        for (int x = 0; x < 2; x++) for (int y = 0; y < 2 - x; y++) if (k[y] > k[y + 1]) { uint32_t q = k[y]; k[y] = k[y + 1]; k[y + 1] = q; }
        tr[nt].k[0] = k[0]; tr[nt].k[1] = k[1]; tr[nt].k[2] = k[2]; tr[nt].t = (uint32_t)t; nt++;
    }
    SS_QSORT(tr, nt, sizeof *tr, cmp_trec);
    for (size_t i = 0; i < nt;) {
        size_t j = i + 1;
        while (j < nt && tr[j].k[0] == tr[i].k[0] && tr[j].k[1] == tr[i].k[1] && tr[j].k[2] == tr[i].k[2]) j++;
        if (j - i > 1) {
            /* parity of each one's corner order: same cyclic order = same facing */
            int up = 0, down = 0;
            for (size_t q = i; q < j; q++) {
                uint32_t t = tr[q].t, a = id[t * 3], b = id[t * 3 + 1], c = id[t * 3 + 2];
                int even = (a < b) + (b < c) + (c < a) == 2;      /* a rotation of the sorted order */
                if (even) up++; else down++;
            }
            /* keep one per facing that is left after the pairs cancel */
            int keep_up = up > down, keep_down = down > up, kept = 0;
            info->inner_pairs += up < down ? up : down;
            for (size_t q = i; q < j; q++) {
                uint32_t t = tr[q].t, a = id[t * 3], b = id[t * 3 + 1], c = id[t * 3 + 2];
                int even = (a < b) + (b < c) + (c < a) == 2;
                if (((even && keep_up) || (!even && keep_down)) && !kept) { kept = 1; continue; }
                drop[t] = 1;
            }
            info->duplicate += (int)(j - i) - kept - 2 * (up < down ? up : down);
            if (!kept) lead[nlead++] = tr[i].t;
        }
        i = j;
    }

    /* edges. A pair that cancelled (the same triangle facing both ways) is an inner wall only when each of its
     * edges keeps an even number of other uses; where one copy leaves fewer edges open it stays, and the facing pass fixes it */
    size_t ne = 0, ng = 0;
    for (int pass = 0; pass < 2; pass++) {
        ne = 0;
        for (size_t t = 0; t < n; t++) {
            if (drop[t]) continue;
            for (int j = 0; j < 3; j++) {
                uint32_t a = id[t * 3 + j], b = id[t * 3 + (j + 1) % 3];
                er[ne].lo = a < b ? a : b; er[ne].hi = a < b ? b : a; er[ne].fwd = a < b; er[ne].t = (uint32_t)t; er[ne].j = (uint8_t)j; ne++;
            }
        }
        SS_QSORT(er, ne, sizeof *er, cmp_erec);
        if (pass == 1) break;
        int back = 0;
        for (size_t l = 0; l < nlead; l++) {
            uint32_t t = lead[l];
            int odd = 0;
            for (int j = 0; j < 3; j++) {
                uint32_t a = id[t * 3 + j], b = id[t * 3 + (j + 1) % 3], lo = a < b ? a : b, hi = a < b ? b : a;
                size_t L = 0, H = ne;                         /* first erec with key >= (lo, hi) */
                while (L < H) { size_t M = (L + H) / 2; if (er[M].lo < lo || (er[M].lo == lo && er[M].hi < hi)) L = M + 1; else H = M; }
                size_t c = 0;
                while (L + c < ne && er[L + c].lo == lo && er[L + c].hi == hi) c++;
                odd += (int)(c % 2);                     /* an odd count: one copy closes the edge */
            }
            if (odd >= 2) {                              /* one copy leaves fewer edges open than none */
                drop[t] = 0; info->inner_pairs--; info->duplicate++; info->pairs_kept++; back = 1;
            }
        }
        if (!back) break;
    }
    for (size_t i = 0; i < ne;) {
        size_t j = i + 1;
        while (j < ne && er[j].lo == er[i].lo && er[j].hi == er[i].hi) j++;
        ebeg[ng++] = (uint32_t)i;
        size_t u = j - i;
        if (u == 1) info->open_edges++;
        else if (u > 2) info->nonmanifold_edges++;
        i = j;
    }
    ebeg[ng] = (uint32_t)ne;

    /* shells */
    for (size_t t = 0; t < n; t++) par[t] = (uint32_t)t;
    for (size_t g = 0; g < ng; g++)
        for (uint32_t q = ebeg[g] + 1; q < ebeg[g + 1]; q++) uf_join(par, er[ebeg[g]].t, er[q].t);
    uint32_t nsh = 0;
    for (size_t t = 0; t < n; t++) {
        if (drop[t]) { shell[t] = UINT32_MAX; continue; }
        uint32_t r = uf_find(par, (uint32_t)t);
        if (r == t) shell[t] = nsh++; else shell[t] = shell[r];
    }
    info->shells = (int)nsh;

    /* faces of a shell agree through its closed edges (breadth first from its first triangle) */
    {
        /* per triangle, its 3 edge groups: from the sorted list back */
        uint32_t *tg = malloc(n * 3 * sizeof *tg);
        if (!tg) goto oom;
        for (size_t g = 0; g < ng; g++) for (uint32_t q = ebeg[g]; q < ebeg[g + 1]; q++) tg[(size_t)er[q].t * 3 + er[q].j] = (uint32_t)g;
        for (size_t t = 0; t < n; t++) rel[t] = -1;
        for (size_t t0 = 0; t0 < n; t0++) {
            if (drop[t0] || rel[t0] >= 0) continue;
            size_t qh = 0, qt = 0;
            rel[t0] = 0; queue[qt++] = (uint32_t)t0;
            while (qh < qt) {
                uint32_t t = queue[qh++];
                for (int j = 0; j < 3; j++) {
                    uint32_t g = tg[(size_t)t * 3 + j];
                    if (ebeg[g + 1] - ebeg[g] != 2) continue;
                    const erec *e0 = &er[ebeg[g]], *e1 = e0 + 1;
                    const erec *me = e0->t == t && e0->j == j ? e0 : e1, *ot = me == e0 ? e1 : e0;
                    /* as stored, the two run opposite ways when they agree */
                    int want = rel[t] ^ (me->fwd == ot->fwd);
                    if (rel[ot->t] < 0) { rel[ot->t] = want; queue[qt++] = ot->t; }
                    else if (rel[ot->t] != want) info->nonorientable_edges++;
                }
            }
            /* the side with more faces wins (ties: the first triangle's) */
            size_t a0 = 0, a1 = 0;
            for (size_t q = 0; q < qt; q++) { if (rel[queue[q]]) a1++; else a0++; }
            int fl = a1 > a0;
            for (size_t q = 0; q < qt; q++) if (rel[queue[q]] != fl) { flip[queue[q]] = 1; info->faces_flipped++; }
        }
        free(tg);
        info->nonorientable_edges /= 2;                         /* each conflict is seen from both sides */
    }

    /* output: the triangles kept (flipped ones in reverse order), then the fans */
    for (size_t t = 0; t < n; t++) {
        if (drop[t]) continue;
        const double *a = pos + t * 9, *b = a + 3, *c = a + 6;
        if (push_v(&outv, &outn, &outcap, a, flip[t] ? c : b, flip[t] ? b : c)) goto oom;
    }
    {
        /* open edges as directed in the output, chained into loops */
        size_t no = 0;
        uint32_t *oa = malloc((info->open_edges + 1) * sizeof *oa), *ob = malloc((info->open_edges + 1) * sizeof *ob);
        uint32_t *os = malloc((info->open_edges + 1) * sizeof *os);
        osh = malloc((outn + info->open_edges + 1) * sizeof *osh);     /* the shell of each output triangle */
        if (!oa || !ob || !os || !osh) { free(oa); free(ob); free(os); goto oom; }
        { size_t q = 0; for (size_t t = 0; t < n; t++) if (!drop[t]) osh[q++] = shell[t]; }
        for (size_t g = 0; g < ng; g++) {
            if (ebeg[g + 1] - ebeg[g] != 1) continue;
            const erec *e = &er[ebeg[g]];
            int fwd = e->fwd ^ flip[e->t];
            oa[no] = fwd ? e->lo : e->hi; ob[no] = fwd ? e->hi : e->lo; os[no] = shell[e->t]; no++;
        }
        eused = calloc(no + 1, 1); bnext = malloc((no + 1) * sizeof *bnext); bhead = malloc((size_t)nv * sizeof *bhead);
        uint32_t *loop = malloc((no + 1) * sizeof *loop);
        if (!eused || !bnext || !bhead || !loop) { free(oa); free(ob); free(os); free(loop); goto oom; }
        for (uint32_t v = 0; v < nv; v++) bhead[v] = UINT32_MAX;
        for (size_t i = no; i-- > 0;) { bnext[i] = bhead[oa[i]]; bhead[oa[i]] = (uint32_t)i; }   /* lists in edge order */
        for (size_t i0 = 0; i0 < no; i0++) {
            if (eused[i0]) continue;
            size_t k = 0; uint32_t e = (uint32_t)i0; int closed = 0;
            while (1) {
                eused[e] = 1; loop[k++] = e;
                if (ob[e] == oa[i0]) { closed = 1; break; }
                uint32_t nx = UINT32_MAX;
                for (uint32_t q = bhead[ob[e]]; q != UINT32_MAX; q = bnext[q]) if (!eused[q]) { nx = q; break; }
                if (nx == UINT32_MAX) break;
                e = nx;
            }
            double per = 0, cen[3] = {0, 0, 0};
            for (size_t q = 0; q < k; q++) {
                const double *pa = vp + (size_t)oa[loop[q]] * 3, *pb = vp + (size_t)ob[loop[q]] * 3;
                per += sqrt((pb[0] - pa[0]) * (pb[0] - pa[0]) + (pb[1] - pa[1]) * (pb[1] - pa[1]) + (pb[2] - pa[2]) * (pb[2] - pa[2]));
                for (int d = 0; d < 3; d++) cen[d] += pa[d] / (double)k;
            }
            info->loops++;
            if (closed && k >= 3 && per <= o->close_mm && k <= (size_t)o->close_max_edges) {
                for (size_t q = 0; q < k; q++) {
                    osh[outn] = os[loop[q]];
                    if (push_v(&outv, &outn, &outcap, vp + (size_t)ob[loop[q]] * 3, vp + (size_t)oa[loop[q]] * 3, cen)) { free(oa); free(ob); free(os); free(loop); goto oom; }
                }
                info->loops_closed++; info->closed_mm += per;
                if (per <= 10 * w) info->tiny_closed++;         /* corners that just missed the weld grid: no change to the print */
            } else {
                info->open_mm += per;
                if (per > info->largest_open_mm) info->largest_open_mm = per;
            }
        }
        free(oa); free(ob); free(os); free(loop);
    }

    /* shell facing. Each shell's parent is the smallest shell that holds all its test points (up to 9 of its
     * corners, evenly spread); a shell only partly inside another is a solid of its own. A root (no parent) faces
     * out; a child keeps the relation it has to its parent (opposite: a cavity; the same: a nested solid, which
     * prints solid either way). So a whole tree flips together, which prints the same, and a shell that is
     * inside-out on its own, overlapping another or not, is turned around. */
    {
        svol = calloc((size_t)nsh + 1, sizeof *svol);
        sflip = calloc((size_t)nsh + 1, 1);
        double *bb = malloc(((size_t)nsh + 1) * 6 * sizeof *bb);
        uint32_t *sfirst = calloc((size_t)nsh + 2, sizeof *sfirst), *sord = malloc((outn + 1) * sizeof *sord);
        int32_t *spar = malloc(((size_t)nsh + 1) * sizeof *spar);
        int8_t *want = calloc((size_t)nsh + 1, 1);
        if (!svol || !sflip || !bb || !sfirst || !sord || !spar || !want) { free(bb); free(sfirst); free(sord); free(spar); free(want); goto oom; }
        for (uint32_t k = 0; k < nsh; k++) { bb[k * 6] = bb[k * 6 + 1] = bb[k * 6 + 2] = 1e300; bb[k * 6 + 3] = bb[k * 6 + 4] = bb[k * 6 + 5] = -1e300; }
        for (size_t q = 0; q < outn; q++) {
            uint32_t k = osh[q];
            const double *t = outv + q * 9;
            svol[k] += (t[0] * (t[4] * t[8] - t[5] * t[7]) - t[1] * (t[3] * t[8] - t[5] * t[6]) + t[2] * (t[3] * t[7] - t[4] * t[6])) / 6;
            for (int c = 0; c < 3; c++) for (int d = 0; d < 3; d++) {
                if (t[c * 3 + d] < bb[k * 6 + d]) bb[k * 6 + d] = t[c * 3 + d];
                if (t[c * 3 + d] > bb[k * 6 + 3 + d]) bb[k * 6 + 3 + d] = t[c * 3 + d];
            }
            sfirst[k + 1]++;
        }
        for (uint32_t k = 0; k < nsh; k++) sfirst[k + 1] += sfirst[k];
        {
            uint32_t *fill = malloc(((size_t)nsh + 1) * sizeof *fill);
            if (!fill) { free(bb); free(sfirst); free(sord); free(spar); free(want); goto oom; }
            memcpy(fill, sfirst, (size_t)nsh * sizeof *fill);
            for (size_t q = 0; q < outn; q++) sord[fill[osh[q]]++] = (uint32_t)q;
            free(fill);
        }
        for (uint32_t k = 0; k < nsh; k++) {
            spar[k] = -1;
            uint32_t m0 = sfirst[k], m1 = sfirst[k + 1], cnt = m1 - m0;
            if (!cnt) continue;
            double pts[9][3]; int np = 0;
            for (int i = 0; i < 9 && (uint32_t)i < cnt * 3; i++) {
                size_t c = (size_t)i * cnt * 3 / 9;                 /* corner c of the shell's triangles */
                const double *v = outv + (size_t)sord[m0 + c / 3] * 9 + (c % 3) * 3;
                /* off the corner a little, away from shared edges (a ray along an edge counts twice) */
                pts[np][0] = v[0] + 1.2345e-6; pts[np][1] = v[1] + 0.6543e-6; pts[np][2] = v[2]; np++;
            }
            double best = 1e300;
            if (nsh > SS_CHECK_MAX_NEST) { info->nesting_skipped = 1; continue; }
            for (uint32_t j = 0; j < nsh; j++) {
                if (j == k || sfirst[j + 1] == sfirst[j]) continue;
                /* a parent is strictly larger (equal: the lower index), so parents never form a cycle */
                if (!(fabs(svol[j]) > fabs(svol[k]) || (fabs(svol[j]) == fabs(svol[k]) && j < k))) continue;
                if (bb[j * 6] > bb[k * 6] || bb[j * 6 + 1] > bb[k * 6 + 1] || bb[j * 6 + 2] > bb[k * 6 + 2] ||
                    bb[j * 6 + 3] < bb[k * 6 + 3] || bb[j * 6 + 4] < bb[k * 6 + 4] || bb[j * 6 + 5] < bb[k * 6 + 5]) continue;
                if (fabs(svol[j]) >= best) continue;
                int inside = 1;
                for (int i = 0; i < np && inside; i++) {
                    /* crossings of j above the point along +z, signed by facing: the winding number of j there */
                    int wn = 0;
                    for (uint32_t m = sfirst[j]; m < sfirst[j + 1]; m++) {
                        const double *t = outv + (size_t)sord[m] * 9;
                        double x = pts[i][0], y = pts[i][1];
                        if ((t[0] < x && t[3] < x && t[6] < x) || (t[0] > x && t[3] > x && t[6] > x) ||
                            (t[1] < y && t[4] < y && t[7] < y) || (t[1] > y && t[4] > y && t[7] > y)) continue;
                        double ar = (t[3] - t[0]) * (t[7] - t[1]) - (t[6] - t[0]) * (t[4] - t[1]);
                        if (ar == 0) continue;
                        double w0 = (t[3] - x) * (t[7] - y) - (t[6] - x) * (t[4] - y);
                        double w1 = (t[6] - x) * (t[1] - y) - (t[0] - x) * (t[7] - y);
                        double w2 = (t[0] - x) * (t[4] - y) - (t[3] - x) * (t[1] - y);
                        if (ar > 0 ? (w0 < 0 || w1 < 0 || w2 < 0) : (w0 > 0 || w1 > 0 || w2 > 0)) continue;
                        double z = (w0 * t[2] + w1 * t[5] + w2 * t[8]) / ar;
                        if (z > pts[i][2]) wn += ar > 0 ? 1 : -1;
                    }
                    if (wn == 0) inside = 0;
                }
                if (inside) { best = fabs(svol[j]); spar[k] = (int32_t)j; }
            }
        }
        /* the facing each shell should have: +1 out, -1 in. In order of size, largest first, every parent is
         * decided before its children */
        {
            ord_rec *ord = malloc(((size_t)nsh + 1) * sizeof *ord);
            if (!ord) { free(bb); free(sfirst); free(sord); free(spar); free(want); goto oom; }
            for (uint32_t k = 0; k < nsh; k++) { ord[k].v = fabs(svol[k]); ord[k].k = k; }
            SS_QSORT(ord, nsh, sizeof *ord, cmp_ord);
            for (uint32_t q = 0; q < nsh; q++) {
                uint32_t c = ord[q].k;
                if (sfirst[c + 1] == sfirst[c]) continue;
                if (info->nesting_skipped) { want[c] = svol[c] >= 0 ? 1 : -1; continue; }   /* too many shells: left as they face */
                if (spar[c] < 0) { want[c] = 1; continue; }
                uint32_t pa = (uint32_t)spar[c];
                int same = (svol[c] >= 0) == (svol[pa] >= 0);
                want[c] = (int8_t)(same ? want[pa] : -want[pa]);
                if (!same) info->cavities++; else info->nested++;
            }
            free(ord);
        }
        for (uint32_t k = 0; k < nsh; k++) {
            if (sfirst[k + 1] == sfirst[k]) continue;
            if ((svol[k] >= 0 ? 1 : -1) != want[k]) { sflip[k] = 1; info->shells_flipped++; }
        }
        for (size_t q = 0; q < outn; q++) {
            if (!sflip[osh[q]]) continue;
            double *t = outv + q * 9, tmp[3];
            memcpy(tmp, t + 3, sizeof tmp); memcpy(t + 3, t + 6, sizeof tmp); memcpy(t + 6, tmp, sizeof tmp);
        }
        free(bb); free(sfirst); free(sord); free(spar); free(want);
    }

    info->tris_out = outn;
    /* what changes the print: drops alone do not (the winding stays non-zero where it was), so a mesh with only
     * those is used as given */
    info->changed = s != 1 || info->faces_flipped || info->loops_closed > info->tiny_closed || info->shells_flipped || info->pairs_kept;
    out->v = outv; out->ntri = outn; outv = NULL;
    ss_mesh_bounds(out);
    info->volume_mm3 = ss_mesh_volume(out);
    rc = 0;
    goto done;
oom:
    snprintf(err, SS_ERRLEN, "out of memory (mesh check)");
done:
    free(lead); free(pos); free(vr); free(id); free(vp); free(drop); free(flip); free(tr); free(er); free(par); free(shell); free(rel);
    free(queue); free(ebeg); free(outv); free(eused); free(bnext); free(bhead); free(svol); free(sflip); free(osh);
    return rc;
}
