# printkit

Headless, mostly unattended tools for resin (MSLA) printing, run as tool calls
inside the [aicli](https://github.com/aardbeiplantje/aicli) harness, with the
chat model served by rocm-inference. The GitHub repository is still named
`stl-slicer`.

| tool | binary | aicli tool | gate | state |
|---|---|---|---|---|
| slicing: `.stl` → `.goo` for Elegoo MSLA printers | `stl2goo` | `slice_inspect`, `slice_plan`, `slice_export`, `slice_profile`, `slice_calibrate` | `AI_STL2GOO` | built |
| strength check of a printed part (M12) | `stl-strength` | `strength_check` (on aicli `main`, not deployed yet) | `AI_STL_STRENGTH` | built (CLI) |

Both use the same C library (`libstlslice`) and the same mesh and voxel code.
Each has its own aicli gate, so either can be switched off on its own.

The rest of this file describes the slicer (`stl2goo`).

Headless, mostly unattended toolchain that turns an `.stl` into a ready-to-print
`.goo` file for Elegoo (and later other) MSLA resin printers.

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

The strength check (`stl-strength`, PLAN §10 M12) is built as a CLI: linear static
analysis of a part under loads (fixed faces or boxes, forces in N), with the peak
stress and where it is, the safety factor against the resin's strength when one is
given, the stress across the layers, displacement, the two-cell-size check and PNG
sheets of the setup, the stress and the sections. It changes no geometry and is not a
design tool. Values that are not given (strength, modulus, elongation) are reported
as null and listed in `missing`; nothing is invented.

`--dir DIR` writes `report.html` (one page with the pictures inlined: the verdict, the fixes and
loads in words, the notes as the assistant's reading, the stress and its colour bar, the numbers,
the risks and the limits), `strength.json` and the PNG sheets into DIR. `--name NAME` puts them in
DIR/NAME; a folder with other content is refused, and one from an earlier run is overwritten. The
`files` list names them, the report first. `--resin` takes the tensile strength, elongation at break
and flexural modulus from the resin's datasheet (a range: the lower end; the source is named in the
JSON).

## Status

Built and tested; only the Lychee-sliced reference prints have been printed
so far, none of stl2goo's own output yet. Details: [PLAN.md](PLAN.md), dated
log: [docs/progress.md](docs/progress.md).

- **Slicing (M1)**: GOO for the Saturn 4, checked against a Lychee file that
  printed: identical header and per-layer settings, layer IoU 0.995–0.999.
  Byte-identical for any `STL2GOO_THREADS` (default 4): the whistle in 2.6 s,
  the maze plate in 6.6 s.
- **Plates (M1b)**: several STLs and copies, laid out automatically or at
  fixed positions, kept apart by their exact footprints (shapes that nest
  pack closer).
- **Jobs (M2)**: `inspect` → `plan` (verified `plan_hash`, `report.html`) →
  `export` → `replay`; the aicli tools `slice_inspect`, `slice_plan`,
  `slice_export`, `slice_profile` and `slice_calibrate` are on aicli `main`.
- **Mesh check (§5.1)**: inspect welds, counts and repairs what would print
  wrong (faces or shells facing the wrong way, gaps up to 2 mm), reports
  bigger gaps, and asks about units when a part is tiny (`--scale 25.4`).
- **Orientation (M3)**: candidates ranked by engine numbers (islands,
  overhang reach, suction cups, trapped resin, peel load, layer steps, small
  holes printed sideways), about 70 per part over the whole sphere and refined
  near the best, with renders for a vision model. **Cosmetic sides** (relief, engraving, text) are never turned
  down, are ranked by how layer lines fall on them, and stay free of support
  tips and drain holes.
- **Supports (M4)**: only where the orientation would fail (islands,
  overhangs past the calibrated limit, long shallow overhangs, the peel load
  of a lifted part), each with its reason. Around the part at 45° when there
  is no straight way down; nearby ones share a trunk, and nearby trunks join
  again on a thicker column; tips widen before more
  are added; the raft's edge slopes in at 45°.
- **Hollowing (M5)**: always offered, taken on `auto` when it saves enough.
  The wall is even (a 2 mm wall measures 1.9–2.3 mm). Every closed cavity
  gets a drain and a vent, plus a hole for each pocket that would keep resin
  while the part hangs from the plate. A big inner roof can get a lattice of
  55° struts (`--lattice`) instead of internal supports; only the struts that
  reach the roof are kept, and the grid gets finer under a wide flat roof.
- **Resins (M6)**: `profiles --new` from datasheet values, checked against
  every printer and layer height and marked "not printed yet";
  `stl2goo datasheet --pdf F` reads the one TDS a run found (aicli search,
  then fetch). `STL2GOO_PROFILES` is a ':'-separated list of profile folders.
  A family's `bottom.xy_comp_mm` shrinks the bottom layers against elephant foot.
  A family's `adaptive_lift` {small_mm2, large_mm2, fast, slow, extra_mm,
  jump_mm2} lifts small layers faster and large ones (cured area plus suction
  cups) slower and higher; off unless the family has it.
- **Calibration (M7)**: `stl2goo calibrate` makes a plate per resin and layer
  height (arms, pins, holes, ramps, islands, walls); `--survived` writes the
  cantilever limit, tip diameter, smallest open hole, shallowest overhang,
  tip area per area held and smallest wall into the resin profile.
  `calibrate --matrix` brackets the exposure in one print: 8 tiles with their
  pixels dimmed from 100 % to 58 %; the best tile's exposure is written as an
  estimate for the plate to confirm. Plans warn about designed
  openings narrower than the resin keeps open, and walls thinner than its
  smallest wall (`support_model.wall_min_mm`, 0.6 mm when not set).
- **Own designs (M11)**: with `"design":"own"` the plan may propose changes
  (a vent that breaks a suction cup; a flat cut at the bottom so a round part
  stands on the plate without supports; 45° chamfers under flat overhangs
  that hang off a wall; both also for other orientations they make
  printable), applied only when accepted by id. A downloaded model
  is never changed.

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
bin/stl2goo calibrate --matrix --resin my-abs --layer 0.05                  # exposure matrix: 8 dimmed tiles
bin/stl2goo calibrate --job slices/matrix-my-abs-0.05 --survived '{"tile":"T4","plate":"ok"}'
bin/stl2goo calibrate --job slices/calib-my-abs-0.05 --survived '{"cantilever_mm":4,"pin_d_mm":0.5,"hole_d_mm":0.8,"slope_deg":30,"island_mm2":36,"wall_mm":0.5,"plate":"ok"}'
bin/stl2goo datasheet --pdf slices/tds/abs-like.pdf --url URL           # values + the lines they came from
bin/stl-strength --stl part.stl --fix -z --load +z=0,0,-10 --strength-mpa 50 --elongation-pct 5 --modulus-mpa 2000 \
    --dir out --name part --notes "hook, 2 kg bag"   # JSON; out/part/: report.html, strength.json, three PNG sheets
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
(layer-by-layer IoU between two GOO files), `tools/fuzz.sh` (broken STLs
through the engine under AddressSanitizer and UBSan), `tools/cross-check.sh` (the engine
built for x86_64 and aarch64, run under qemu-user, outputs compared byte for
byte). See [PLAN.md](PLAN.md) for the
roadmap and [AGENTS.md](AGENTS.md) for conventions.

## Licence

MIT, see [LICENSE](LICENSE).
