# PLAN: printkit, unattended tools for resin printing

printkit has two tools over one C library (`libstlslice`), each with its own
aicli gate and tool names:
- **`stl2goo`** (built): `.stl` → `.goo` for Elegoo MSLA printers. aicli tools
  `slice_inspect`, `slice_plan`, `slice_export`, `slice_profile`,
  `slice_calibrate`; gate `AI_STL2GOO`.
- **`stl-strength`** (built as a CLI, M12; the aicli tool `strength_check` is open): a
  strength check of a printed part under loads. Gate `AI_STL_STRENGTH`.

The GitHub repository is still `stl-slicer`. Sections below use "the slicer"
for `stl2goo` and name the strength check where it differs.

## Status (2026-12-27)

Built: the slicer and GOO writer (M1), multi-part plates (M1b), profiles
(M2 engine side and the aicli tools), orientation (M3), supports (M4), hollowing,
drain holes and cups (M5), profiles from datasheets (M6), the calibration plate
(M7), design proposals for own designs (M11), and the aarch64 check of the C
engine under emulation (M10). The aicli tools are on aicli `main` and deployed
in aicli 6bbadf4 (2026-12-26).

Printed so far: only Lychee-sliced prints of the reference parts. Nothing
sliced by stl2goo has been printed yet. The whistle has been sliced and
replayed by stl2goo (byte-identical), not printed.

- Every change, dated: [docs/progress.md](docs/progress.md).
- The reference prints (the whistle, the maze puzzle): [docs/cases.md](docs/cases.md).
- The GOO field reference: [docs/goo-format.md](docs/goo-format.md).

Open, needing the user: the test prints (§10, M1 and after), the Elegoo `.goo`
(§12), the per-layer Z firmware test, the vision eval (§8.5), and the first
real slice job in the live aicli container. Open without the user: M4/M5/M11
items in §10, and M12 after the prints.

## 1. Goal

Feed in an `.stl`, a printer profile and a resin profile; get back a `.goo`
that prints on the first try, with at most **one short human check**: a review
report saying what will happen and why (orientation, supports, holes, time,
resin, risks).

| Constraint | Consequence |
|---|---|
| C where it helps, Perl where it glues | `libstlslice` (C99) with the `stl2goo` CLI (Perl, JSON out) and a thin XS binding. Perl holds profiles, job dirs, the HTML report and the aicli glue. Core Perl modules only. |
| Any Linux host; x86_64 first | Plain C99 + POSIX, no x86 intrinsics in the reference path. aarch64 is checked under qemu-user for the C engine only. The Pi is a browser client, not a host. |
| GPU = ROCm/HIP | Optional, opt-in, later (M8). CPU is the default and the fallback. |
| Strix Halo 128 GB UMA, mostly used by rocm-inference | Streamed layer by layer, memory budget 2 GB (`--mem-max`), threads capped, niced. |
| Lives in aicli as tool calls | `job => 1` tools in aicli's tool table; `stl2goo` runs through `loop::spawn`, prints JSON. No new CPAN module. |
| The model is the harness's model | **The engine never calls an LLM.** Judgement arrives as typed tool arguments; the engine validates them and refuses with the reason and the valid options. |
| Holes designed into a model keep working | Through-holes and openings are kept. Only enclosed cavities get drain or vent holes. |
| Other slicers over-support | Supports come from a calibrated per-resin physical model (islands, cantilever, peel load), never an angle threshold. |

Non-goals for v1: a GUI, FDM, network upload to the printer (USB first), and
printers that don't use GOO (later, as more encoders behind one interface).

## 2. Feasibility

Feasible. The algorithms are well known and the GOO format is documented.

| Component | Risk | Note |
|---|---|---|
| STL read, weld, repair | Low–medium | Self-intersections are handled by the non-zero winding rule, not CSG. |
| Slicing / rasterization to 11520×5120 | Low | Scanline span rasterizer, sub-scanline AA. |
| GOO encoder | Low–medium | Verified against a real Saturn 4 file. Machine-specific strings need a firmware check. |
| Supports, "minimal and not overstated" | **High** | No published exact model. Minimal *for the calibrated model*, every point justified. This is the core R&D. |
| AI judgement | Medium | Vision models are fair at "which face is the front", weak at measuring. They choose only between engine-made options, behind validators. |
| Performance next to inference | Low | About a minute per typical model on 4 cores (§6). |

The biggest unknown is the resin physics (cantilever limit, peel per contact).
The calibration plate measures it (§8.4).

## 3. Architecture

```
 chat (phone, Pi, laptop) ──► aicli ──► chat model + vision (rocm-inference)
                                          decides between steps, explains, asks
                                             │ job => 1 tools, no API key in the child
                                             ▼
   slice_inspect · slice_plan · slice_export · slice_profile · slice_calibrate
                                             │ loop::spawn
                                             ▼
                      stl2goo <stage> --job <project>/slices/<name>/   → JSON on stdout
                                             │
   mesh repair · analysis · orientation · hollowing/drains · supports · slicing · GOO · report
                                             │
                 libstlslice (C, CPU reference)   ──optional──►  stlslice-hip (later, /dev/shm)
```

**Division of labour.** The engine is deterministic: candidates, scores,
renders, the verify loop, the report and the `.goo`. The harness's chat model
looks at the renders (`image` for a vision chat model), picks a candidate,
names the cosmetic and keep-clear faces, and passes them back as tool
arguments. The engine checks them (the candidate exists and is within
tolerance of the best score, ids are real, values are inside profile limits)
and refuses with an actionable reason. The user reads `report.html` once and
answers "ok" or adjusts in plain words.

**The chat flow.**
1. The user asks for a print (or `generate_3d` makes the STL).
2. `slice_inspect` repairs and analyses, makes orientation candidates and
   renders them. It returns a summary, candidate ids, holes and cavities.
3. The model looks at the renders and calls `slice_plan` with its choices.
   That runs hollowing, drains, supports, verify and the report.
4. The model writes three to five lines of what to expect, and asks for approval.
5. "ok", or an adjustment, which is another `slice_plan`. Only the stages
   after the change re-run (cached by input hash).
6. `slice_export(job, plan_hash)` writes the `.goo`. It refuses unless that
   plan exists, verified clean, and is the one in the report. aicli has no
   confirm step, on purpose: the approval is the conversational "ok" plus
   `plan_hash`, and the model ends its turn before exporting.

**Layout.** `src/` (C), `STLSlicer.xs` (XS), `lib/STLSlicer/` (Perl: Mesh,
Orient, Openings, Prepare, Walls, Job, Profile, Report, Calibrate),
`bin/stl2goo`, `profiles/printers`, `profiles/resins`, `t/` (`prove -lr t`),
`t/data/` (tiny fixtures only), `docs/`, `tools/` (golden, fuzz, cross-check,
goo-dump, goo-compare), `aicli/` (the tool patch and its tests), `proto/`
(throw-away prototypes, not part of the engine).

A job dir is `<aicli project>/slices/<name>/`: `job.json` (inputs, choices,
hashes, the model id of each decision), per-stage blobs keyed by input hash,
`renders/`, `report.html` and the `.goo`. `replay` rebuilds the `.goo`
byte-identically with no model.

## 4. Profiles

JSON profiles, read in Perl and handed to the C engine as structs. `stl2goo
profiles` validates them and refuses any value outside its limits.

**Printers.** Saturn 4 first; Saturn 4 Ultra kept as a second profile from the
start, so the differences stay data.

| Field | Saturn 4 | Saturn 4 Ultra |
|---|---|---|
| `resolution_px` | 11520 × 5120 | 11520 × 5120 |
| `pixel_um` (non-square) | 19 × 24 | 19 × 24 |
| `build_mm` | 218.88 × 122.88 × 220 | same |
| `release` | classic peel (FEP) | tilt vat, lower peel force |
| `machine_name_in_goo`, `goo_version`, preview sizes | from the Saturn 4 vendor file | needs an Elegoo-made `.goo` (deferred) |

The peel model and adaptive lift read `release`, so the Ultra gets fewer
supports and faster lifts from the same code.

**Resins.** A table keyed by layer height, because exposure depends on the
resin and the layer height. Calibrated heights are used as given; heights in
between are interpolated (exposure grows roughly with ln(thickness), from the
cure-depth model `Cd = Dp·ln(E/Ec)`) and marked uncalibrated in the report.
Resin families are keyed by printer family (light source and pitch); the
engine picks the matching block or refuses.

| Field | Use |
|---|---|
| `layers[h].exposure_s` | exposure at layer height *h* |
| `bottom.layers`, `bottom.exposure_s`, `bottom.layer_height_mm` | base adhesion: longer (often 8–15× normal) and possibly thicker |
| transition layers | GOO ramps exposure from bottom to normal |
| waits and two-stage lift and retract, plus bottom variants | motion; viscous resins need longer waits |
| `light_pwm`, `aa_level`, `grey_levels`, `blur` | intensity and anti-aliasing |
| `density_g_ml`, `price_per_kg`, `currency` | volume, weight, cost |
| `xy_shrink_pct`, `z_shrink_pct` | dimensional compensation |
| `bottom.xy_comp_mm` (elephant foot), `holes.comp_mm`, `holes.max_d_mm` | 2D compensations, applied before rasterizing |
| `cantilever_max_mm`, `overhang_min_deg`, `island_min_area_mm2`, `tip_area_per_load` | support model, from calibration |
| `adaptive_lift` | per-layer first lift from the layer's load; off until a print holds it |
| `hollow.wall_mm`, `lattice_mm`, `drains.hole_d_mm` | hollowing defaults |
| `post_cure_min`, `wash` | report only |

Thicker bottom layers: GOO stores an absolute Z per layer, so they are
expressible, but whether the Saturn 4 firmware honours a per-layer Z different
from the global thickness needs a test print (§12). Until then, "thicker"
means a thicker raft of normal layers with bottom exposure.

Adaptive lift: GOO stores exposure and lift **per layer**, so a large layer
gets a slower and higher first lift, and a small one moves fast. Off until a
print shows it holds.

## 5. Pipeline

### 5.1 Mesh repair
Weld, drop degenerate and duplicate triangles and zero-thickness inner walls
(counted, not changed), fix each shell's facing by nesting, close gaps up to
2 mm, and count open and non-manifold edges. A face given twice, once each way,
on the surface keeps one copy: under non-zero winding the pair is a hole.
A repaired copy is used only when a repair changes the print, and the report
says what was repaired. A part under 5 mm or over 1 m gets a unit hint; `scale`
applies one. Limits: 3 M triangles; a scale taking a part past ±100 m is refused.

### 5.2 Analysis
Shells and genus (Euler characteristic). Through-holes are design intent and
are kept. Inner shells are enclosed cavities, which are candidates for drains.
Feature tags for the report: thin walls, small holes (closure risk), pins,
large flat faces.

### 5.3 Orientation
Candidates: as given, the other axis sides down, large flat faces down, tilts
of 30° and 45°, and 48 golden-spiral directions over the sphere refined by
±8° tilts. Each is a `rotate`, so a pick goes straight into a scene file.

The engine measures each candidate on a coarse voxel grid: islands, cantilever
beyond 3.0 mm, shallow overhang beyond 2 mm × cot 25° (flagged above 1000 mm²),
roofs over pockets, suction cup area and volume, peak peel load (solid plus
cup), trapped resin, base area, height, the staircase, and small holes printed
across the layers. Score: lower is better; `printable_now` means no supports,
no drains and no weak base. Weights are initial values to calibrate with prints.

Holes at an angle: a hole's sections are followed along the line they make, and
from five sections on a straight line its direction and tilt are reported. A
hole seen from two axes is kept once.

Cosmetic sides: a candidate that keeps them up is ranked with a layer-line
cost per side. `auto` moves on when supports cannot fix the first candidate.

### 5.4 Hollowing, drains, cups
- Hollow: exact distance of each solid cell to air on a voxel grid; the cavity
  is deeper than the wall (2 mm default). The cavity is an inward shell; the
  rasterizer's non-zero rule subtracts it. The cavity's roof is held by
  supports or by a lattice of struts that meet roofs.
- Offer: every plan computes solid and hollow resin; auto hollows when the
  cavity saves ≥ 10 ml and ≥ 25 % of the part.
- Drain holes: air with no path to the sides or the open top is enclosed; a
  drain goes on its lowest layer and a vent on its highest, Ø 3 mm, the shortest
  way out, never through a cosmetic side when another way exists, never into a
  support. Existing openings that already drain a cavity need none.
- Suction cups: air sealed toward the plate, open only toward the vat. The
  build plate counts as a wall, so a hollow part standing open-side down is a
  cup. Its area adds to the peel load. Fixes, cheapest first: lift the part on
  supports, reorient, add a vent (the `vent` proposal for own designs).
- Trapped resin: air never reached by the end of the print.

### 5.5 Supports
Principle: **support what would actually fail, and nothing else.** Analysis is
layer by layer on the raster:
1. Islands: a component that does not touch the layer below.
2. Cantilever: new solid farther than the calibrated reach from the layer below,
   accumulated per region; past the limit, tips cover the excess.
3. Peel load: area × peel stress (lower with a tilt vat); tips are sized to hold
   the load they carry.
4. Shallow overhangs under the limit get no support. This is the main difference
   from other slicers.
5. Structure: cone tip, shaft, base cone, raft with a chamfered edge (so a scraper
   gets under it). Shafts route around the part rather than standing on it, and
   supports within 6 mm share a trunk (up to four, at 45°).
6. Verify: re-measure part plus supports. The plan is clean only with no islands,
   no unsupported region, no trapped resin and no weak base.
7. Pre-supported input: skip the planner and still verify.

Every support has a stated reason (island, cantilever, peel), and tips on
cosmetic sides are avoided or counted. Clearance: 0.3 mm from the part, and
tips are snapped onto the exact mesh.

### 5.6 Slicing and encode
Per layer, the active triangles are intersected with the plane; a scanline span
rasterizer with the non-zero rule and 4 sub-scanlines × exact horizontal coverage
writes 8-bit coverage straight into the RLE encoder. Non-square pixels are scaled
separately, the mirror comes from the profile. Compensations are 2D offsets of
the edge list. Layers are sliced in parallel (`STL2GOO_THREADS`, default 4), with
the same bytes for any thread count.

### 5.7 Review and approval
`report.html` is one self-contained file (renders inline), offered on the page:
the chosen orientation and why (the model's `notes`, escaped, plus the engine's
numbers), support map by reason, hollowing cut-away, drains, layer-area plot,
risks (thin walls, holes that may close, unit guess, uncalibrated exposure,
model-to-model supports), the expected time, resin and cost, the hollowing offer
with both resin volumes, and the `plan_hash`. Numbers come from the engine only.

### 5.8 Multi-part plates
Several STLs, copies and fixed placements go into one job. Each part is repaired,
analysed, oriented, hollowed and supported on its own, and keeps its own holes
and support reasons. One set of layer settings for the plate (one resin, one
layer height). Layout is deterministic: exact footprints on a 0.5 mm grid, a gap
(default 3 mm), nearest the centre first. Load is summed per layer, so a
verify pass can change one part's orientation when peaks coincide. The rasterizer
slices the union of all triangles.

Lesson from the maze job: "as placed" is unsafe for a part with a closed end.
The cover as given would close its cap over a plate-sealed cavity, trapping
about 109 ml. The cup check and the scene's `rotate` are the guards.

## 6. Performance

Saturn 4 frame 11520 × 5120 = 59 MPx; at 0.05 mm a 60 mm model is 1200 layers.
Measured: the whistle (1963 layers) slices in about 2–3 s wall on 4 threads
and replays identically; the full pipeline (inspect, plan, export) takes about
20 s. Memory: streamed per layer, a few full-resolution frames of about 60 MB,
the mesh and a coarse grid. Output `.goo` is typically 20–300 MB.

Sharing the box with inference: threads capped (`STL2GOO_THREADS`, default 4),
`nice 10` (`STL2GOO_NICE`), per-layer work so a cancel kills the child at once.

GPU (M8, opt-in, not built): `stlslice-hip` reads triangles from `/dev/shm`
and writes layer results to another buffer (`mmap` + `hipHostRegister`, the
rocm-hip zero-copy pattern). It allocates small buffers, falls back to CPU when
allocation fails, and needs a CPU-vs-GPU equivalence test. The CPU path stays
the default.

## 7. GOO (Elegoo)

Verified against a real Saturn 4 file (Lychee 8.0.3, 1963 layers, printed
fine). The field table, offsets and checksum rules are in
[docs/goo-format.md](docs/goo-format.md). `tools/goo-dump.pl` decodes and checks a
file and is the oracle for the encoder. The format is big-endian; RLE and delta
chunks, and the header's fixed 195 477 bytes for V3.0, are in the reference.

Still to check on the printer: per-layer Z steps different from the header
thickness, and how strict the firmware is about the name strings. Our software
name is `stl2goo`. The volume and weight fields differ from Lychee's (§12).

## 8. AI integration

### 8.1 Principle
The engine has no model client. The chat model sees tool results and renders
and passes its decisions back as typed arguments. The engine validates them;
refusals name the reason and the valid options. Every decision is stored in
`job.json` with the model id, and `replay` rebuilds the same `.goo` with no AI.
Every argument has a deterministic default, so the tools work with no model
(tests included).

### 8.2 The aicli tools
All are `job => 1`: an immediate "started", the result when the child ends, the
files offered on the page.

| Tool | Main arguments | Does |
|---|---|---|
| `slice_inspect` | `stl` (one path or a parts list with `copies`), `printer`, `resin`, `layer_mm`, `name` | repair, analysis, candidates, renders |
| `slice_plan` | `job`; per part `orientation`, `cosmetic[]`, `keep_clear[]`, `hollow`, `wall_mm`, `drains[]`, `supports`, `notes`; `layout` | hollowing, drains, supports, verify, report |
| `slice_export` | `job`, `plan_hash` | the `.goo` and previews |
| `slice_profile` | `action` (list, printer, resin, new, datasheet), `id`, `from`, `data`, `replace` | lists, validates, writes a profile |
| `slice_calibrate` | `printer`, `resin`, `layer`, or `job` + the measured values | the plate, or the measured constants written to the resin |

The aicli side: a timeout per row (`AI_<TOOL>_TIMEOUT`), several offered files
per result (`[aicli file]` lines), and progress lines on stderr (no `{`, since
aicli reads one pipe). Tools live in aicli's `tools` package, and the patch is
`aicli/0001-slice-tools.patch`. aicli has no skills: the flow goes in the tool
descriptions and in the project's AGENTS.md (look at the renders before
planning; show the report and end the turn before exporting; explain with the
engine's numbers).

The GPU path would need `AI_SANDBOX_WRITE=/dev/kfd:/dev/dri` and the devices in
the container (M8).

### 8.3 Where judgement is used
| Role | How | What the engine checks |
|---|---|---|
| Orientation and cosmetic sides | looks at renders (`image`), reads the candidates table | candidate id is real and within tolerance; faces exist |
| Resin from a datasheet | finds the sheet (`search`), saves it (`fetch`), reads it with `slice_profile datasheet` | schema, safe ranges, Beer-Lambert plausibility; marked "needs calibration" |
| Calibration reading | looks at the user's photo of the plate | the survived set is consistent |
| Failure review | reads the plan and the renders, explains or adjusts | advisory |
| Report prose | `notes` in `slice_plan` | length cap, escaped in HTML |

Vision: the main chat model sees pictures (confirmed 2026-12-27), so `image` is
used on the renders.

### 8.4 Calibration
`slice_calibrate` makes a test plate per resin and layer height (and per release
type: peel for the Saturn 4, tilt for the Ultra). It contains:
- cantilevers of increasing length at several overhang angles (ramps 10–45°);
- islands of 4–144 mm² on one tip, and pins and holes of decreasing diameter;
- walls of 0.2–1.2 mm (the thin-wall limit);
- an exposure matrix: eight tiles dimmed from 100 % to 58 % of the layer
  exposure, to learn whether the printer uses grey pixels at all.

The user uploads one photo of the printed plate; the model reads which features
survived, the user confirms, and the constants go into the resin profile.
A measured hole sets hole compensation: (designed − measured) / 2 added to what
the plate had, capped at 0.3 mm.

### 8.5 Models in rocm-inference
The slicer adds no model. The chat model needs to be good at tool calling and
at pictures. rocm-inference currently serves these vision models (`/v1/models`
with `vision`, checked 2026-12-27): gemma-4-26B-A4B-it (loaded),
OpenSCAD-Code-Qwen3.5-9B, Qwen3.5-4B, Qwen3.6-35B-A3B, Qwen3.8-27B,
Qwen3.8-Flash-Next, qwen4-35b-a3b, medgemma-2-26B, translategemma-27B and -4B.

Roles, from size and family, not measured: the main model is qwen4-35b-a3b
(fast MoE, room for the rest), with Qwen3.6-35B-A3B as the fallback if its tool
calls misbehave; a dense second opinion on hard calls (Qwen3.8-27B or gemma-4)
since a different family errs differently; a small helper (Qwen3.5-4B) for
`look` when the chat model cannot see. Not used for this: Qwen3.5-0.8B (too
small), medgemma and translategemma (domain-specific).

Before relying on a model, run the eval (§10, M2): the renders of the reference
parts with known answers (the cover's spider relief on +z is cosmetic; the maze
and the whistle stand as given). The engine scores `cosmetic` and `pick`.

Supports need no model. Support points come from the engine, because they must
be traceable and the same every time. The chat model's part is judgement on
engine numbers: pick an orientation, mark cosmetic faces, explain the report,
read photos of failed prints. A small learned risk model (trees over engine
features) could tune the margins later, trained on our own prints.

Schema-constrained tool arguments: not added to rocm-inference (decided 2026-12-27).

## 9. Testing
- Unit: STL parse, weld, RLE round-trip, GOO header offsets, profile validation.
- Golden (`t/02`, `t/04`–`t/17`): small meshes → expected numbers and hashes. The
  same bytes on aarch64 (`tools/cross-check.sh`, under qemu-user) after any change
  to `src/`.
- Fuzz: `tools/fuzz.sh out/fuzz 20000` (AddressSanitizer and UBSan), after any
  change to how `src/` reads or walks a mesh.
- Memory: every test file under about 250 MB; run `( ulimit -v 4000000; prove -lr t )`.
- aicli: tests with a scripted model (`t/lib/TestAI.pm` style): inspect → plan →
  export with fake decisions; refusals must be actionable.
- Vendor parity: decode a vendor-sliced `.goo` of the same mesh and compare header
  fields and layer images (open: needs the Elegoo `.goo`, §12).
- Physical: the calibration plate, then reference prints, each failure logged
  against its job dir.

## 10. Milestones

| # | Milestone | State |
|---|---|---|
| M0 | Skeleton: layout, profiles, job dir, JSON CLI, tests | done |
| M1 | STL → GOO, GOO encoder and decoder, previews; header and per-layer settings identical to the Lychee whistle, pixels IoU 0.995–0.999 | done; **test print open** |
| M1b | Multi-part plates: copies, gaps, `--scene`, summed load | done |
| M2 | aicli tools `slice_inspect`, `slice_plan`, `slice_export` | done on aicli `main`, deployed in aicli 6bbadf4; **model eval (§8.5) and a live slice job open** |
| M3 | Orientation: candidates, scoring, renders, cosmetic sides, holes at an angle | done; weights to calibrate |
| M4 | Supports: islands, cantilever, peel, routing, trunks, raft, verify | v0 done; open: a calibrated tip area, cantilever limit and shallowest overhang from prints |
| M5 | Hollowing, drains, cups, lattice | v0 done; open: a strut size from the roof load (deferred: a 1.5 mm strut holds about 880 mm² of roof, so load would only thin them) and the cup model calibrated on the maze print |
| M6 | Profiles from datasheets (`stl2goo datasheet`, `slice_profile`), adaptive lift | done; open: thicker bottom layers (firmware test) |
| M7 | Calibration loop: plate v3, exposure matrix, hole compensation | done; open: the measured elephant foot, a tilt plate for the Ultra (deferred), arms at several angles |
| M8 | HIP helper, memory budget next to inference | not started (CPU first) |
| M9 | Saturn 4 Ultra profile complete (needs an Elegoo-made `.goo`), more printers, other encoders, MCP wrapper, upload | **deferred** (user, 2026-12-27) |
| M10 | aarch64 check of the C engine under qemu-user | done for the engine; the Perl/XS layer on ARM is not needed (stl2goo runs in aicli on x86_64) |
| M11 | Design proposals for own designs (`design: own`, accepted by id): `vent`, `flat`, `chamfer`; open: `thicken` | done except `thicken` (waits for a measured wall) |
| M12 | Strength check for printed parts, `stl-strength` (core and CLI built; report and aicli tool open) | §M12 below |

### M11 rules (for own designs only)
A downloaded model keeps its geometry (hard rule 5). For a part with
`design: "own"` the plan may propose changes: a vent in a closed end, a flat or a
chamfer instead of an overhang, thicker walls where the resin's limit needs it.
Each proposal names its reason and numbers, and is applied only when the user
accepts it by id (a typed `accept`, recorded in `job.json`).

### M12: strength check, `stl-strength` (in progress)

**Core built (2026-12-27)**: `src/strength.c` (solver: 8-node hexahedra on a voxel
grid, 2×2×2 Gauss, matrix-free Jacobi-preconditioned CG, stresses at element
centres; the element product is in Hadamard form, eight 3×3 blocks; threads split
the work by z planes with identical bits for any thread count),
`tools/strength_test.c` and `t/20_strength.t` (56 checks after the review fixes). Measured: the bar in
tension is exact (stress error 2e-11); the cantilever tip reads 1.026 of beam theory
for a 300×70×70 beam at h 0.2 (1.47 M cells, 4 threads, tol 1e-8: 134 s, 1497
iterations, 216 MB peak); the same beam at h 2.0, 1.0 and 0.5 reads 1.011, 1.022 and
1.025, so it converges (shear adds to pure bending in a stocky beam). One CG
iteration on a 60³ cube takes 0.055 s before the Hadamard form and 0.031 s after on
one thread, and 0.018 s on four. The 40×4×4 and 80×8×8 tip readings (0.965, 0.991)
and the plate with a hole (peak 2.5× the net section at 80 cells; a voxel hole reads
low) stand. The colour render of one cutting plane (blue at 0, green at half the
maximum, red at the maximum; void white) is built as `ss_strength_render_plane`; the PNG
file comes from the Perl writer with the CLI. Voxelising, the CLI, the two-cell-size
check and the PNG sheets are built since (below). **Open**: a better preconditioner
(multigrid) to cut the iterations; the aarch64 comparison (strength is not in
`tools/golden.c`).
A tool that answers "will this printed part hold the load I designed it for?"
for CAD parts. It is a check, not a design tool: numbers and where the part is
weakest. It changes nothing; for an own design it can back a `thicken` proposal.

**Packaging (decided 2026-12-27).** It is a second binary, `stl-strength`, in
this repo, built on the same `libstlslice` and the same mesh and voxel code. It
is not a subcommand of `stl2goo`, and its aicli tool is `strength_check` with
its own gate `AI_STL_STRENGTH`, so the two can be switched off separately. Its
C code is in its own files under `src/` with its own tests, so the slicer's
golden tests and `.goo` bytes are unaffected.

- **Feasible**: linear static analysis of one part under a few loads (small
  deformation, linear elastic, fixed faces, loads on faces). Covers clips,
  brackets, hooks, mounts, screw bosses, gears without impact.
- **Rough**: the material. Datasheet values are for coupons cured by the maker's
  method; a print depends on exposure, post-cure, age and layer direction. Use a
  factor of safety of 2–3. The result is a comparison ("this rib is 4× the rest"),
  not a guarantee.
- **Not feasible**: fatigue, creep, impact, snap-fit dynamics, contact between
  parts, large deflection of flexible resins (the 70A is hyperelastic), failure
  prediction better than about ±30 %. Every report says so.
- **How**: voxels (0.2–0.5 mm) as 8-node hexahedra, one element stiffness for all
  cells, matrix-free conjugate gradient with a Jacobi preconditioner. A 60 mm part
  at 0.4 mm is about 1.5 M cells; measured: 216 MB peak for 1.47 M cells (300×70×70 at 0.2 mm). Deterministic sums (fixed order,
  fixed tolerance, fixed iteration cap). Stresses near sloped surfaces are read a
  cell or two inside; convergence is checked against a half-cell run.
- **Layer direction**: the bond between layers is weaker; the stress normal to
  the layers is checked against `interlayer_factor` (0.7 until calibrated).
- **Criterion**: maximum principal stress for brittle resins (elongation 5–30 %);
  von Mises for tough resins above about 20 %. The report says which.
- **Inputs** (typed, checked): the part, fixed faces or a box, loads (face or box,
  force in N and direction, or pressure, or weight), the resin, a safety factor.
  The model maps the user's words to these and shows its mapping; the renders mark
  the fixed and loaded faces for the user to confirm.
- **Outputs**: peak stress and where, factor of safety, largest displacement,
  cross-layer stress, share of cells above half the strength, a stress render.
- **Calibration**: a tensile or bending bar on the plate gives the printed strength
  and the interlayer factor.
- **Tests**: a cantilever against the textbook (σ = 6FL/bh², δ = FL³/3EI, within a
  few percent), a bar in tension, a plate with a hole (concentration about 3),
  convergence, the same numbers on 1 and 4 threads and on aarch64.
- **Order**: after the test prints (M3–M7), since the material numbers come from
  them, and after M8 if the CPU solve is too slow. First the C core and tests, then
  the CLI `stl-strength`, its report, and the aicli tool `strength_check`.

**Built (2026-12-27, step 1 and 2)**: mesh to voxels (`src/strength_mesh.c`, shared
voxeliser `src/voxel.c`, one sample per cell centre, a grid centred on the mesh;
`hollow.c` uses the same voxeliser), held pieces (a piece is held by three fixed nodes
not on one line; loose pieces are dropped, a loaded loose piece is refused), faces and
boxes in model mm, the layer-direction stress, the cutting-plane and side renders,
the XS calls (`_strength_run`: one solve at one cell size), `lib/STLSlicer/Strength.pm`
(the policy: cell and memory fit, criterion, safety, risks, PNG sheets) and
`bin/stl-strength`. Tests: `tools/strength_test.c` (56 checks, C) and
`t/21_strength_cli.t` (112 checks, CLI). The CLI compares the peak at 1.5 × the cell and
says how far it moved. Numbers: the 60×14×14 beam at 2 mm reads 1.026 of beam theory
at the largest node (mean tip 1.011), and its principal peak sits at the clamp corner,
where the risk line says so. Review fixes (2026-12-27): an unheld loaded piece under 0.5 % of the solid is a crumb, dropped (each load box must still touch a held piece); the safety verdict is true, false or null, with `safety.note` whenever it is null or uncertain (a peak moved more than 15 % by a 1.5 × cell divides the factor by 1 + |change|/100; with no usable coarser run a factor under 2 × wanted is null); the y views and the y section are drawn z up (mapped in Perl, the engine axes unchanged); the datasheet tensile strength, elongation and flexural modulus are kept in the resin (`data.datasheet`, checked by `profiles --new`) and `--resin` uses them (a range: the lower end, named in the sources); small holes are a limit, not a risk of the run; the JSON rounds positions to 0.001 mm and stresses to 4 places, with the factors from the unrounded values.
**Open**: the report (HTML), the aicli tool `strength_check`, gravity loads, pressure
loads (see Ideas: not planned), a better preconditioner (multigrid), the aarch64
comparison.

**Ideas (user, 2026-12-27, not planned)**
- Pressure loads on inner surfaces (a whistle being blown, a small tank): blowing is about 1-10 kPa, so stresses stay far below a hard resin's strength; drops and bites matter more.
- Pitch estimate for whistles and other wind parts: chamber volume, opening area and neck length measured from the mesh, Helmholtz f = c/2pi * sqrt(A/(V*L)); a rough guide only. Simulating the sound itself (turbulent jet coupled to acoustics) is out of scope.

## 11. Risks

| Risk | Mitigation |
|---|---|
| Firmware rejects our GOO (header strings, version) | Strings copied from the vendor file; a test print of a cube (M1) |
| Under-support causes failed prints | Calibrated constants, safety factor in the profile, verify loop, marginal regions listed |
| Model makes a bad pick or invents numbers | Pick from candidates, typed and validated arguments, engine-only report numbers, human approval |
| Model exports without approval | Tool descriptions and the project AGENTS.md; `plan_hash` must match the report |
| Slicer starves inference | Memory budget, thread cap, nice, CPU default, small GPU buffers |
| Broken or non-manifold STLs | Non-zero winding tolerates overlaps; unrepairable meshes fail loudly in the report |
| Licensing | Our own code from the spec; UVtools (AGPL) and other slicers are oracles only. MIT licence |

## 12. Open questions

Answered: Saturn 4 first, the Ultra as a profile; bottom layers longer and
thicker, per resin and layer height; C is fine; the 128 GB UMA is mostly for
inference; any host, with the Pi as a browser client; hollowing always offered;
the HTML report in the project; MIT licence; aicli tool calls instead of a
standalone MCP. The resin is SUNLU ABS-Like Grey ("default resin", density from
the TDS). The firmware version does not matter for now. The ARM build is deferred.
The approval gate is "ok" plus `plan_hash` (2026-12-27). The main model sees
images. Schema-constrained tool arguments: no.

Still open:
1. **Units in the header.** A `.goo` from Elegoo's own slicer (CHITUBOX or
   VoxelDance, regular Saturn 4) would settle the strings and the volume and
   weight fields. Lychee's header for the whistle has `weight_g` = `volume` =
   38212.5 (not grams); ours writes 41.7 g and 37942.5 µl. Which one the printer
   reads is still open. Nice to have.
2. **Test print** of the M1 output, the re-sliced whistle, and the calibration plate.
3. **Per-layer Z**: does the Saturn 4 firmware honour a Z that differs from the
   global thickness (thicker bottom layers)? A later test file; the firmware
   version is not needed first.
4. **Live aicli**: the first real slice job in the live container.
5. **Vision eval** (§8.5) of the served models on the reference renders.
