# PLAN: unattended STL → GOO toolchain for resin printers

Status: feasibility study / design. Date: 2026-12-22.

## 1. Goal

Feed in an `.stl`, a printer profile and a resin profile; get back a `.goo` that
prints on the first try, with at most **one short human check**. That check is a
review report saying what will happen and why: orientation, supports, holes,
expected time and resin use, and the risks.

Constraints from the brief:

| Constraint | Consequence |
|---|---|
| Main language Perl | Perl orchestrates, handles I/O, profiles, AI and MCP. Hot loops in XS/C (shipped as part of the Perl dist). Pure-Perl fallback for every kernel, as reference and test oracle. |
| Raspberry Pi 5 (16 GB) **and** x86_64 | CPU path is the reference and must be fast enough on 4× Cortex-A76. No x86-only deps. |
| GPU = ROCm/HIP | Optional accelerator on x86 (Strix Halo gfx1151 first), as a separate helper binary that talks over `/dev/shm`, reusing the rocm-hip zero-copy pattern. |
| AI = llama.cpp-style API | OpenAI-compatible `/v1/chat/completions` (tools, images, JSON schema) over `HTTP::Tiny`. Endpoint, model and temperature come from config. |
| May be an MCP tool | Same stage functions exposed through the CLI and an MCP stdio server. |
| Minimal human help | Deterministic pipeline with AI judgement at a few decision points, then one approval gate. |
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
| Slicing / rasterization to 11520×5120 | High | Low | A scanline span rasterizer in C does a layer in tens of ms on a Pi 5 (§6). |
| GOO encoder | High | Low–Med | Vendor spec is public. Risk is in machine-specific header fields, so we validate against a vendor-sliced reference file (§7). |
| Orientation | High (good) / Med (optimal) | Medium | Generate candidates and score them in code. The AI only weighs the subjective trade-offs (which face is cosmetic). |
| Hollowing + drain holes | High | Low–Med | Per-layer 2D distance transform plus Z-erosion. Cavity and suction-cup detection uses 3D connected components on a coarse grid. |
| Supports, "perfect, not overstated" | Medium | **High** | No published exact model exists. Achievable: *minimal for a calibrated resin model*, with every point justified. Needs a calibration print per resin (§8.4). This is the core R&D. |
| AI decisions (LLM/VLM) | Medium | Medium | Vision models are decent at "which side is the face of this figurine" and weak at metrology. So the AI only chooses between code-made options, always behind validators. |
| Pi 5 performance | High | Low | With XS kernels, a typical model is minutes. Pure Perl would be about 100× slower. |
| MCP server | High | Low | JSON-RPC 2.0 over stdio with `JSON::PP`. |

The biggest unknown is not the code. It is the **resin physics constants**
(maximum unsupported cantilever, peel strength per contact). The plan handles
this with a generated calibration print and a photo that the VLM reads (§8.4).

## 3. Architecture

```
            ┌──────────── stl2goo (CLI) ────────────┐   ┌─── stl2goo-mcp (stdio) ───┐
            │                                       │   │ tools = same stage funcs  │
            └───────────────┬───────────────────────┘   └────────────┬──────────────┘
                            ▼                                        ▼
                    STLSlicer::Job  (job dir: job.json + blobs, cached per stage)
   ┌────────┬─────────┬──────────┬──────────┬──────────┬─────────┬──────────┬────────┐
   │ Mesh   │ Analyse │ Orient   │ Hollow   │ Support  │ Slice   │ Encode   │ Review │
   │ io/fix │ topo,   │ cand.gen │ SDF/2D   │ points,  │ raster, │ GOO,     │ report,│
   │        │ islands │ + score  │ erosion, │ trees,   │ AA,     │ previews │ approve│
   │        │ cups    │          │ drains   │ raft     │ masks   │          │        │
   └────────┴─────────┴────┬─────┴──────────┴────┬─────┴────┬────┴──────────┴───┬────┘
                           │  STLSlicer::AI      │          │                   │
                           ▼  (OpenAI-compat)    │          ▼                   ▼
                     llama-server / rocm engine  │   STLSlicer::Kernel ──► XS (C)  |  hip helper
                                                 │     (pure-Perl ref)          (/dev/shm zero-copy)
                                         STLSlicer::Render (software rasterizer → PNG for VLM + report)
```

Each stage is a pure function `job_dir → job_dir'`. Its output is keyed by a
hash of its inputs, so re-running after a review change only redoes later
stages. Every AI answer is stored in `job.json`. `--replay` re-runs a job with
no AI, and that gives us reproducibility and regression tests.

### Proposed layout

```
bin/stl2goo            CLI: run | stage <name> | review | approve | replay | calibrate
bin/stl2goo-mcp        MCP stdio server
lib/STLSlicer/{Mesh,Analyse,Orient,Hollow,Support,Slice,Raster,Goo,Render,AI,Profile,Job,Report,MCP}.pm
xs/                    C kernels (raster, RLE, EDT, raycast) via ExtUtils::MakeMaker (core)
hip/                   HIP kernels + stlslice-hip helper (x86 + ROCm only, optional)
profiles/printers/elegoo-saturn-4.json
profiles/resins/*.json
prompts/               versioned prompt templates (their hash goes in the job log)
t/  t/data/
```

## 4. Inputs: printer and resin profiles

Profiles are JSON (`JSON::PP` is core). A resin profile is valid only for one
printer *family* (light source and pitch) and one layer height. The tool picks
the matching block or refuses to run.

**Printer profile** (Saturn 4 values to be confirmed against a vendor file):
`name`, `machine_name_in_goo`, `resolution_px: [11520, 5120]`,
`pixel_um: [19, 24]` (note: **non-square**), `build_mm: [218.88, 122.88, 220]`,
`mirror: {x, y}`, `light_pwm_max`, `supports: {tilt_vat, heater, wifi, two_stage_lift}`,
`z_max_speed_mm_min`, `goo_version: "V3.0"`, preview sizes.

**Resin profile**, per layer height:

| Field | GOO field / use |
|---|---|
| `layer_height_mm` | layer thickness |
| `exposure_s` | common exposure time |
| `bottom_layers`, `bottom_exposure_s` | bottom layer count / time (plate adhesion) |
| `transition_layers` | GOO transition layers (exposure ramp from bottom to normal) |
| `light_off_delay_s`, `wait_before_lift_s`, `wait_after_lift_s`, `wait_after_retract_s` (+ bottom variants) | rest times (viscous resins need longer settle) |
| `lift_mm`, `lift_speed`, `lift2_mm`, `lift2_speed`, `retract_mm`, `retract_speed`, `retract2_*` (+ bottom) | two-stage motion |
| `light_pwm`, `bottom_light_pwm` | intensity |
| `aa_level`, `grey_levels`, `blur` | anti-aliasing |
| `density_g_ml`, `price_per_kg`, `currency` | volume/weight/cost in header and report |
| `viscosity_mpas`, `temp_min_c` | affects wait times and the warm-up warning |
| `xy_shrink_pct`, `z_shrink_pct` | dimensional compensation |
| `bottom_xy_comp_mm`, `hole_comp_mm` | elephant foot and small-hole closure compensation |
| `cantilever_max_mm`, `overhang_min_deg`, `island_min_area_mm2` | **support model**, from calibration |
| `tip_strength_n_per_mm2`, `peel_stress_kpa` | **support sizing**, from calibration |
| `post_cure_min`, `wash` | report only (not in GOO) |

Per-layer overrides: GOO stores exposure and lift values **per layer**. We use
this for *adaptive lift*. Layers with a large cross-section, or a sudden area
jump, get a slower and higher first lift. Small layers move fast. That cuts
print time and failures without adding supports.

## 5. Pipeline stages

### 5.1 Mesh ingest and repair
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
1. Candidates: 26 axis/diagonal directions, the normals of the largest
   convex-hull faces, a Fibonacci sphere (~200 points), then local refinement
   around the best ones.
2. Score each candidate with code, using a coarse slice (≈0.2 mm layers at
   1/8 resolution, so it is cheap on a Pi):
   - support contact area and count on **cosmetic** faces (needs tags, see below)
   - peel load: max cross-section area, and max area change between layers
   - suction cups and trapped resin (§5.4)
   - number of islands, Z height (time), staircase error on curved surfaces
   - holes kept roundest with their axis along Z (small holes print better vertically)
3. AI step: the VLM gets renders of the model (6 views + the top 4–6 candidates
   with their support heat-maps) and the tags. It returns JSON:
   `{cosmetic_faces: [...], functional_features: [...], pick: id, reason: "..."}`.
   Code checks that the pick is in the top set and within X % of the best
   objective score. The `reason` goes into the report.

### 5.4 Hollowing, drain holes, suction cups
- Hollow only when it pays off: solid volume > threshold, and the user or
  profile allows it. Wall thickness comes from the resin profile (typical
  1.5–3 mm).
- Method: per-layer 2D Euclidean distance transform (EDT) of the cross-section,
  erode by the wall thickness, and intersect with the layers within ±wall/Δz in
  Z. That approximates 3D erosion without a 48-gigavoxel grid. Optional
  internal lattice for large flat roofs.
- **Cavity and cup detection**: 3D connected components of *air* on a coarse
  voxel grid (0.2–0.5 mm) in the print orientation. An air region that is not
  connected to the outside, or only at the top of the print as it hangs upside
  down, traps resin or creates suction against the FEP. Fix it by reorienting
  (fed back to §5.3) or adding a drain/vent hole.
- Drain holes: at the lowest point of each cavity relative to the plate (where
  resin drains when the part is removed) plus a vent, Ø ≥ 2–3 mm. They are
  placed on non-cosmetic faces, outside support contact zones. **Existing
  openings that already drain a cavity count, and no new hole is added.**
- Holes are cut as a boolean on the raster (per-layer circle mask), not on the
  mesh. That avoids mesh CSG.

### 5.5 Supports (the core R&D item)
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
`report/index.html` (and Markdown) contains:
- renders: chosen orientation, support map coloured by reason (island,
  cantilever, peel), hollowing cut-away, drain holes
- the **why**: AI rationale plus the numbers behind it ("rotated 35° about X: 41
  supports instead of 112, none on the face; cup in the base avoided")
- risks: thin walls, holes that may close, max peel layer, model-to-model
  supports, unit guess
- the expected result: time, resin ml/g/cost, post-cure from the resin profile
- buttons/commands: `approve`, `reject`, or **adjust in plain language**
  ("no supports on the top", "add 2 mm drain hole at the back"). The AI turns
  that into constraints, and the affected stages re-run.

Nothing is written as final `.goo` until it is approved. `--auto-approve` is
available for trusted, repeat jobs.

## 6. Performance estimate

Saturn 4 frame: 11520 × 5120 = 59 MPx. At 0.05 mm, a 60 mm tall model is 1200
layers (the full 220 mm is 4400).

| Step | Pi 5 (XS, 4 threads) | x86 + gfx1151 (HIP) |
|---|---|---|
| Span raster + RLE per layer (~5k segments, ~20k sub-scanlines) | ~20–60 ms | ~2–5 ms |
| 1200 layers | ~0.5–1.5 min | ~5–10 s |
| Coarse orientation scoring (200 candidates) | ~1–3 min | ~10 s |
| Hollow (EDT at 1/4 res, 1200 layers) | ~2–5 min | ~10–20 s |
| Support verify iterations (3–5×) | ~2–5 min | ~20–40 s |
| Pure-Perl fallback | ~100× slower: tests and tiny models only | — |

Memory: stream layer by layer. Peak is a few full-res frames (≈60 MB each)
plus the mesh, so it fits easily in 16 GB. Output `.goo` is typically 20–300 MB.

These are back-of-the-envelope figures, to be measured in M1.

Parallelism on the Pi: fork workers over layer ranges (no threads needed in
Perl). Each writes RLE blobs to the job dir, and the encoder concatenates them.

GPU path: `stlslice-hip` reads a `/dev/shm` buffer of triangles and job
parameters, and writes layer RLE or EDT results to another `/dev/shm` buffer
(`mmap` + `hipHostRegister`, no `hipMemcpy`, as in rocm-hip). Perl starts it
and reads the results. No ROCm linkage in the Perl module, so the Pi build stays
clean. A CPU-vs-GPU equivalence test is required.

## 7. GOO format (Elegoo) notes

Source: Elegoo's published GOO specification. UVtools' open implementation is a
cross-check only; we write our own code because UVtools is AGPL.

- **Big-endian**. Header: version `"V3.0"`, magic `07 00 00 00 44 4C 50 00`,
  fixed-width strings (software, version, timestamp, printer name, printer type,
  profile), AA/grey/blur, small preview 116² RGB565 + `0D 0A`, big preview 290²
  RGB565 + `0D 0A`, then the global print parameters (layer count, resolution,
  mirror, platform size, thickness, exposures, bottom parameters, two-stage
  lift/retract per bottom and normal, PWM, advance mode, time, volume, weight,
  price, layer-content offset, grey-scale level, transition layers).
- Layer definition: pause flag and Z, layer Z, exposure, off-time,
  lift/retract parameters, PWM, `0D 0A`, data size, data starting with `0x55`,
  RLE stream, 1-byte checksum (inverted sum of the encoded bytes), `0D 0A`.
- RLE: the top 2 bits of the first byte choose the run type (all-0x00,
  grey value, delta from the previous value, all-0xFF). The next 2 bits say how
  many extra bytes hold the run length.
- Footer `00 00 00 07 00 00 00 44 4C 50 00`.
- **Validation plan**: (1) our own decoder, with encode→decode round-trip on
  random and structured images; (2) decode a vendor-sliced `.goo` for the
  Saturn 4 and match every header field and string (some firmwares are picky
  about the machine name and resolution); (3) optionally `UVtoolsCmd` on x86
  CI as an external parser; (4) a physical test print.

The exact field order and widths will be copied into `lib/STLSlicer/Goo.pm` as
one `pack` template table, with offset unit tests.

## 8. AI integration

### 8.1 Interface
`STLSlicer::AI` sends `POST {base_url}/v1/chat/completions` with `HTTP::Tiny`
and `JSON::PP`. It uses `response_format: {type: json_schema}` (llama.cpp turns
this into a grammar) or `tools`, and images as base64 `image_url` parts.
Temperature is 0 and the seed is fixed. Every response goes through: JSON
schema validation, then domain validation (ranges from profiles, ids that exist),
up to N retries with the error fed back, then a **deterministic fallback**. The
pipeline never blocks on AI, and `--no-ai` always works.

### 8.2 Where the AI is used (all four requested roles)
| Role | Input | Output (validated) |
|---|---|---|
| Orientation and support intent | renders, feature tags, candidate table | cosmetic/functional face ids, chosen candidate, reason |
| Resin settings from datasheet | TDS text (pdftotext) or bottle/label photo | resin profile JSON, clamped to safe ranges; flagged "needs calibration" |
| Natural-language front end (MCP/CLI) | "print this hollow, 0.05, grey 8K resin" | job config + constraints |
| Failure/risk review | layer stats, island/peel plots, cut-away renders | risk list with severity, all tied to measured numbers |
| (extra) Calibration reading | photo of the calibration print | which cantilevers/pins survived, giving the support constants |
| (extra) Report prose | all of the above | human-readable "what to expect and why" |

### 8.3 MCP server
`bin/stl2goo-mcp` uses JSON-RPC 2.0 over stdio. Tools: `inspect_model`,
`list_profiles`, `create_job`, `run_stage`, `get_report`, `adjust` (natural
language), `approve`, `export_goo`, `calibrate`. Resources: the job report,
renders and profiles. An outside agent (or this project's own LLM) can drive
the whole pipeline.

### 8.4 Calibration loop (how "perfect supports" becomes measurable)
`stl2goo calibrate --resin X` generates a test plate. It is printed once per
resin and layer height, and contains:
- cantilevers of increasing length at several overhang angles
- unsupported islands of increasing area, and pins of decreasing diameter
- holes and bosses of decreasing diameter (for hole/XY compensation)
- an exposure ladder (per-region exposure is not possible within one layer, so
  this uses a separate matrix or a Z-banded exposure test that varies exposure
  per layer)

The user takes one photo. The VLM reads which features survived, the user
confirms with one click, and the constants are written into the resin profile.
This turns "the slicer guesses" into "the slicer knows your resin".

### 8.5 Suggested models for rocm-inference

Engine features needed: OpenAI-compatible chat, **vision input** (mmproj-style
encoder), **JSON-schema/grammar constrained decoding**, tool calls,
deterministic seed, ≥32k context, and optionally `/v1/embeddings`.

| Use | x86 Strix Halo (gfx1151) | RPi 5 16 GB (CPU) |
|---|---|---|
| Vision (orientation, cosmetic faces, calibration photo, risk review) | **Qwen3-VL-30B-A3B-Instruct** (MoE, 3B active, fast on APU bandwidth); Qwen3-VL-8B as the dense alternative; Gemma 3 27B | Qwen3-VL-4B or 2B (Q4), Gemma 3n E4B |
| Reasoning, tool calling, NL front end | **gpt-oss-120b / gpt-oss-20b** (native MXFP4, which matches your FP4 work); Qwen3-30B-A3B-Instruct-2507; GLM-4.5-Air | Qwen3-4B-Instruct-2507, gpt-oss-20b only if slow is acceptable |
| Datasheet/PDF reading | Qwen3-VL (OCR) or granite-docling-258M | granite-docling-258M |
| Embeddings (optional resin DB lookup) | Qwen3-Embedding-0.6B | same |

Recommendation: **one VLM, Qwen3-VL-30B-A3B, can cover every role** on Strix
Halo. Add gpt-oss-20b as a second, faster text/tool model. On the Pi, default to
calling the x86 box over the LAN, and use Qwen3-VL-4B locally only as an offline
fallback. Research 3D-native LLMs (PointLLM, ShapeLLM and similar) are not worth
adding yet. The renders-plus-tags approach works with general VLMs.

## 9. Testing strategy
- Unit: STL parse, weld, genus, RLE round-trip, GOO header offsets, profile validation.
- Golden: tiny meshes in `t/data` (cube, cube with a through-hole, hollow
  sphere, cup, overhang ladder) → expected layer PNG hashes and stats.
- Vendor parity: the same cube sliced by the vendor slicer vs ours, comparing
  header fields and layer pixels within the AA tolerance.
- AI: recorded responses (`--replay`) so CI has no model dependency, plus a
  nightly run against the live endpoint.
- Physical: calibration plate, then a set of reference prints, with failures
  logged against their job dirs.

## 10. Milestones
1. **M0 – skeleton**: layout, profiles (Saturn 4 plus one resin), job dir, CLI, tests.
2. **M1 – presupported STL → GOO**: STL io, slicing, AA, RLE, GOO writer and
   decoder, previews. Validated against a vendor file and a real print.
   *First useful result.*
3. **M2 – analysis + report**: repair, topology/holes, islands, peel stats,
   renders, review report and approve gate, adaptive lift.
4. **M3 – orientation** (deterministic scoring), then the AI pick.
5. **M4 – supports**: island and cantilever model, routing, raft, verify loop.
6. **M5 – hollowing, drain holes, cup detection.**
7. **M6 – AI everywhere**: NL front end, datasheet → profile, risk review, MCP server.
8. **M7 – calibration loop**: generated plate, photo reading, profile update.
9. **M8 – XS optimisation and HIP helper**, CPU/GPU equivalence, Pi benchmarks.
10. **M9 – more printers**: profile format for other GOO machines, then other
    encoders (CTB etc.) behind the same interface.

## 11. Risks and mitigations
| Risk | Mitigation |
|---|---|
| Firmware rejects our GOO (header strings, version) | Copy the exact strings from a vendor file, and test-print a cube early (M1). |
| Under-support causes failed prints | Calibrated constants, safety factor in the profile, verify loop, and the report lists marginal regions. |
| AI hallucination or a bad pick | Pick-from-candidates, schema and domain validation, deterministic fallback, human gate. |
| Pi too slow | XS kernels, coarse analysis grids, fork parallelism, offload to the x86 box. |
| Broken or non-manifold STLs | Non-zero winding raster tolerates overlaps. Unrepairable meshes fail loudly in the report. |
| Licensing | Write our own code from the spec. UVtools (AGPL) and other slicers are oracles only. |

## 12. Open questions (need answers from you)
1. **Saturn 4 or Saturn 4 Ultra?** (Ultra has the tilt vat, heater and Wi-Fi,
   which changes the peel model and upload options.) Firmware version?
2. **A vendor-sliced `.goo` for your printer** (any small model, from CHITUBOX
   or VoxelDance Tango) so we can copy machine-specific header fields. Plus the
   `.stl` it came from.
3. **Your resin(s)**: brand and type, and the settings you use today (or the TDS).
4. What does **"long duration cure"** mean for you? Long bottom exposure, a
   long rest/wait before exposure for viscous resin, or post-cure time? (All
   three have a place in the profile, but I want the right defaults.)
5. Is **XS/C for hot loops** acceptable, with pure Perl as the fallback? Or
   must it be 100 % Perl, which means slow on the Pi?
6. Strix Halo **memory size** (64 / 96 / 128 GB) and the API base URL/port the
   rocm-inference server will expose. Does it already do vision and
   `response_format` JSON schema?
7. On the Pi: local model fallback, or always use the x86 box over the LAN?
8. Default for **hollowing**: always offer it, or only above a volume threshold?
9. Should the review report be HTML in the job dir, or also something
   phone-friendly (served by a small HTTP endpoint on the Pi)?
10. Licence for this repo?
