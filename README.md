# stl-slicer

Headless, mostly unattended toolchain that turns an `.stl` into a ready-to-print
`.goo` file for Elegoo (and later other) MSLA resin printers. It runs as tool
calls inside the [aicli](https://github.com/aardbeiplantje/aicli) harness, with
the chat model served by rocm-inference.

```
"print dragon.stl, 8K grey, 0.05 mm"
   └► slice_inspect ─► model looks at renders ─► slice_plan ─► report.html ─► user: "ok" ─► slice_export ─► dragon.goo
        repair, analyse,     picks orientation,     hollow (always offered),
        orientation          cosmetic faces,        drains, supports,
        candidates           keep-clear holes       verify loop
```

- **Engine:** C library (`libstlslice`) + Perl CLI (`stl2goo`) over XS.
  Deterministic, and it never calls a model itself. Optional HIP (ROCm) helper.
- **Hosts:** any Linux, x86_64 for now (an ARM build is deferred). It shares a
  128 GB Strix Halo with the inference server, so it stays inside a small
  memory budget.
- **AI:** aicli's chat model (with vision) makes the judgement calls between
  steps. The engine validates every choice and writes the numbers.
- **Human in the loop:** one approval in the chat, backed by an HTML report
  saved in the project (renders, support map, risks, and *why*).

Printers: **Elegoo Saturn 4** first, with the **Saturn 4 Ultra** as a second
profile. Printers and resins are JSON profiles.

## Status

**M1 works**: `stl2goo slice` turns an STL that needs no supports (or is
already supported) into a GOO for the Saturn 4. Checked against a
Lychee-sliced file that printed: header and every per-layer setting are
identical, and layer pixels match at IoU ≈ 0.995–0.999. **M1b works**:
several STLs (and copies) go on one plate, laid out automatically or at fixed
positions, kept apart by their exact footprints (shapes that nest pack closer). **M3 (engine)**: `stl2goo orient` ranks candidate orientations
by engine numbers (islands, overhang reach, suction cups, trapped resin, peel
load) and writes renders for a vision model; `slice --orient auto` uses the
best one that needs no supports. **M2 (engine)**: job directories for the
aicli flow (`inspect` → `plan` with a verified `plan_hash` and `report.html`
→ `export` → `replay`). **M2 (aicli)**: the `slice_inspect`, `slice_plan`
and `slice_export` tools, as a patch in `aicli/`. **M4 v0 (supports)**:
`plan` adds supports only where the chosen orientation would fail (islands,
overhangs reaching past 3 mm, long shallow overhangs, the peel load of a
lifted part), standing on the plate or lifting the part on a raft (its edge
sloped in at 45°, so a scraper gets under it; wider tips before more of them
when a lifted part's peel load needs it; nearby supports share a trunk, like
tree supports), then checks
the supported part again. **M5 v0 (hollowing, drain holes)**: hollowing is
always offered (solid against hollow resin in the report) and taken on `auto`
when it saves enough; every closed cavity gets a drain and a vent hole, cut
by the rasterizer; supports inside a hollow hold its inner roof. **M6 v0
(resin profiles from datasheets)**: `stl2goo profiles --new ID --data JSON`
makes a resin profile from a datasheet's values on top of a base resin, checks
it against every printer and layer height, and marks its exposures "datasheet
(not printed yet)"; plans with such a resin carry that risk. `stl2goo datasheet
--pdf F` reads one resin TDS the model found for the run (aicli's SearXNG
search, then a fetch of that one PDF): each value with the line it came from,
and `data` ready for `profiles --new`. `STL2GOO_PROFILES`
is a ':'-separated list of profile folders (new ones go to the first; the
built-in ones always come last). A calibrated cantilever limit in a resin
replaces the 3 mm default. **M7 v0 (calibration plate)**: `stl2goo
calibrate` makes a plate per resin and layer height (arms 1–10 mm, pins
0.3–1.5 mm, holes 0.5–2.5 mm, ramps 10–45°, islands of 4–144 mm² on one
tip, a key block) with a labelled drawing; after the print, `calibrate --job
... --survived JSON` (read from the photo by the model, confirmed by the
user) writes the cantilever limit, the tip diameter, the smallest open hole,
the shallowest overhang and the tip area per area held into the resin
profile and marks the exposure
printed, or changes the exposure for a new plate when it printed wrong.
Plans also warn about designed openings narrower than the resin keeps open
(from the calibration plate), and support tips are placed on the exact mesh
surface. Slicing runs in `STL2GOO_THREADS` threads (default 4) with the same bytes
for any count: the whistle in 2.6 s, the maze plate in 6.6 s.

**Cosmetic sides** (sides with relief, engraving or text, named by the
model): no orientation turns one down; the rest are ranked by how layer lines
fall on them; auto moves on when supports would touch one; drain holes stay
off them; the report says per side whether it faces up, is a wall or leans,
and suggests a thinner calibrated layer when one leans. **Supports** that
have no straight way down go aside at 45° around the part instead of standing
on it, when there is a way. **Own designs** (`"design":"own"`, M11): the
plan may propose changes, so far a vent hole that breaks a suction cup,
applied only when accepted by id; a downloaded model is never changed.
**Hollow parts** with a big inner roof get a lattice of 55° struts inside
instead of dozens of supports there, when that plan is clean (`--lattice`);
only the struts that reach the roof are kept. The cavity's surface is
smooth, so the wall is even (a 2 mm wall measures 1.9–2.3 mm, not one cell's
step either way).

Next: test prints and the model eval (both on the user's machine), then the
rest of the open items in PLAN.md §10.

## Build and use

```
perl Makefile.PL && make && make test
bin/stl2goo slice --stl model.stl --out model.goo          # Saturn 4, default resin, 0.03 mm
bin/stl2goo slice --stl model.stl --out model.goo --printer elegoo-saturn-4 --resin default --layer 0.03 --at 109.44,61.44
bin/stl2goo slice --stl a.stl --stl b.stl --copies 2 --gap 3 --out plate.goo   # 4 parts, auto layout
bin/stl2goo slice --scene plate.json --out plate.goo
bin/stl2goo orient --stl model.stl --top 5 --renders dir/       # ranked orientations + PNGs
bin/stl2goo slice --stl model.stl --orient auto --cosmetic +z --out model.goo
bin/stl2goo inspect --stl a.stl --stl b.stl --name plate --dir slices   # job dir, renders
bin/stl2goo plan --job slices/plate --orient auto --notes "why"           # plan_hash + report.html
bin/stl2goo plan --job slices/plate --choices '{"parts":[{"orient":"c3","cosmetic":["+z"]}],"supports":"auto","hollow":"auto"}'
bin/stl2goo plan --job slices/cup --choices '{"parts":[{"design":"own","accept":["vent"]}]}'   # own design: apply a proposal
bin/stl2goo export --job slices/plate --plan-hash HASH                    # slices/plate/plate.goo
bin/stl2goo info --stl model.stl
bin/stl2goo decode --goo model.goo [--layers]
bin/stl2goo profiles [--printer ID | --resin ID]
bin/stl2goo calibrate --resin my-abs --layer 0.05 --dir slices            # slices/calib-my-abs-0.05/
bin/stl2goo calibrate --job slices/calib-my-abs-0.05 --survived '{"cantilever_mm":4,"pin_d_mm":0.5,"hole_d_mm":0.8,"slope_deg":30,"island_mm2":36,"plate":"ok"}'
bin/stl2goo datasheet --pdf slices/tds/abs-like.pdf --url URL           # values + the lines they came from
bin/stl2goo profiles --new my-abs --from default --data '{"name":"My ABS","tds":"URL","density_g_ml":1.08,
    "families":{"elegoo-saturn-4":{"layers":{"0.05":{"exposure_s":2.4}}}}}'   # or --data-file F, --replace
```

A scene file sets per-part copies, rotation (degrees about x, then y, then z),
a fixed position and a lift; relative paths are relative to the scene file:

```json
{ "gap_mm": 3,
  "parts": [ { "stl": "maze.stl", "name": "maze" },
             { "stl": "cover.stl", "name": "cover", "orient": "auto" },
             { "stl": "pin.stl", "copies": 4 },
             { "stl": "lid.stl", "at": [40, 30] } ] }
```

Each command prints one JSON object. A refusal exits 2 with
`{"error":{"reason":...,"options":[...]}}`. `SOURCE_DATE_EPOCH` or `--created`
makes the output byte-identical between runs.

Dev tools: `tools/goo-dump.pl` (decoder and validator) and `tools/goo-compare`
(layer-by-layer IoU between two GOO files). See [PLAN.md](PLAN.md) for the
roadmap and [AGENTS.md](AGENTS.md) for conventions.

## Licence

MIT, see [LICENSE](LICENSE).
