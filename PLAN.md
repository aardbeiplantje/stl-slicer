# PLAN: unattended STL → GOO toolchain for resin printers

## Status (2026-12-25)

Built: M1 (slicing, GOO), M1b (multi-part plates, exact footprints), M2
(profiles), and v0 of M3 (orientation), M4 (supports: routing, trunks, raft
chamfer, tips sized by load), M5 (hollowing with even walls, lattice, drain
holes, pockets while it hangs, cups), M6 (profiles from datasheets), M7
(calibration plate v3) and M11 (proposals for own designs). The aicli tools
are on aicli `main`. Only Lychee-sliced prints of the reference parts have
been printed; none of stl2goo's own output has been yet.

Every change, dated: [docs/progress.md](docs/progress.md). The reference
prints (the whistle, the maze puzzle): [docs/cases.md](docs/cases.md).

Next, needing the user: the model eval (§8.5) on the user's machine; test
prints of the re-sliced whistle, the maze cover with our plan, a hollow part,
and the calibration plate (`stl2goo calibrate`) for the default resin.
Next without them: the rest of the M4/M5/M11 open items (§10). The engine is
checked byte-identical on aarch64 under emulation (M10).

## 1. Goal

Feed in an `.stl`, a printer profile and a resin profile; get back a `.goo` that
prints on the first try, with at most **one short human check**. That check is a
review report saying what will happen and why: orientation, supports, holes,
expected time and resin use, and the risks.

Constraints from the brief:

| Constraint | Consequence |
|---|---|
| Language: C wherever it helps, Perl where it glues | The engine is a C library (`libstlslice`) with a CLI (`stl2goo`) and a thin XS binding (`STLSlicer`, built with ExtUtils::MakeMaker, so no extra CPAN tooling). Perl holds profiles, job dirs, report HTML and the aicli glue. |
| Any Linux host; x86_64 first, aarch64 checked under emulation | Plain C99 + POSIX, no x86 intrinsics in the reference path. The C engine built for aarch64 gives byte-identical results under qemu-user (§10, M10); a native ARM host is not tested. The Pi is **not** a target host: it is only a browser client of aicli. |
| GPU = ROCm/HIP | Optional accelerator, as a separate helper (`stlslice-hip`) that talks over `/dev/shm`, reusing the rocm-hip zero-copy pattern. |
| Strix Halo 128 GB UMA, **most of it taken by rocm-inference** | The engine streams layer by layer, with a hard memory budget (default 2 GB, `--mem-max`). The GPU path is opt-in, small and short-lived, and falls back to CPU when allocation fails. |
| Lives in **aicli** as tool calls | The slicer is a set of `job => 1` tools in aicli's tool table. aicli spawns `stl2goo` through `loop::spawn`, and the CLI prints JSON. aicli gets no new CPAN dependency. A standalone MCP server is optional and comes later. |
| AI = the harness's model | The engine **never calls an LLM**. That fits aicli's rule that tool children get no API key. The chat model (with vision via `image`/`look`) makes the judgement calls between deterministic tool steps, and the tools validate whatever it passes back. |
| Minimal human help | Deterministic pipeline with AI judgement at a few decision points, then one approval in the chat, backed by an HTML report saved in the project. |
| Holes designed into a model must work | Topology analysis keeps through-holes and openings. Only *enclosed* cavities get drain/vent holes. |
| Other slicers "over-support" | Support from a calibrated, per-resin physical model (islands, cantilever length, peel load), not an angle threshold. |

Non-goals for v1: a GUI, FDM, printers that don't use GOO (handled later by
adding more encoders), and network upload to the printer (USB stick first).

## 2. Feasibility verdict

**Feasible.** Every stage uses well-understood algorithms, and the target file
format is publicly documented. Where the risk actually sits:

| Component | Feasibility | Risk | Notes |
|---|---|---|---|
| STL read (ASCII/binary) | High | Low | `unpack "f<12 S<"` per facet. |
| Mesh repair (weld, normals, small holes, self-intersections) | High / Medium | Medium | Welding and normals are easy. Self-intersection repair is fiddly: rasterize with the non-zero winding rule so overlapping shells still slice correctly, rather than doing CSG. |
| Slicing / rasterization to 11520×5120 | High | Low | A scanline span rasterizer in C does a layer in tens of ms on 4 CPU cores (§6). |
| GOO encoder | High | Low–Med | Vendor spec is public. Risk is in machine-specific header fields, so we validate against a vendor-sliced reference file (§7). |
| Orientation | High (good) / Med (optimal) | Medium | Generate candidates and score them in code. The AI only weighs the subjective trade-offs (which face is cosmetic). |
| Hollowing + drain holes | High | Low–Med | Per-layer 2D distance transform plus Z-erosion. Cavity and suction-cup detection uses 3D connected components on a coarse grid. |
| Supports, "perfect, not overstated" | Medium | **High** | No published exact model exists. Achievable: *minimal for a calibrated resin model*, with every point justified. Needs a calibration print per resin (§8.4). This is the core R&D. |
| AI decisions (LLM/VLM) | Medium | Medium | Vision models are decent at "which side is the face of this figurine" and weak at metrology. So the AI only chooses between code-made options, always behind validators. |
| Performance on CPU, next to a busy inference server | High | Low | The C engine does a typical model in about a minute on a few cores (§6). It is niced, with a capped thread count, so it doesn't starve inference. |
| aicli integration | High | Low | aicli already has async jobs, file offering on the page, vision and an STL generator (`generate_3d` with `hollow_mm`/`drain_mm`). The slicer is the same pattern. |

The biggest unknown is not the code. It is the **resin physics constants**
(maximum unsupported cantilever, peel strength per contact). The plan handles
this with a generated calibration print and a photo that the VLM reads (§8.4).

## 3. Architecture

```
 browser (phone, Pi, laptop) ──► aicli web UI ──► session worker (chat loop, holds the API key)
                                                     │  chat model + vision (rocm-inference)
                                                     │  decides between steps, explains, asks the user
                                                     ▼
                         aicli tools (job => 1): slice_inspect · slice_plan · slice_export · slice_calibrate · slice_profile
                                                     │  loop::spawn, sandboxed child, no API key
                                                     ▼
                         stl2goo <stage> --job <project>/slices/<name>/ ...   → JSON on stdout
                                                     │
   ┌────────┬─────────┬──────────┬──────────┬──────────┬─────────┬──────────┬────────┐
   │ Mesh   │ Analyse │ Orient   │ Hollow   │ Support  │ Slice   │ Encode   │ Report │
   │ io/fix │ topo,   │ cand.gen │ EDT,     │ points,  │ raster, │ GOO,     │ HTML + │
   │        │ islands │ + score  │ drains   │ trees    │ AA      │ previews │ renders│
   └────────┴─────────┴──────────┴──────────┴──────────┴─────────┴──────────┴────────┘
          libstlslice (C, reference CPU path)  ──optional──►  stlslice-hip (/dev/shm zero-copy)
```

### 3.1 Division of labour

- **Engine (this repo)**: deterministic and reproducible. It makes candidates,
  scores, renders, the verify loop, the report and the `.goo`. It never talks
  to a model.
- **Harness (aicli)**: the chat model looks at the renders the engine wrote,
  using aicli's vision path (`image` for a vision chat model, or
  `look`/`ask_vision` with `AI_VISION_MODEL`). It picks a candidate, names the
  cosmetic and functional faces, and passes those choices back as tool
  arguments. The engine checks every argument (the candidate exists and is
  within X % of the best score, ids are real, values are inside profile limits)
  and refuses with a reason the model can act on.
- **User**: one look at `report.html` in the page's file view, then "ok" or an
  adjustment in plain words.

### 3.2 The tool flow in a chat

1. User: "print `dragon.stl` on the Saturn 4 in Elegoo 8K grey, 0.05 mm."
   (Or the STL comes straight out of `generate_3d`.)
2. `slice_inspect` (job) repairs and analyses the mesh, makes orientation
   candidates and renders `slices/dragon/renders/*.png`. It returns a summary
   table, the candidate ids, the hole/cavity list and the render names.
3. The model looks at the renders and calls
   `slice_plan(job, orientation=C7, cosmetic=[F3], keep_clear=[H1,H2], hollow=auto, wall_mm=2)`.
   That is hollowing, drain holes, supports, the verify loop and the report.
   The result has the numbers plus `report.html`, which aicli offers on the page.
4. The model writes 3 to 5 lines in the chat (what to expect and why) and asks
   for approval.
5. The user says "ok" or "no supports on the back". An adjustment is another
   `slice_plan` with changed constraints, and only the stages after the change
   re-run (cached by input hash).
6. `slice_export(job, plan_hash)` encodes `dragon.goo`. It refuses unless that
   plan exists, verified clean, and is the one in the report. aicli has no
   confirm step, on purpose (its PLAN.md lists tool confirmation as not
   wanted: the container is the sandbox). So the gate is in the flow: the
   model shows `report.html`, ends its turn, and calls `slice_export` only
   after the user says yes. `plan_hash` makes sure the exported plan is the
   reviewed one.

Calls a sub-agent makes go through the same tools, so a batch ("slice all STLs
in this folder") can run as sub-agents that each stop at the report.

### 3.3 Proposed layout

```
src/                   libstlslice: mesh, analyse, orient, hollow, support, raster, rle, goo, render (C99)
bin/stl2goo            CLI (Perl): inspect | plan | export | calibrate | decode | profile-check | replay  (JSON out)
hip/                   HIP kernels + stlslice-hip helper (x86 + ROCm only, optional)
lib/STLSlicer/         Perl: XS binding (STLSlicer.xs), Profile, Job, Report (HTML), CLI commands
aicli/                 the tool entries/patch for aicli (ai.pm table rows + handlers) and their tests
profiles/printers/elegoo-saturn-4.json, elegoo-saturn-4-ultra.json
profiles/resins/*.json
t/  t/data/            prove tests (Perl drives the C via the CLI and XS)
```

A job dir lives in the aicli project (`<project>/slices/<name>/`): `job.json`
(inputs, choices, hashes), per-stage blobs, `renders/`, `report.html` and the
`.goo`. aicli's Landlock sandbox already allows writes there, since it is the
workspace. `/dev/shm` is writable too. The HIP helper also needs
`AI_SANDBOX_WRITE=/dev/kfd:/dev/dri` and the devices in the container (§8.2).

## 4. Inputs: printer and resin profiles

Profiles are JSON, read in Perl (`JSON::PP`, core) and handed to the C engine
as plain structs through XS. `stl2goo profile-check` validates them. A resin profile has one block
per printer *family* (light source and pitch). The engine picks the matching
block or refuses.

**Printer profiles**: start with the **Saturn 4**, and keep the **Saturn 4
Ultra** as a second profile from day one so the differences stay data:

| Field | Saturn 4 | Saturn 4 Ultra |
|---|---|---|
| `resolution_px` | 11520 × 5120 | 11520 × 5120 |
| `pixel_um` (**non-square**) | 19 × 24 | 19 × 24 |
| `build_mm` | 218.88 × 122.88 × 220 | 218.88 × 122.88 × 220 |
| `release` | classic peel (FEP) | **tilt vat**, lower peel force |
| `heater`, `wifi` | to confirm | yes / yes |
| `machine_name_in_goo`, `goo_version`, preview sizes | from a vendor file | from a vendor file |

Plus `mirror`, `light_pwm_max`, `z_max_speed_mm_min` and `two_stage_lift`.
The peel model (§5.5) and adaptive lift (below) read `release`, so the Ultra
gets fewer supports and faster lifts from the same code.

**Resin profile**: a table keyed by layer height, because exposure depends on
the resin *and* the layer height. Some resins need much more time per layer,
and more again at thicker layers. Calibrated heights are used as they are.
Heights in between are interpolated (exposure grows roughly with
ln(thickness), which the Beer-Lambert cure-depth model `Cd = Dp·ln(E/Ec)`
predicts), and an interpolated value is marked "uncalibrated" in the report.

| Field | GOO field / use |
|---|---|
| `layers[h].exposure_s` | common exposure time at layer height *h* |
| `dp_mm`, `ec_mj_cm2` (optional) | cure-depth model from the TDS, used for interpolation and sanity checks |
| `bottom.layers`, `bottom.exposure_s`, `bottom.layer_height_mm` | **base adhesion**: the first layers are cured much longer (often 8–15× normal), and can be **thicker** |
| `transition_layers` | GOO transition layers (exposure ramps from bottom to normal) |
| `wait_before_exposure_s`, `wait_before_lift_s`, `wait_after_lift_s`, `wait_after_retract_s` (+ bottom variants) | rest times (viscous resins need longer settle) |
| `lift_mm`, `lift_speed`, `lift2_mm`, `lift2_speed`, `retract_mm`, `retract_speed`, `retract2_*` (+ bottom) | two-stage motion |
| `light_pwm`, `bottom_light_pwm` | intensity |
| `aa_level`, `grey_levels`, `blur` | anti-aliasing |
| `density_g_ml`, `price_per_kg`, `currency` | volume/weight/cost in the header and report |
| `viscosity_mpas`, `temp_min_c` | affects wait times and the warm-up warning |
| `xy_shrink_pct`, `z_shrink_pct` | dimensional compensation |
| `bottom_xy_comp_mm`, `hole_comp_mm` | elephant foot and small-hole closure compensation (the elephant foot is built since 2026-12-24: resin family `bottom.xy_comp_mm`, default none) |
| `cantilever_max_mm`, `overhang_min_deg`, `island_min_area_mm2` | **support model**, from calibration |
| `tip_strength_n_per_mm2`, `peel_stress_kpa` | **support sizing**, from calibration |
| `post_cure_min`, `wash` | report only (not in GOO) |

Thicker bottom layers: GOO stores an absolute Z per layer, so thicker base
layers are expressible (Z steps of e.g. 0.1 mm for the base, then the normal
height). Whether the Saturn 4 firmware honours per-layer Z that differs from
the global thickness has to be **verified with a test print** before it
becomes the default. Until then, "thicker" means a thicker raft made of normal
layers with bottom exposure.

Per-layer overrides: GOO stores exposure and lift values **per layer**. We use
this for *adaptive lift*. Layers with a large cross-section, or a sudden area
jump, get a slower and higher first lift. Small layers move fast. That cuts
print time and failures without adding supports.

## 5. Pipeline stages

### 5.1 Mesh ingest and repair
**Built 2026-12-25** (`src/check.c`, `lib/STLSlicer/Mesh.pm`, at inspect):
weld on a 1 µm grid; degenerate and duplicate triangles and zero-thickness
inner walls dropped (counted only: they do not change the print), except
that a face given twice, once each way, on the surface keeps one copy (the
pair would print as a hole: a box with one side doubled so slices almost
empty); open and
non-manifold edges counted; each shell's faces made to agree (the larger
side wins); gaps up to 2 mm around closed with a fan, longer ones a plan
risk; nesting by vertical-ray winding of 9 test points: a root shell faces
out, a child keeps its relation to its parent (cavity or nested solid), a
shell only partly inside another is a root (an inside-out overlapping solid
is turned). A repaired copy (`part<i>.stl` in the job dir, its source
recorded) is used only when a repair changes the print; the report says
what was repaired. Units: a part under 5 mm (or over 1 m) gets a hint with
the scales (inch, cm, m; 0.1 mm, µm) and whether each fits; the part's
`scale` (or `inspect --scale`) applies one. The whistle: 1042 degenerate,
16 duplicate, 121 inner pairs, 333 non-manifold edges and one doubled
surface face, so it is repaired (7 pixels differ in 4 of 1963 layers, still
c0). Limits: 3 M triangles; nesting is skipped past 2000 shells (facing left
as given, a problem line says so). As planned:
- Parse ASCII/binary STL and weld vertices (quantized hash, ε = 1 µm).
- Build half-edges. Report non-manifold edges, boundary loops, flipped normals
  and degenerate triangles. Fix orientation per shell, and close small boundary
  loops (ear clipping) when they are below a size threshold. Anything bigger is
  flagged in the report and never silently invented.
- Unit sanity: if the bounding box suggests inches or metres, the AI is asked
  with the dimensions as context, the answer is checked for plausibility, and
  the report mentions it.

### 5.2 Analysis (orientation-independent)
- **Shells** (connected components) and **genus** from Euler characteristic
  (V − E + F = 2 − 2g per closed shell). Genus > 0 means through-holes, which
  are *design intent* and are kept.
- **Inner shells** (a shell inside another one, with normals pointing inward)
  are enclosed cavities. They are candidates for drain holes, or the model was
  meant to be hollow already.
- **Feature tags** for the AI and the support stage: thin walls (< 2 × pixel
  pitch × safety), small holes (closure risk), pins, threads (helical patterns),
  large flat faces.

### 5.3 Orientation
**Built (M3, 2026-12-22)**: `src/orient.c`, `lib/STLSlicer/Orient.pm`,
`stl2goo orient`, `slice --orient auto|cN [--cosmetic SIDE]`.

1. **Candidates** (about 20–26 per part, deduplicated by the direction that
   faces down, within 1°): as given; the five other axis sides down; up to 6
   large flat faces lying on the hull (contact area ≥ 1 mm²); tilts of 30° and
   45° about x and y, upright and upside down. Each is stored as
   `rotate [rx, ry, 0]` (exact for multiples of 90°), so a pick can go
   straight into a scene file.
2. **Engine measures** (coarse voxel grid built with the real rasterizer;
   cell from the part's diagonal, ≥ 0.25 mm, ≤ 8 M cells; ~0.1–0.4 s per
   candidate):
   - islands (new solid with nothing below);
   - cantilever reach per layer: new solid more than **3.0 mm** from the solid
     below is unsupported (the whistle printed with 2.6 mm);
   - shallow overhang: compared with the layer 2 mm lower, solid further out
     than 2 mm × cot 25°. Flagged above **1000 mm²** (the whistle: 474 mm²);
   - roofs over pockets within 1 mm of the plate (reported, low weight);
   - suction cup area per layer (the plate is a wall), cup volume, peak peel
     load (solid + cup), trapped resin (air with no path to the sides or the
     open top);
   - base area, height (→ layers and time), overhang and ceiling areas from faces.
3. **Judgement in code** (`Orient.pm`, weights and thresholds in `%W`/`%T`,
   to be calibrated by §8.4): flags `needs_supports`, `needs_drains`,
   `weak_base` (base < 10 % of the peak load), `large_ceiling`, `suction`; a
   score (lower is better, hours × 10 plus penalties); `printable_now` =
   no supports, no drains, no weak base. `auto` takes the best printable-now
   candidate until M4/M5 exist, and refuses (listing the top candidates) when
   there is none. Every slice reports each part's risks as warnings.
4. **AI step** (in aicli, M2): `stl2goo orient --renders DIR` writes one PNG
   per candidate. The VLM looks at them and returns `cosmetic` sides (e.g.
   the cover's spider relief on +z) and a pick with a reason. The engine
   removes candidates that turn a cosmetic side within 60° of down, checks
   that the pick is a candidate, and the report shows the reason.

Results on the reference parts: the whistle and the maze stay as given
(their real prints), the maze cover flips cap-down (as given, its cap would
close over a plate-sealed cavity and trap ~109 ml). With `cosmetic +z` the
cover has no supportless orientation, so it waits for M4, which matches
Lychee's tilted, supported choice.

Built since (2026-12-23), with cosmetic sides: candidates that keep them up
are ranked by score plus a layer-line cost per side (0 facing up or as a
vertical wall, most at 45°, more leaning down); each placed part lists
`cosmetic_tilt`; a thinner calibrated layer is advised when a side leans.
With `supports auto`, `orient auto` moves on to the next such candidate when
supports cannot fix the first or put tips on a cosmetic side
(`orient_skipped`). The maze cover with +z, +x, -x cosmetic (snowflake,
tree, stocking): c14, tilted 45° about x, 8 supports on the open end's rim.

Since 2026-12-25: 48 golden-spiral directions over the sphere (each kept
15° from the candidates before it, so no direction is more than about 20°
from one), then the best 3 tilted ±8° about x and y (`refined`), evaluated in
`STL2GOO_THREADS` threads (`ss_orient_eval_many`, the same numbers for any
count); the earlier ids stay as they were. The score adds the staircase
(`stair_mm2`: sloped faces projected on the plate, × layer / 2 as volume) and
small holes (≤ 3 mm) printed across the layers (`side_hole_mm`: length ×
sine of the tilt). Weights are initial values until prints calibrate them.
Holes at an angle (since 2026-12-25): the part is still cut across x, y and
z, but a hole's sections are followed along the line they make; from 5
sections on a straight line (within a quarter of the size) that line is its
direction (`dir`, `tilt_deg` from the nearest axis), its size and length are
those across its own axis, and a hole seen from two axes is kept once.
Shorter runs keep the axis and must stay put, as before (a sliver seen from
two sides is not a hole).

### 5.4 Hollowing, drain holes, suction cups
**Built (M5 v0, 2026-12-22)**: `src/hollow.c`, `lib/STLSlicer/Prepare.pm`,
`plan` with `hollow: auto|yes|no`.

- Hollow: voxel grid (cell from the diagonal, ≥ 0.25 mm), exact Euclidean
  distance of each solid cell to air (separable squared DT), cavity = deeper
  than the wall (2 mm, resin profile `hollow.wall_mm`), pieces < 1 ml dropped.
  The cavity is an inward-facing shell added to the part, so
  the rasterizer's non-zero rule subtracts it (no CSG), and support columns
  inside it still print. The inner roof is held by internal supports from the
  normal support planner, or, since 2026-12-23, by a lattice (below).
  Since 2026-12-24 the shell is smooth (surface nets): one vertex per dual
  cell, at the mean of the points where its edges cross the wall depth
  (interpolated on the distance field, 1/32 cell), so the wall no longer
  steps by a cell. The depth counts half a cell for the part's own surface
  (wall + 0.5 cells), so walls come out at or a little above `wall_mm`; the
  cavity's sharp edges are bevelled by about half a cell (more wall, never
  less). `cavity_mm3` is the volume the shell takes out. A 60 mm sphere on
  0.52 mm cells: the 2 mm wall measures 1.89–2.27 mm (mean 2.16), where the
  voxel faces gave 1.35–2.39 mm.
- Offer: every plan computes solid and hollow resin; auto hollows when the
  cavity saves ≥ 10 ml and ≥ 25 % of the part.
- Drain holes: on the prepared part in plate coordinates, air with no path to
  the sides or the open top (the plate is a wall) is enclosed; each piece
  ≥ 0.5 ml gets a drain on its lowest layer (on the floor) and a vent on its
  highest (under the roof), each the shortest way through the wall, the hole
  fully opening into the cavity, sides first, down only where the air below
  is open (lifted parts), never with a support in front of the exit. Ø 3 mm
  (`drains.hole_d_mm`). Cut as cylinders from each sub-row span by the
  rasterizer, in the slice and in the checks. Closed voids in the input get
  holes too; openings that already drain need none.
- Since 2026-12-23: holes leave through a cosmetic side only when there is no
  other way out (`drains.avoid`, reported). A cups mode of the same planner
  finds suction cups (air open only toward the vat while it prints) and puts
  one hole at each cup's floor: the `vent` proposal for own designs (M11).
- Lattice (since 2026-12-23): cavity cells within 0.75 mm of the lines
  x − sx·z ≡ 0, y − sy·z ≡ 0 (mod 10 mm), sx, sy = ±1, are solid again; the
  distance² from a line along (sx, sy, 1) is u² + v² − (sx·u + sy·v)²/3 with
  u, v the offsets to the nearest line. Struts lean 54.7° from level and
  meet at nodes every 10 mm, so the roof is held at least every ~7 mm and
  the struts themselves have no overhang past 35° from vertical. Grid and
  strut Ø are `hollow.lattice_mm` / `lattice_d_mm`; drains run after it, so
  the holes still find the cavity. Auto: only when the plain plan needs
  ≥ 20 supports inside (`$LATTICE_MIN`), kept only when clean.
  Since 2026-12-24 it follows the roof: a strut (a run of a line through the
  cavity) is kept only when its top end is further than
  `hollow.lattice_roof_mm` (0.75 mm) from solid in its last layer, i.e. it
  meets a roof and not a wall.

The design below is the target; what v0 leaves out is listed under M5 in §10.

- Hollowing is **always offered**: every plan is computed solid and hollow,
  and the report shows both. The default pick is hollow when it saves more
  than a threshold of resin or peel area. Drain and vent holes come with it.
  Wall thickness comes from the resin profile (typical 1.5–3 mm).
- Method: per-layer 2D Euclidean distance transform (EDT) of the cross-section,
  erode by the wall thickness, and intersect with the layers within ±wall/Δz in
  Z. That approximates 3D erosion without a 48-gigavoxel grid. Optional
  internal lattice for large flat roofs.
- **Cavity and cup detection** (prototype: `proto/goo-cups.c`): air on a
  coarse voxel grid (≈0.15 × 0.19 × 0.12 mm) in print order. At each layer *n*,
  flood air from the outside through layers ≤ *n* only. Air in layer *n* that is
  not reached is a **suction cup**: a cavity sealed toward the plate, open only
  toward the FEP. Its area adds to the peel load at every lift, and its resin
  does not exchange with the vat. **The build plate counts as a wall**, so a
  hollow part standing open-side down on the plate is a cup until something
  vents it. Air never reached by the end is trapped resin. Fixes, cheapest
  first: lift the part off the plate on a few supports so the opening faces
  the vat, reorient (fed back to §5.3), or add a vent hole.
- Drain holes: at the lowest point of each cavity relative to the plate (where
  resin drains when the part is removed) plus a vent, Ø ≥ 2–3 mm. They are
  placed on non-cosmetic faces, outside support contact zones. **Existing
  openings that already drain a cavity count, and no new hole is added.**
- Holes are cut as a boolean on the raster (per-layer circle mask), not on the
  mesh. That avoids mesh CSG.

### 5.5 Supports (the core R&D item)
**Built (M4 v0, 2026-12-22)**: `src/support.c`, `lib/STLSlicer/Support.pm`,
`plan` with `supports: auto`.

- Planning grid: cell max(0.5 mm, diagonal / cbrt(8M)), the part in its print
  orientation. Per layer, what holds a cell is solid or a support column in
  the layer below; cells further than 3 mm from that (3-4 chamfer) get tips,
  islands being the case with nothing in reach. Long shallow overhangs (< 25°
  over 2 mm) get tips only when the part is over the 1000 mm² flag. Greedy
  cover: at the first uncovered cell in scan order, the tip goes to the cell
  within 0.7 × reach that covers most uncovered cells; it touches the
  underside of its solid run, and its foot is the plate/raft or, when the part
  is below, the part (flagged in the report: it marks that surface).
- Lift: on the plate first (only roofs within 1 mm of the plate are left as
  pockets); if the check is not clean (weak base, trapped resin, still
  unsupported), lifted 5 mm (whole cells) on a raft, with the whole bottom
  layer on tips and at least `peak load × 0.002 / tip area` tips on the raft
  (more spread farthest-first over the underside). Lifting also vents a
  cavity that the plate would seal.
- Geometry: base cone Ø3 → shaft Ø1 → tip cone Ø0.4, 0.2 mm into the part;
  a smaller foot on the part; raft 1 mm, the convex hull of the bases + 2 mm,
  its edge sloped in 1 mm at 45° (`raft_chamfer_mm`) so a scraper gets under it.
  Closed 12-sided shells in the part's winding, unioned by the rasterizer.
  Since 2026-12-24 supports to the raft or plate within 6 mm (`merge_mm`)
  share a trunk, up to 4 (tree supports), each going in at 45° below its tip.
- Verify: the orientation measures of part + supports on the planning grid
  (`ss_support_check`); the plan is clean only with no islands, nothing
  unsupported, no trapped resin and no weak base.
- Since 2026-12-23: tips and on-part feet are snapped onto the exact mesh
  (vertical rays), and the touched face's normal is kept to count tips on
  cosmetic sides. Shafts and bases are checked for 0.3 mm clearance from the
  part. A support that would stand on the part goes aside at 45° below its
  tip cone to a column down to the raft or plate when there is a way (up to
  10 mm, `route_max_mm`). A tip too short to build no longer counts its
  neighbours as covered.

The design below is the full target; what v0 leaves out is listed under M4 in §10.

Principle: **support what would actually fail, and nothing else.** Analysis
works layer by layer on the final raster, not on face angles:

1. **Islands**: a connected component in layer *n* that does not touch layer
   *n−1*. Always needs support.
2. **Cantilever growth**: for each layer, the pixels that are farther than
   `d = f(layer_height, overhang_min_deg)` from the previous layer's solid are
   "new unsupported". Accumulate per region the length and area of the
   unsupported overhang across layers. When it exceeds `cantilever_max_mm`
   (calibrated per resin and layer height), place supports on a grid that
   covers the excess.
3. **Peel load**: per layer, estimate peel force ≈ area × `peel_stress`
   (lower with a tilt vat). Check that the supports *plus* the attached model
   can carry the load at their narrowest cross-section. If not, first add tip
   diameter, then more points.
4. **Self-supporting overhangs** at shallow angles, with cumulative cantilever
   below the limit, get **no** support. This is the main difference from other
   slicers.
5. Structure: cone tip (contact Ø from the load), shaft, optional branching
   (merge nearby shafts going down, like tree supports), base cone, raft with
   chamfered edge. Model lift height from the profile (default 5 mm).
   - Route each shaft straight down (raycast against the mesh BVH). If blocked,
     branch around the obstacle. As a last resort, use a model-to-model support,
     which is flagged in the report because it marks the surface.
   - Avoid cosmetic faces and functional features (holes, threads, mating
     faces) from §5.3. If that is impossible, add the support and explain why.
6. **Verify** by re-slicing with supports, re-running steps 1–3, and iterating
   until there are no unsupported islands or over-limit cantilevers, with
   margin for the bottom/transition layers.
7. Pre-supported input (support geometry already present, detected as thin
   pillars to the plate, or a `--presupported` flag): skip 5.5 and still verify.

"Perfect" with honest wording: minimal *for the calibrated model*. The
calibration loop (§8.4) is what makes it right for a given resin, and the job
log lets us tune the model when prints fail.

### 5.6 Slicing
- Per layer: intersect the active triangles (sorted by z-min, sweep line) with
  plane z, then build an edge list.
- **Scanline span rasterizer** with the non-zero winding rule, at 4 sub-scanlines
  × horizontal exact-coverage AA. It accumulates coverage straight into an
  8-bit row and feeds the RLE encoder. A full 59 MPx frame is never built unless
  a stage needs one (hollow/EDT, which uses a downsampled frame).
- Non-square pixels (19×24 µm): scale X and Y separately. Mirror from the profile.
- Apply XY shrink compensation, bottom-layer elephant-foot compensation and
  small-hole compensation as 2D offsets of the edge list before rasterizing.

### 5.7 GOO encode
See §7. Also generates the two RGB565 previews (116×116 and 290×290) with the
software renderer, and fills in time, volume, weight and cost estimates.

### 5.8 Review and approval (the single human check)
`<project>/slices/<name>/report.html` is one self-contained file (renders
inlined as PNG data URIs, no scripts needed), which aicli offers on the page
like any other file. It contains:
- renders: chosen orientation, support map coloured by reason (island,
  cantilever, peel), hollowing cut-away, drain holes, layer-area plot
- the **why**: the model's rationale (passed in as a `slice_plan` argument)
  plus the engine's numbers behind it ("rotated 35° about X: 41 supports
  instead of 112, none on the face; cup in the base avoided")
- risks: thin walls, holes that may close, max peel layer, model-to-model
  supports, unit guess, uncalibrated exposure
- the expected result: time, resin ml/g/cost, post-cure from the resin profile
- the **hollowing offer**: solid vs hollow resin use and time, side by side,
  with the drain holes that hollowing would add (§5.4)
- the plan hash that `slice_export` needs

Approve, reject or **adjust in plain language** ("no supports on the top",
"add a 2 mm drain hole at the back") happens in the chat. The model turns
that into `slice_plan` constraints, and the affected stages re-run.
Nothing is written as the final `.goo` until then.

### 5.9 Multi-part plates (several STLs, one print)
One print pass often holds several parts: the two halves of a puzzle box, a
part and its lid, or several copies. Lychee did this for the maze puzzle
(`kerst_puzzle_dooske.goo`: the maze upright on the plate, the cover tilted
about 40° on supports). One `.goo` holds one print, so all parts go into one job.

- **Input**: a list of parts, each an STL with `copies` (default 1) and an
  optional fixed `rotation` and `at` (X,Y). The CLI takes repeated
  `--stl A --stl B` or `--scene scene.json`. `job.json` records the list, and
  the order in the list is the processing order, so the output is deterministic.
- **Per part, not per plate**: repair, analysis, orientation, hollowing,
  drains, supports, raft, cup and island checks all run on each part on its
  own. Each part keeps its own holes (hard rule 5) and its own support reasons
  (hard rule 6).
- **Layout**: deterministic 2D packing of each placed part's footprint, which
  includes supports, raft and any overhang a tilted part has beyond its base.
  Keep a minimum gap (default 3 mm, in the profile) and a margin from the
  plate edges. A 3D collision check runs on a coarse voxel grid, because tilted
  parts lean over their footprint. Manual `at` positions are checked the same
  way; an overlap is refused with the reason and a suggested position.
- **One set of layer settings**: GOO has one exposure, lift and wait per
  layer, so every part uses the same resin and layer height. Bottom layers
  apply to whatever touches the plate (a part's own base or its raft). The
  layer count is set by the tallest part.
- **Load is summed**: the verify pass checks the plate's total peel load per
  layer (solid area plus suction-cup area of every part). If the parts' peaks
  coincide, it can choose another candidate orientation for one part.
  (Maze job: about 700 mm² from the upright maze plus up to 1670 mm² from the
  tilted cover, so about 3100 mm² at its peak.)
- **Slicing**: the rasterizer already rasterizes the union of all triangles
  with the non-zero winding rule (tested with overlapping boxes), so the
  placed parts and their supports are sliced as one triangle set. No new
  raster code is needed.
- **Report**: one section per part (orientation, supports, risks, resin and
  cost) plus a combined plate view, total resin and print time.
- **Collision check**: since 2026-12-24 each part's exact xy footprint (its
  projection on a 0.5 mm grid, with its raft), the placed ones grown by the
  gap; a spot whose bounding box is clear is taken without it, so only
  shapes that nest pack differently. If nearest-the-centre leaves a part
  without room, the parts are laid out again in rows from the corner. M1b
  compared bounding boxes. The 3D check for parts that lean over their
  footprint is still open (the footprint is the full projection, so it is
  conservative).
- **Lesson from the maze job**: "as placed" is not safe for parts with a
  closed end. The cover as given (open end down) closes its cap over a
  plate-sealed cavity, trapping about 109 ml. Until M3 picks orientations, the
  cup check (`proto/goo-cups.c`, M5 in the engine) is the guard, and the
  scene's `rotate` is the fix.
- **Parity test**: slice the maze and the cover at Lychee's placements and
  compare per part with `kerst_puzzle_dooske.goo` (the upright maze is already
  at IoU 0.995 from a one-part slice).

## 6. Performance estimate

Saturn 4 frame: 11520 × 5120 = 59 MPx. At 0.05 mm, a 60 mm tall model is 1200
layers (the full 220 mm is 4400).

| Step | CPU, 4 cores (x86; ARM later) | x86 + gfx1151 (HIP) |
|---|---|---|
| Span raster + RLE per layer (~5k segments, ~20k sub-scanlines) | ~10–60 ms | ~2–5 ms |
| 1200 layers | ~0.2–1.5 min | ~5–10 s |
| Coarse orientation scoring (200 candidates) | ~1–3 min | ~10 s |
| Hollow (EDT at 1/4 res, 1200 layers) | ~1–5 min | ~10–20 s |
| Support verify iterations (3–5×) | ~1–5 min | ~20–40 s |

These are back-of-the-envelope figures, to be measured in M1.

Memory: stream layer by layer, inside a hard budget (default 2 GB). Peak is a
few full-res frames (≈60 MB each) plus the mesh and a coarse voxel grid. That
matters on the Strix Halo, where rocm-inference holds most of the 128 GB.
Output `.goo` is typically 20–300 MB.

Sharing the box with inference:
- CPU: threads capped (`STL2GOO_THREADS`, default 4, at most 64; built
  2026-12-23), `nice 10` (`STL2GOO_NICE`, built 2026-12-23), and
  per-layer work so a job can be paused or cancelled at once (aicli's job
  cancel kills the child).
- GPU: opt-in (`--gpu`). The helper allocates small buffers (one layer batch,
  ≤256 MB), never pins the whole mesh grid, and exits after the job. If
  `hipMalloc`/`hipHostRegister` fails, it falls back to CPU and the result says
  so. Running it next to a model on the same GPU costs inference some
  throughput, so the CPU path stays the default.

GPU path: `stlslice-hip` reads a `/dev/shm` buffer of triangles and job
parameters, and writes layer RLE or EDT results to another `/dev/shm` buffer
(`mmap` + `hipHostRegister`, no `hipMemcpy`, as in rocm-hip). The CLI starts it
and reads the results. No ROCm linkage in libstlslice, so builds without ROCm
stay clean. A CPU-vs-GPU equivalence test is required.

## 7. GOO format (Elegoo)

**Verified** against a real Saturn 4 file (Lychee 8.0.3, 1963 layers, printed
fine). The full field table with offsets is in
[docs/goo-format.md](docs/goo-format.md). `tools/goo-dump.pl` decodes a file,
checks every checksum and pixel count, and is the oracle for our encoder.
UVtools (AGPL) is not needed as a reference any more.

What reading the real file changed or added:
- RLE run length is `(extra bytes) << 4 | low nibble`. The nibble holds the
  *low* bits, not the high bits as I first wrote.
- Delta chunks (`10`): bit 5 = subtract, bit 4 = one length byte follows,
  low nibble = delta. Anti-aliased edges are mostly delta chunks.
- Checksum = `~sum(RLE bytes) & 0xFF`, confirmed on all layers.
- Saturn 4: **y mirror = 1**, x mirror = 0. Printer name and type are both
  `Elegoo Saturn 4`.
- Transition layers ramp exposure linearly: step = (bottom − normal) /
  transition, so the last transition layer is already at normal exposure.
- Every layer carries its own exposure, waits and motion, so adaptive lift
  (§4) needs no format tricks.
- Lychee writes the volume field in mm³ (lit pixels × voxel volume), not ml.
- The header is a fixed 195 477 bytes for V3.0. The layer content offset
  field points right after it.

Still to verify on the printer: per-layer Z steps that differ from the header
thickness (thicker bottom layers), and how strict the firmware is about the
name strings. We will write our own software name.

The encoder keeps one field table (C struct plus a Perl `pack` table for the
tests), with offset unit tests generated from docs/goo-format.md.

## 8. AI integration (through aicli)

### 8.1 Principle
The engine is deterministic and has no model client. All judgement sits with
aicli's chat model, which sees the tool results and the renders and passes
its decisions back as **typed tool arguments**. The engine validates them:
ids exist, the candidate is within tolerance of the best score, and values are
within profile limits. A refusal names the reason and the valid options, so
the model can correct itself in the next call. Each decision is stored in
`job.json` with the model id, so `stl2goo replay <job>` rebuilds the same
`.goo` with no AI. Every argument also has a deterministic default, so the
tools work for a model that decides nothing (and in tests).

### 8.2 The aicli tools
All are `job => 1`: they answer `job Jn started` at once, aicli delivers the
result when the child ends, and the files they write are offered on the page.

| Tool | Arguments (typed) | Does | Result |
|---|---|---|---|
| `slice_inspect` | `stl` (one path, or a list of parts with `copies`, §5.9), `printer`, `resin`, `layer_mm`, `name` | repair, analyse, orientation candidates, renders | summary, candidates table, holes/cavities, render file names |
| `slice_plan` | `job`, per part: `orientation`, `cosmetic[]`, `keep_clear[]`, `hollow` (auto/yes/no), `wall_mm`, `drains[]`, `supports` (auto/none/presupported), `notes` (the model's rationale for the report); plate: `layout` (auto, or `at` per part) | hollow, drains, supports, verify, report | numbers, risks, `report.html`, `plan_hash` |
| `slice_export` | `job`, `plan_hash` | encode GOO and previews | `name.goo`, size, time, resin |
| `slice_profile` | `action` (list/printer/resin/new/datasheet; datasheet takes `path` and `url`, aicli 76dbd11), `id`, `from`, `data` (JSON), `replace` | profile listing, one profile, or a new resin: stl2goo validates every value and every printer/layer before it writes (built: not a job) | the refusal with its options, or the stored profile and warnings |
| `slice_calibrate` | `printer`, `resin`, `layer`, or `job` + `cantilever_mm`, `pin_d_mm`, `hole_d_mm`, `slope_deg`, `island_mm2` (v2 plates), `wall_mm` (v3), `plate`, `notes` (after the photo) | make the calibration plate, or write the measured constants (built: a job) | the plate's `.goo` and report, or the changes written to the resin |

Tool code in aicli (confirmed against aicli `main` b5ca85e): each tool is a
row in `$tools::TOOLS` with `job => 1`, plus a handler named after its tag
(`slice_inspect_XXXX`). The handler checks its arguments, puts every path
through `tools::_path()`, and returns
`tools::_run(sub { exec {$prog} @argv or die ... })`. With `$tools::ASYNC`
set, that is a `tools::job`, which `jobs::start` runs through `loop::spawn`.
The model to copy is `convert_5d1a` / `_magick_run`, the only job that runs a
local program. No shell, and the result is the CLI's JSON turned into text.

What the patch has to add or change in aicli (items 1 and 2 are on aicli
`main` since c53174a, 2026-12-22):
1. **Timeout** (done in aicli): a job row can set `timeout => SECONDS`, and
   `AI_<TOOL>_TIMEOUT` overrides it (e.g. `AI_SLICE_EXPORT_TIMEOUT`, 0 = no
   limit). Without either, a job gets `AI_TOOL_TIMEOUT` (120 s). Our rows set
   e.g. `timeout => 1800` for `slice_export`. Test: aicli `t/203_job_timeout.t`.
2. **Several files per call** (done in aicli): after the main text, a result
   may list files with `[aicli file] RELATIVE/PATH` lines, one per line.
   `tools::offered_files()` offers each one, in order and once, after checking
   it is an existing file inside the project. The model still sees the lines;
   the page hides them. The job record keeps them all in `files`. A tool in
   `%tools::WRITES` / `%NAMED_BY_RESULT` still has its `wrote NAME:` file
   offered first. So a slice tool returns `wrote slices/x/report.html: ...`
   plus `[aicli file] slices/x/renders/view_01.png` and
   `[aicli file] slices/x/x.goo`. Test: aicli `t/204_multi_files.t`.
3. **Progress** (built 2026-12-25, aicli 7e0e954): `stl2goo inspect|plan|export
   --progress` writes `progress: ...` stage lines on stderr (no `{`: aicli
   reads stdout and stderr from one pipe); aicli's `loop::spawn` takes an
   `on_output` callback and shows the newest line as the running job's
   progress (jobs panel, job detail, the job tool's line).
4. **GPU** (only for `--gpu`, not built yet): `AI_SANDBOX_WRITE=/dev/kfd:/dev/dri` (opening
   a device read-write needs write rights; Landlock there does not restrict
   ioctls), and the `agent` service in `docker-compose.yaml` needs
   `devices: [/dev/kfd, /dev/dri]` and the video/render groups.
   `/dev/shm` is already writable.

aicli has no plugin mechanism: tools live in package `tools` in `ai.pm`. A
separate module would also need a `COPY` line in the Dockerfile (`t/106`
checks it). The patch was developed and tested in this repo's `aicli/` folder
and is on aicli `main` (1486867, d6f834e).

### 8.3 Where the model's judgement is used (all requested roles)
| Role | How in aicli | What the engine checks |
|---|---|---|
| Orientation and support intent | looks at `renders/*.png` (`image` or `look`), reads the candidates table | the candidate id is real and within tolerance; face ids exist |
| Resin settings from a datasheet | finds the one TDS for the run (`search`), saves it (`fetch` with `output`), reads it with `slice_profile datasheet` (each value with its line) or a bottle photo, writes profile JSON | `slice_profile check`: schema, safe ranges, Beer-Lambert plausibility; marked "needs calibration" |
| Natural-language front end | it is the chat itself: "print this hollow at 0.05 in 8K grey" | profile names exist; values in range |
| Failure/risk review | reads the plan result plus the layer-area plot and cut-away renders, then explains or adjusts | — (advisory) |
| Calibration reading | looks at the user's photo of the calibration plate | the survived set is consistent (monotonic lengths) |
| Report prose | `notes` argument of `slice_plan` | length cap; stored as text, escaped in HTML |

aicli has no skills. The flow (§3.2) goes in two places the model always sees:
the **tool descriptions**, and the slicing project's **AGENTS.md**
(`AI_PROJECT_FILE`, put into a new session's system prompt). The rules are:
look at the renders before planning, show the report and end the turn before
exporting, and explain choices with the engine's numbers, not made-up ones.

Vision path: if the chat model lists `vision` in rocm-inference's
`/v1/models`, the model uses `image` on the renders. Otherwise it uses `look`
(one picture, one question, to `AI_VISION_MODEL`). aicli sends tool schemas
without `strict`, so constraining tool arguments to their schema is up to
rocm-inference: worth adding there.

A standalone **MCP server** (`stl2goo-mcp`, stdio JSON-RPC) with the same
five tools can be added later for other harnesses. It is a thin wrapper
around the same CLI.

### 8.4 Calibration loop (how "perfect supports" becomes measurable)
`slice_calibrate` generates a test plate. It is printed once per resin and
layer height (and once per release type: Saturn 4 peel vs Ultra tilt), and
contains:
- cantilevers of increasing length at several overhang angles
- unsupported islands of increasing area, and pins of decreasing diameter
- holes and bosses of decreasing diameter (for hole/XY compensation)
- an exposure matrix: regions with different grey levels in one layer (the
  effective dose scales with pixel intensity), plus Z bands with different
  per-layer exposure times, which GOO allows

The user uploads one photo. The model reads which features survived, the user
confirms in one sentence, and `slice_calibrate` writes the constants into the
resin profile. This turns "the slicer guesses" into "the slicer knows your
resin".

### 8.5 Suggested models for rocm-inference
The slicer adds **no model of its own**. It needs the chat model that aicli
already uses to be good at tool calling **and** at reading pictures. With
rocm-inference holding most of the 128 GB, pick one main model plus at most
a small vision helper.

What rocm-inference needs for this: OpenAI-style chat with **native tool
calls** (grammar-constrained tool arguments make them much more reliable),
**image parts** (a vision encoder/mmproj), streaming, ≥32k context, a fixed
seed, and a model list that reports the `vision` capability (aicli reads it).

| Role | Suggestion | Why |
|---|---|---|
| Main chat model with vision (one model does it all) | **Qwen3-VL-30B-A3B-Instruct** (or Thinking) | MoE with 3B active: fast on UMA bandwidth, strong tool calling, good at renders and photos, ~18–20 GB at Q4 |
| Bigger vision option | **GLM-4.5V** (106B-A12B) | better visual reasoning, ~65 GB at Q4; fits next to little else |
| Text main model, if you prefer one | **gpt-oss-120b** (native MXFP4, which matches your FP4 work) | strong tool use and reasoning, no vision, so pair it with a vision helper |
| Vision helper (`AI_VISION_MODEL`, for a chat model without vision) | **Qwen3-VL-8B-Instruct**, or Qwen3-VL-4B | small, good OCR (datasheets, bottle labels) |
| Document parsing (optional) | granite-docling-258M | tiny, turns TDS PDFs into clean tables |

**Supports need no extra model.** Support points come from the engine
(islands, cantilevers, peel load, suction cups; hard rule 6), because they
must be traceable and the same every time. No open model generates resin
supports well enough to trust, and one that did would break both rules. The
chat model's part in supports is judgement on engine output: pick an
orientation from the rendered candidates and their numbers (support count,
cup area, peak load), mark cosmetic faces and keep-clear areas on renders,
explain the report, and read photos of failed or calibration prints. That is
the vision chat model above. Later, if the calibration loop (§8.4) collects
enough survived/failed supports, a *small learned risk model* (for example
gradient-boosted trees over engine features, a few kB, evaluated in C) could
tune the margins. It would be trained on our own prints, not downloaded, and
is not needed for M4.

**What rocm-inference serves with vision (2026-12-22)** and the role for each:

| Role | Model | Why |
|---|---|---|
| Main chat + vision: orientation pick, cosmetic sides, datasheets, report, failure photos | **qwen4-35b-a3b** | newest MoE with ~3B active: fast on UMA bandwidth, leaves memory for the rest |
| Fallback main (same class) | Qwen3.6-35B-A3B-ROCMFP4 | known-good older MoE if qwen4 misbehaves on tool calls |
| Second opinion on hard calls (failure review, ambiguous cosmetics) | Qwen3.8-27B-Q4_0_ROCMFP4_FAST or gemma-4-26B-A4B-it | a dense 27B is slower but stronger per token; gemma is a different family, so its errors are less correlated |
| Vision helper (`AI_VISION_MODEL`) for a non-vision chat model | Qwen3.5-4B-ROCMFP4 | small and quick for `look` |
| Not for this work | Qwen3.5-0.8B (too small for judgement), medgemma (medical) | |
| Unknown | Qwen3.8-Flash-Next | try as a faster main once tested |

These are picks by size and family, not measured. Before relying on one, run a
small eval: the candidate renders of the reference parts with known answers
(the cover's spider relief on +z is cosmetic, the maze stands as given, the
whistle stands as given). The models answer `cosmetic` and `pick`, and the
engine scores them. That eval belongs with the M2 tool tests.

Recommendation (original, before the model list): run **Qwen3-VL-30B-A3B** as the single model for this
workflow. Add gpt-oss-120b + Qwen3-VL-8B only if you want stronger text
reasoning in other aicli work. Research 3D-native LLMs (PointLLM, ShapeLLM and
similar) are not worth adding yet. Renders plus engine-computed tags work with
general VLMs.

## 9. Testing strategy
- Unit (C, plus prove through the CLI and XS): STL parse, weld, genus, RLE
  round-trip, GOO header offsets, profile validation.
- Golden: tiny meshes in `t/data` (cube, cube with a through-hole, hollow
  sphere, cup, overhang ladder) → expected layer PNG hashes and stats.
- Vendor parity: the same cube sliced by the vendor slicer vs ours, comparing
  header fields and layer pixels within the AA tolerance.
- Architectures (M10): `tools/cross-check.sh` builds the C engine for x86_64
  and, cross-compiled and static, for aarch64, runs `tools/golden` (orientation
  metrics, flat faces, openings, thin walls, hollowing, supports, drains, the
  slice as given and supported, as hex floats and files) under qemu-user and
  compares byte for byte. No `-ffast-math`, `-ffp-contract=off`, fixed
  processing order.
- aicli tools: tests in aicli's style (`t/lib/TestAI.pm` with a scripted
  model) that drive inspect → plan → export with fake model decisions, and
  check that refusals are actionable.
- Physical: calibration plate, then a set of reference prints, with failures
  logged against their job dirs.

## 10. Milestones
1. **M0 – skeleton**: layout, Saturn 4 + Saturn 4 Ultra profiles, one resin,
   job dir, CLI with JSON output, tests.
2. **M1 – presupported STL → GOO** (`stl2goo slice`): STL io, slicing, AA,
   RLE, GOO writer and decoder, previews. **Done 2026-12-22**: header and all
   per-layer settings identical to the Lychee whistle file, pixels at IoU
   0.995–0.999, 52 tests. Single-threaded, about 22 s for the whistle on x86.
   Still open: a test print on the Saturn 4 (layers are sliced in parallel since 2026-12-23).
3. **M1b – multi-part plates** (§5.9), **done 2026-12-22**: several STLs and copies in one job,
   deterministic layout with gap and collision checks, `--stl` repeated or
   `--scene`, summed per-layer load in the report. At first for parts placed
   as given (presupported or flat on the plate); the per-part orientation and
   supports come with M3/M4. Test against the maze job.
3. **M2 – aicli tools v0**: `slice_inspect`/`slice_plan`/`slice_export` with
   only repair + analysis + report. The chat flow works end to end on
   presupported models. **Engine side done 2026-12-22** (`inspect`, `plan`,
   `export`, `replay`, `report.html`); **aicli patch done 2026-12-22**
   (`aicli/0001-slice-tools.patch`, `aicli/README.md`). On aicli `main` since
   2026-12-23 (1486867, d6f834e, d98596a). Open: the model eval of §8.5 (needs the models, on the host).
4. **M3 – orientation** (deterministic scoring, renders), with the model
   picking in aicli. **Engine side done 2026-12-22** (§5.3): candidates,
   islands, cantilever and shallow-overhang checks, suction, trapped resin,
   score, `orient` command with renders, `--orient auto`, `cosmetic`. The
   model's pick arrives with M2.
5. **M4 – supports**: island and cantilever model, routing, raft, verify loop.
   **v0 done 2026-12-22** (§5.5 as built). Branching beyond two levels: measured 2026-12-25 and left out: the second level hardly forms on the reference parts (the maze cover: one trunk of 4, none joined) and a joined column is capped at the tip area of about 9 tips, so a third would rarely apply. Built: (shared trunks and
   trunks that join again in pairs since 2026-12-24, routing around the part instead of standing on
   it since 2026-12-23) (tips on cosmetic sides are counted and avoided
   by orientation since 2026-12-23), tip size per tip from the load it holds (wider tips for the peel load of a lifted part and the raft chamfer done 2026-12-23), exact footprints in the layout (done 2026-12-24)
   (each tip's contact is checked on the exact mesh since 2026-12-23), and calibrating
   `tip_area_per_load`, the cantilever limit and the shallowest overhang from prints (§8.4; the plate measures all three since 2026-12-24).
6. **M5 – hollowing (always offered), drain holes, cup detection.**
   **v0 done 2026-12-22** (§5.4 as built). Lattice instead of
   internal supports for big inner roofs and holes off cosmetic sides done 2026-12-23,
   only the struts that reach a roof, an even wall (smooth cavity) and a hole for every pocket that keeps resin while the part hangs since 2026-12-24. Open:
   a strut size from the roof load (deferred: by the calibrated tip area a 1.5 mm strut holds about
   880 mm² of roof and a strut on the 10 mm grid holds under 100, so load would only thin them, and how
   thin a slanted strut prints needs the calibration print; a denser grid under wide flat roofs since 2026-12-24),
   and the cup model calibrated
   on the maze print.
7. **M6 – profiles from datasheets** (`slice_profile`), thicker bottom layers
   after the firmware test, adaptive lift. **v0 done 2026-12-22**: datasheet
   resins (`profiles --new`), validation, the not-printed risk, profile
   folders, the calibrated cantilever wired in, aicli `slice_profile`.
   Adaptive lift since 2026-12-24 (resin family `adaptive_lift`, off by
   default until a print confirms it). Open: thicker bottom layers (firmware
   test). Reading the TDS:
   `stl2goo datasheet` since 2026-12-24 (one sheet per run, found by the model
   through aicli's SearXNG search, saved by `fetch` with `output` (aicli dcbccdc),
   read by `slice_profile` action `datasheet` (aicli 76dbd11)).
8. **M7 – calibration loop**: generated plate, photo reading, profile update.
   **v0 done 2026-12-23**: the plate (arms, pins, holes), its drawing,
   thresholds from the photo, the profile update and exposure steps, aicli
   `slice_calibrate`. v2 (2026-12-24): ramps 10–45° (the shallowest
   overhang) and islands of 4–144 mm² on one tip (tip area per area held).
   v3 (2026-12-24): walls of 0.2–1.2 mm (`wall_mm` → `support_model.wall_min_mm`,
   the limit of the thin-wall risk). **Exposure matrix (2026-12-24)**:
   `calibrate --matrix`, 8 tiles (walls, pins, holes, a dot count) whose
   pixels are dimmed from 100 % to 58 % of a layer exposure set to 1/0.79 of
   the resin's (`ss_params.dims`, applied run by run on the encoded layer,
   above the base); `--survived '{"tile":"T4","plate":"ok"}'` sets the
   exposure to that tile's, marked an estimate (pixel brightness is not
   exactly exposure) for the calibration plate to confirm; `all_same` records
   that the printer ignores pixel brightness (unknown for the Saturn 4 until
   printed), `under`/`over` move past the end tiles.
   Hole compensation (2026-12-26): a resin family's `holes.comp_mm` (0–0.3,
   off by default) grows every enclosed hole of up to `holes.max_d_mm` (10)
   in every layer by that much (air runs per row joined by union-find; larger
   air such as a hollow part's cavity is left); `--survived` takes
   `hole_measured: {"d_mm":2.0,"measured_mm":1.84}` for a hole of row C and
   sets it to (designed − measured) / 2, plus what the plate already had.
   Plans record it (and the elephant foot), and export uses the plan's.
   Open: the measured elephant foot (the compensation itself is built:
   `bottom.xy_comp_mm`), a per-release plate
   (Ultra tilt), arms at several angles (the ramps cover the angle for now). Built since: `hole_min_d_mm` warns about designed openings
   that may close.
9. **M8 – HIP helper**, memory budget next to inference, CPU/GPU equivalence.
10. **M9 – more printers** (other GOO machines as profiles, then other
    encoders such as CTB behind the same interface), optional MCP wrapper,
    upload to the printer.
11. **M10 – ARM (aarch64) build**: **engine checked 2026-12-25** under
    qemu-user (`tools/cross-check.sh`): the whistle, the maze, its cover and
    two generated meshes give byte-identical numbers, supported STL and `.goo`
    on x86_64 and aarch64. The Perl/XS layer on ARM is not needed (user,
    2026-12-26): stl2goo runs in the aicli harness on x86_64; the engine check
    stays for the C core, which must not depend on the CPU anyway (rule 3).
12. **M11 – design proposals for own designs** (user, 2026-12-23): a model
    that was downloaded is the designer's work. The engine never changes its
    geometry; it only adds supports, a raft, and drain holes where M5 allows
    them (enclosed cavities). For a part the user designs, e.g. made with
    aicli's `generate_3d`, a plan may *propose* changes that make it print
    better, as long as the part stays structurally sound (wall thickness and
    load paths checked by the engine):
    - a vent hole in a closed end so it can print upright without a suction cup;
    - chamfers instead of flat overhangs (self-supporting at 45°);
    - a flat on a cylinder to sit on;
    - thicker walls where the resin's limits need them.

    Each proposal names its reason and its numbers. It is applied only when
    the user accepts it: a typed `accept` choice, recorded in job.json. A
    choice says which kind of part it is (`design: downloaded|own`, default
    `downloaded`).
    **v0 done 2026-12-23**: `design`/`accept` choices, the `vent` proposal
    for suction cups. aicli 7d18404 names `design`/`accept` in the
    `slice_plan` `choices` description (live after its next deploy).
    **Flat done 2026-12-24**: `flat-<orient>` cuts the bottom flat
    (`ss_mesh_clip_below`: clipped triangles, the cross-section capped by
    trapezoids under the nonzero rule) by the smallest of 0.2–3 mm that makes
    the orientation print with no supports, at most 10 % of the height and
    5 % of the volume, never into closed air of the design. When the chosen
    orientation needs supports that a flat does not fix, the other candidates
    are re-ranked with a flat (those held back only by their base first, six
    tried, the two best by their new score proposed); accepting one with
    `orient` auto takes that orientation.
    **Chamfer done 2026-12-24**: `chamfer-<orient>` fills under flat
    overhangs at 45° (`ss_chamfer_fill`: on a voxel grid, each layer from the
    top down holds what the layer above holds less its edge farthest from the
    solid under it, so a ledge's sides stay vertical; surface-net shell). A
    piece is kept when it hangs off a wall, is deeper than the cantilever
    limit and at most 10 mm, does not bridge onto solid below (slots, holes
    and cavities stay open) and does not reach the plate; offered when the
    orientation then prints with no supports, also in the re-ranking.
    **Thin walls found 2026-12-24** (for every part, a plan risk; nothing is
    changed): `ss_thin_walls` streams the part in layers of a sixth of the
    limit (coarser for big parts, within 60 M cells), a 2-D opening by a disc
    of half the limit (pieces with air on both sides along x or y) and short
    solid runs along z; `Walls.pm` joins them across layers and drops a dome's
    last layer, sharp vertical corners and the turn of a curved side. The limit
    is the resin's `support_model.wall_min_mm` (calibration plate v3 row F),
    else 0.6 mm. Open: a `thicken` proposal for own designs (it changes fits,
    so it waits for a measured limit).

13. **M12 – strength check for printed parts (idea, 2026-12-26, not started)**:
    a tool that answers "will this printed part hold the load I designed it
    for?" for parts made in CAD (the user's own, or a downloaded part used
    as a functional part). It is a check, not a design tool: it reports
    numbers and where the part is weakest; it changes nothing (rule 5), and
    for an own design it can back an M11 proposal (`thicken`) with numbers.

    **Is it possible?** Yes for a useful subset, with honest limits:
    - *Feasible*: linear static analysis of one part under a few loads:
      small deformation, linear elastic material, fixed faces and forces on
      faces. That covers clips, brackets, hooks, mounts, enclosures with a
      screw boss, and gears without impact: most functional resin prints.
    - *Rough only*: the material. Resin datasheets give tensile strength,
      elongation, flexural strength and modulus, which `stl2goo datasheet`
      already reads. They are for coupons cured by the maker's method; a
      real print depends on exposure, post-cure, age, temperature and the
      layer direction. A factor of safety of 2–3 is needed, and the result is
      a comparison ("this rib is 4× more stressed than the rest"), not a
      guarantee.
    - *Not feasible here*: fatigue, creep (resins creep under constant load:
      a clip that holds today relaxes in weeks), impact, snap-fit dynamics,
      contact between parts, large deflection of flexible resins (e.g. the
      70A flexible: hyperelastic, not linear), and failure prediction to
      better than about ±30 %. The report must say so on every run.

    **How**, with what the engine already has:
    - *Mesh*: voxels, as hollowing and chamfers already use (cell 0.2–0.5 mm,
      within the memory budget), each solid cell an 8-node hexahedron. No
      tetrahedral mesher and no new dependency. All elements are the same
      cube, so one 24×24 element stiffness serves the whole part, and the
      solve is matrix-free: conjugate gradient with a Jacobi (later
      multigrid) preconditioner, no global matrix. A 60 mm part at 0.4 mm is
      about 1.5 M cells and 5 M unknowns, about 10 vectors of 40 MB: 400 MB,
      within `--mem-max`; minutes on 4 threads, M8's GPU path when there.
    - *Determinism* (rule 3): fixed element order, each thread sums a fixed
      range, and the partial sums are combined in a fixed order; a fixed
      tolerance and iteration cap. Same input, same stresses.
    - *Surfaces*: voxel steps overstate stress at sloped surfaces and sharp
      corners. Report the stress a cell or two below the surface, and the
      peak with a note, and compare against a refined run (half the cell) in
      the tests: the answer must converge, or the tool says it does not.
    - *Layer direction*: resin prints are close to isotropic, but the bond
      between layers is weaker. The orientation is known from the plan, so
      the stress across the layers (normal to the layer plane) is checked
      against a lower strength (`interlayer_factor`, default 0.7 until
      calibrated); a part under bending can then favour a different
      orientation, an input for M3's score.
    - *Failure criterion*: resins are brittle (elongation 5–30 %), so use
      the maximum principal stress against tensile strength, not von Mises.
      Use von Mises for the tough or nylon-like resins with elongation above
      about 20 %, and say which one was used.

    **Inputs** (typed arguments, checked by the engine, rule 1): the part
    (job and part id), `fix` = face ids (flat faces from
    `ss_mesh_flat_faces`, or a box picking the cells in it), `loads` = face
    id or box, force in N and direction (or a pressure, or the part's own
    weight times g for a hanging part), the resin, a safety factor. The model
    maps the user's words ("it hangs a 2 kg bag from this hook, screwed to
    the wall here") to these and shows its mapping; the renders mark the
    fixed and loaded faces so the user checks them before trusting a number.
    Every argument has a default except the load, which the user must give.

    **Outputs**: peak stress and where (mm, and the face it is near), the
    factor of safety against the resin, the largest displacement, the
    stress across the layers, the share of cells above half the strength,
    a render coloured by stress (`renders/strength_*.png`), all in the report
    with the limits above. A tool `stl2goo strength --job DIR --part N
    --fix ... --load ...` and an aicli `slice_strength` (job => 1, progress
    lines per CG block).

    **Calibration** (M7): a tensile/bending coupon row on the calibration
    plate (bars along x and z, broken by hand or with a known weight on a
    lever) gives the printed strength and the interlayer factor for the
    resin as the user prints it. Without it, the datasheet values with the
    safety factor.

    **Tests**: a cantilever beam against the textbook (σ = 6FL/bh²,
    δ = FL³/3EI, within a few % at 4 cells across the thickness), a bar in
    tension, a plate with a hole (stress concentration about 3), convergence
    under refinement, the same numbers with 1 and 4 threads, and on aarch64.

    **Order**: after the test prints of M3–M7, since the material numbers
    come from those, and after M8 if the solve proves too slow on the CPU.
    First the cantilever and the plate with a hole in C with tests, then the
    CLI, the report and the aicli tool.

## 11. Risks and mitigations
| Risk | Mitigation |
|---|---|
| Firmware rejects our GOO (header strings, version) | Copy the exact strings from a vendor file, and test-print a cube early (M1). |
| Under-support causes failed prints | Calibrated constants, safety factor in the profile, verify loop, and the report lists marginal regions. |
| Model makes a bad pick or invents numbers | Pick-from-candidates, typed and validated arguments, deterministic defaults, report numbers come from the engine only, human approval. |
| Model exports without approval | Tool descriptions and the project AGENTS.md say so (aicli deliberately has no confirm step). `plan_hash` must match the report. |
| Slicer starves inference (CPU, RAM, GPU) | Memory budget, thread cap, nice, CPU default, small GPU buffers, CPU fallback. |
| Broken or non-manifold STLs | Non-zero winding raster tolerates overlaps. Unrepairable meshes fail loudly in the report. |
| Licensing | Write our own code from the spec. UVtools (AGPL) and other slicers are oracles only. This repo is MIT licensed (2026-12-22). |

## 12. Open questions
Answered (rev 2): Saturn 4 first and Saturn 4 Ultra as a profile; bottom
layers longer and thicker, per-resin and per-layer-height exposure; C is fine;
128 GB UMA, mostly for inference; any host, with the Pi as a browser client;
always offer hollowing; HTML report in the project dir; MIT licence; aicli
tool calls instead of a standalone MCP. aicli facts checked with the aicli
session (§8.2); the aicli patch landed on aicli `main` (2026-12-23). Rev 3: the resin is SUNLU ABS-Like Grey ("default resin",
density from the TDS); the firmware version does not matter for now; the ARM
build is deferred. Rev 4: the approval gate is "ok" plus `plan_hash`;
the main model sees images; no schema-constrained tool arguments.

Still open:
1. Nice to have: a `.goo` from Elegoo's own slicer (CHITUBOX/VoxelDance
   Tango) to compare the strings and the volume unit. The Lychee header of
   the whistle has weight_g = volume = 38212.5 (not grams); ours writes grams
   (41.7) and µl (37942.5). Which one the printer reads is still open.
2. **Test print** of the M1 output (agreed, after a working version: now).
3. **Does the Saturn 4 firmware honour per-layer Z** (thicker bottom layers)?
   A later test file; the firmware version is not needed before that.
4. **Approval gate** (answered, rev 4): yes. The conversational "ok" plus
   `plan_hash` is enough; aicli keeps no confirm step.
5. **Main model** (answered, rev 4): yes, the main model in rocm-inference
   sees images (`/v1/models` lists `vision`; the list at rev 4 has
   gemma-4-26B-A4B-it, the Qwen 3.5/3.6/3.8 and qwen4 models, medgemma).
   So `image` is used, not `look` + `AI_VISION_MODEL`. The schema-constrained
   tool arguments: no, not added to rocm-inference; aicli does not ask for them.
