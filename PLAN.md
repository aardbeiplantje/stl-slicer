# PLAN: unattended STL → GOO toolchain for resin printers

Status: M1, M1b and M2 done; v0 of M3–M7 and M11 built; none of stl2goo's own output is test-printed yet. Date: 2026-12-23.

## Progress

| Date | What |
|---|---|
| 2026-12-22 | Plan rev 1 (standalone tool), then rev 2: tool calls in aicli, C engine, the slicer never calls an LLM. aicli integration facts checked with the aicli session (§8.2). |
| 2026-12-22 | GOO V3.0 **verified** on the whistle file that printed (§7, `docs/goo-format.md`): every field, checksums, the RLE length rule. The whistle analysed: 0 islands, a suction cup sealed by the plate (§13). |
| 2026-12-22 | **M1 done**: `libstlslice` (C) + XS + `bin/stl2goo` (`slice`, `info`, `decode`, `profiles`). Compared with Lychee's file: header and all 1963 per-layer settings identical, layer pixels IoU 0.995–0.999. Fixed the transition ramp (step = Δ / T). 52 tests. About 22 s for the whistle, single-threaded. |
| 2026-12-22 | Resin profile `default` = SUNLU ABS-Like Grey (confirmed), density 1.10 g/ml from the TDS. The ARM (aarch64) build is deferred to M10. |
| 2026-12-22 | Pushed to GitHub (`aardbeiplantje/stl-slicer`, branch `main`), MIT licence. |
| 2026-12-22 | Test run from a clean build: 52 tests pass. Whistle sliced in 22 s with 21 MB RSS; byte-identical on re-run; all 1963 layers decode and checksum; pixel volume 38177 mm³ vs Lychee 38213 (−0.1 %); per-layer settings identical; mean IoU 0.998. Refusals return exit 2. `goo-dump` no longer reports undecoded (sampled) layers as bad. Not yet test-printed. |
| 2026-12-22 | Second reference job: Lina Maze (obj_2, 172k tris) and Maze Cover (obj_1, 18.5k tris), sliced together by Lychee as `kerst_puzzle_dooske.goo` (3169 layers, raft + supports, binary pixels although the header says aa 8). stl2goo slices each part alone in 29 s / 37 s, valid and byte-identical on re-run. The maze stands upright on the plate in Lychee's job; our slice at the same spot matches it with mean IoU 0.995 over 3120 layers (min 0.985, edge pixels only). Cup prototype on Lychee's job: the upright maze holds a plate-sealed cup of ~707 mm² over its whole height; the tilted cover adds up to ~1670 mm² (z 2–67 mm), so peak FEP load ≈ 3100 mm² (about twice the whistle). The cover's inner pin tip floats free for 2 layers at z 89.4 mm. Gaps shown: one STL per job (now planned as M1b, §5.9), no supports/raft (M4). Print running, result pending. |
| 2026-12-22 | **M1b done** (multi-part plates, §5.9): repeated `--stl`, `--copies`, `--gap`, `--scene` with per-part rotate/at/z/copies; deterministic layout (nearest the centre, then centred), bounding-box collision check, `parts[]` in the result; a single part is byte-identical to M1. 92 tests. The maze placed at Lychee's spot lines up to the pixel (shift 0, IoU 0.995). The cup check showed the cover must be flipped (`rotate [180,0,0]`): as in the STL, its cap closes over a plate-sealed cavity and traps ~109 ml of resin. Flipped, ~0.3 ml (a pocket in the cap face), cup ~1890 mm². |
| 2026-12-22 | **M3 engine done** (§5.3): `stl2goo orient` ranks ~25 candidate orientations per part with engine numbers (islands, 3 mm cantilever, shallow overhang, suction cups, trapped resin, peel load) and writes PNG renders for the VLM; `slice --orient auto` takes the best one that needs no supports; `cosmetic` sides stay off the plate; every slice lists each part's risks. Calibrated on the whistle (prints as given). **Fixed a raster bug**: an edge shared by two triangles was interpolated from opposite ends, so a row sample exactly on the shared point could drop a whole row (found on a synthetic hollow box; the whistle and maze outputs were not affected). **Print time** now matches Lychee within 8 s (lift2/retract are total distances). 139 tests. |
| 2026-12-22 | **M2 engine side**: job dirs with `stl2goo inspect` (parts, hashes, ranked orientations, renders), `plan` (choices JSON: per-part orient/cosmetic/at, supports, hollow, gap, notes → layout, verify, `plan.json`, `plan_hash`, `report.html` with the single human check written from engine flags), `export` (only with the current hash of a clean plan, inputs unchanged), `replay` (byte-identical rebuild). **Slicer ~2.6× faster**, byte-identical output: runs between span edges instead of per pixel, edge table kept in x order (whistle 22 → 9 s, maze plate 88 → 31 s). 176 tests. |
| 2026-12-22 | aicli `main` (c53174a) now has per-tool job timeouts (`timeout =>`, `AI_<TOOL>_TIMEOUT`) and several offered files per result (`[aicli file]` lines), §8.2 items 1–2. Still open there: live progress lines, GPU devices in compose. |
| 2026-12-22 | **M2 aicli patch** (`aicli/0001-slice-tools.patch` against aicli fbf20e7, `git am`): job tools `slice_inspect`, `slice_plan`, `slice_export` run `stl2goo` through `tools::_run`, paths through `_path`, refusals back with their options, renders/report/.goo offered as `[aicli file]` lines. Offered only when stl2goo is found (`AI_STL2GOO` or PATH). aicli test `t/206_slice_tools.t`: 62 tests (stand-in program, plus a cube through all three steps with the real engine). aicli's own suite: no new failures. Not applied to aicli `main` yet. |
| 2026-12-22 | **M4 v0 (supports)** (§5.5): `src/support.c` plans tips layer by layer on a voxel grid (islands, cantilever beyond 3 mm, shallow overhangs over the flag limit, peel load of a lifted part) with a greedy cover, builds base cone + shaft + tip cone (12-sided, literal corner table) and a convex-hull raft as closed meshes that union with the part under the non-zero rule, and checks the supported part with the orientation measures on the same grid. `plan` (supports auto) tries the part on the plate first, then lifted 5 mm on a raft; the supported part is a binary STL in the job dir, its sha256 in the plan, checked by export. `auto` orientation falls back to the best candidate that needs supports. Report: how many supports and why, lift/raft, marks, resin. The maze cover with its relief kept up (+z cosmetic): tilted 45°, 8 supports, raft 680 mm², 0.8 ml, check clean, 3358 layers in 10 s, replay identical. The whistle as given: 0 supports. Whistle slice byte-identical to before. 221 tests. |
| 2026-12-22 | **M5 v0 (hollowing, drain holes)** (§5.4): `src/hollow.c` erodes the part by the wall (2 mm) with an exact 3-D squared distance transform on a voxel grid; the cavity (pieces ≥ 1 ml) becomes an inward-facing voxel shell added to the mesh, so the non-zero rule removes it everywhere (slicing, checks, support planning) and supports inside it, which hold the inner roof, still print (flagged internal: no visible mark). Drain planning finds air that cannot reach the outside (the plate is a wall): a drain at the lowest layer and a vent at the highest, the shortest way through the wall, sides unless the part is lifted, not in front of a support; holes are cylinders the rasterizer cuts from each sub-row span (exact), also in the checks. Existing openings count (an open cup gets none). `plan`: hollow auto/yes/no, the offer (solid vs hollow ml) always in the report, auto when it saves ≥ 10 ml and a quarter; closed voids in the model get holes without hollowing. A 40×40×30 block: hollow, 15.3 ml instead of 48, 56 internal supports, 2 side holes, clean; sliced pixels checked (hole open, wall solid, cavity empty). The puzzle: maze stays solid (would save 2.2 ml), cover too thin. Whistle byte-identical. 251 tests. |
| 2026-12-22 | **M6 v0 (resin profiles from datasheets)**: `stl2goo profiles --new ID [--from BASE] --data JSON|--data-file F [--replace]` merges a datasheet's values onto a base resin; only known keys, each within its limits, every printer and layer height validated as a job would use it; the result is written to the first profile folder. Datasheet exposures are marked `datasheet (not printed yet)`, warned on stderr, and a plan with such an exposure lists the risk. `STL2GOO_PROFILES` takes several folders (built-ins last). A resin's `support_model.cantilever_max_mm` (or `supports.cantilever_mm`) feeds the orientation and support checks; `hollow`/`drains`/`supports` blocks reach Prepare. aicli patch: `slice_profile` (list/show/new; new resins go to `slices/profiles` of the workspace), aicli test 87. 284 tests. |
| 2026-12-23 | **M7 v0 (calibration plate)** (§8.4): `stl2goo calibrate [--printer --resin --layer]` generates a 70×34 mm plate (row A: posts with flat arms of 1–10 mm, the engine measures them as cantilevers up to 10 mm and no islands; row B: pins Ø 0.3–1.5 mm; row C: vertical holes Ø 0.5–2.5 mm cut by the rasterizer; a key block), slices it as it is (no supports) in about 1 s (400 layers at 0.03 mm, about 1h19m, 6.4 ml), byte-identical on re-run, and writes `calib.json` (every feature, its size and place) and `report.html` with a labelled SVG drawing and what to photograph. `calibrate --job D --survived JSON` takes thresholds (each must be a size on the plate, or none) and the plate result: ok writes `support_model.cantilever_max_mm`, `supports.tip_d_mm` (never below 0.4), `support_model.hole_min_d_mm`, marks the exposure `printed ok (calibration plate ...)` and appends to `calibration[]`; under/over change the exposure by +15 %/−13 %, adhesion the bottom exposure by +25 %, all marked not printed. A plate made with another exposure is refused. Profiles are written to the first profile folder. aicli: `slice_calibrate` (job), aicli test 107. 327 tests. |
| 2026-12-23 | **Parallel slicing**: the rasterizer runs in `STL2GOO_THREADS` threads (default 4, so inference keeps the rest of the cores): rounds of 8-layer batches, one rasterizer per thread, the main thread writes and sums the layers in order, so the `.goo` is byte-identical for any thread count (test with 1, 2, 3, 5 and 16 threads) and to the single-threaded build. The last global state (the qsort context) is gone. Whistle 8.7 → 2.6 s (4 threads), 1.5 s (8); maze plate 24 → 6.6 s; RSS +1–10 MB. 337 tests. |
| 2026-12-23 | Resin `default` gets the SUNLU ABS-Like **bottle label** (photo from the user): monochrome LCD exposure 1.5–4 s, bottom 10–60 s, 5 bottom layers (RGB 4–12 / 20–80 / 5 kept for the record), 405 nm, storage 15–35 °C, two years, wash in > 95 % alcohol. The printed 2.6 s / 40 s / 5 are inside. A resin's `datasheet` ranges are now checked: `profiles --new`, `calibrate` (an exposure step that leaves the range) and `plan` (a risk) warn when an exposure or bottom-layer count is outside them. |
| 2026-12-23 | The user's other resins as profiles (labels photographed; Inslogic's pages rate-limited and its TDS link 404, so the values come from search results and are marked not printed): `inslogic-nylon-tough-grey` (Inslogic monochrome range 2–4 s / bottom 10–60 s, post-cure 5 min; 2.6 s at 0.03 mm, 3.0 s at 0.05 mm) and `inslogic-flexible-70a-black` (no Inslogic exposure published; 5 s at 0.05 mm and 55 s × 5 bottom layers from one user review; Shore 70A, post-cure 5 min without heat; cantilever 2 mm as a cautious guess). Fixed `profiles --new`: a new resin no longer inherits the base's layer table as printed (marked "copied from ... not printed with this resin"), nor its datasheet or calibration history; a layer table in the data replaces the base's. |
| 2026-12-23 | **Exact support contacts** (M4 open item): after the grid plan, a vertical ray through each tip finds the mesh surfaces at its (x, y); the tip moves onto the nearest underside (the grid could leave it up to half a cell, ≥ 0.25 mm, in air or buried) and an on-part foot onto the nearest top surface; tips with no underside within a cell and shafts that would cross the part are counted (plan risks, report). The maze cover: 8 tips moved by up to 0.10 mm, none in air. Report uses the resin's tip diameter. Maze print result: fine; Lychee's many supports left marks on the cover's Christmas-tree relief (keep tips off cosmetic detail). |
| 2026-12-23 | **Small designed openings** (`src/openings.c`, `Openings.pm`): the mesh is cut every 0.3 mm across z, x and y; the cut segments are oriented by the face normal and linked into loops by their exact end points, and a loop with negative area is a hole in that section. Holes ≥ 0.2 mm that run ≥ 3 sections, narrower than the resin's `support_model.hole_min_d_mm` (from the calibration plate; 0.8 mm when not calibrated), are listed per part in `plan.json` (`small_openings`) and as a plan risk; they are kept as designed. Found on the whistle: 0.76 mm along z (likely its air slit) and two 0.2 mm features; none on the maze parts; 0.1–0.5 s per part. |
| 2026-12-23 | **Support clearance**: the maze print (Lychee) came out with a support's base pad fused to the rim of the lid's end face (photo; cut off with a knife). Each support is now checked along 12 vertical lines around its base and shaft (its radius + `clear_mm` 0.3), below the tip cone: a part surface crossing a line in that height range, or the line lying inside the part, counts as `touch_part`, a plan risk and a report line. Our plan for the lid (8 supports on a raft, lifted 5.7 mm) and the hollow block (56 internal supports) have none. |
| 2026-12-23 | **Auto moves on when supports fail**: photos of the maze cover (Lychee) show the tree relief on the cylinder's side (+x in the file, with more relief at -x) and the snowflake on the closed end (+z). Our earlier plan marked only +z cosmetic and chose c15 (tilted 45° about y), which turns the tree side down at 45°: no tips on it, but layer steps on the relief. With +z, +x and -x cosmetic, auto picked c14, where supports left 5 mm² of 4 mm cantilever, so the plan was not clean. Now `orient auto` with `supports auto` tries the next candidate that keeps the cosmetic sides up (c16, tilted -45° about x: clean, 8 supports, all on the open end's rim), lists the skipped one as `orient_skipped` with what was left, and says so in the report; if none is fixed it plans the first again and reports its problem. An explicit orientation is never changed. The 4 mm cantilever left in c14 was a planner bug, fixed below. The -x relief is a Christmas stocking (photo), and the Lychee print shows layer bands across it. c16 tilts about x, so the tree and stocking stay vertical walls (fine lines, no terraces). The alternatives are worse: upright (c0) is a 1182 mm² suction cup with a 1227 mm² flat ceiling; lying on the plain +y side (c4, 4.5 h instead of 10.5 h) needs 173 supports, 56 of them inside on the maze surfaces, and is still not clean. Idea: rank the cosmetic-safe candidates by how close the cosmetic normals stay to horizontal, and offer a thinner layer for cosmetic parts. |
| 2026-12-23 | **aicli patch landed** on aicli `main` (by the aicli session): 1486867 is the patch as it is (`git am -3` onto 5722ebb, clean), d6f834e removes `slice_profile`'s `timeout => 60`, which had no effect because aicli reads a row's timeout only for job tools; `slice_profile` gets `AI_TOOL_TIMEOUT` (120 s) like `bash`. aicli t/206: 107 tests pass with the stand-in and with the real `bin/stl2goo`. `aicli/0001-slice-tools.patch` stays here as the record of 1486867. |
| 2026-12-23 | **On-part support feet reach the surface**: the grid puts an on-part foot on the highest solid within the base radius, so on a curved or sloped floor the surface under the support's axis could be more than a cell lower. The exact-contact pass only snapped within a cell, which left the foot in air as an island. It now moves the foot down to the first top surface under the axis. The maze cover lying on its plain side (c4) had 14 such islands and 173 supports and was not clean; now it is clean on the plate with 96 supports (56 inside on the maze, so auto still prefers c16). Test: a block over a 45° ramp (t/06). 385 tests. |
| 2026-12-23 | **Short tips no longer cover their neighbours** (the c14 gap): a tip whose cell sits right above the part one layer down, within the foot radius, is too short to build and is skipped. But the cells within its reach (about 2.9 mm) were already marked as covered, so none of them got a tip. On the tilted maze cover (c14) that left 5 mm² at 4 mm next to a 0.6 mm inner lip at the open end. The greedy step now never places a tip on such a cell; when no other cell is near, only that cell is left to the part. The cover's c14 is now clean with 8 supports, all within 1.6 mm of the open end's rim, and auto picks it (tilted about x like c16, so the tree and stocking stay vertical). Test: a thin flange beside a plate (t/06); it failed before. 388 tests. |
| 2026-12-23 | **Tips off cosmetic sides**: the exact-contact pass keeps the outward normal of the face each tip touches (`n_top`). A tip counts as on a cosmetic side when that face is within 60° of the side and lies in the outer half of the part toward it, so an inner wall or lip facing the same way does not count; tips inside closed cavities are left out. The plan lists them per side (`supports.cosmetic_tips`), as a risk and in the report. `orient auto` with `supports auto` treats them like an unfixed orientation: it tries the next one that keeps the cosmetic sides up. When every option has them, it plans the first clean one. On the maze cover (+z, +x, -x cosmetic) the first version counted a 0.6 mm inner lip at the open end as -x; with the outer-half rule c14 has none and is chosen. Tests: t/06 (counting, with a turned part), t/12 (fallback). 399 tests. |
| 2026-12-23 | **Cosmetic ranking and layer advice**: with cosmetic sides, `orient auto` ranks the candidates that keep them up by score plus a layer-line cost per side: 0 when the side faces up or is a vertical wall, up to 25 at 45° (sin 2a), and more when it leans down. Each placed part lists `cosmetic_tilt` (degrees from up per side), and the report says per side whether it faces up, is a wall or leans. When a side leans and the resin has a thinner calibrated layer than the job's, `layer_advice` in the plan and a report line give that layer and the print time at it. The maze cover with the Inslogic Tough resin at 0.05 mm: +z leans 45°, 0.03 mm in about 10.5 h instead of 6.5 h. The default resin has only 0.03 mm, so no advice there. t/13. 417 tests. |
| 2026-12-23 | **aicli: name every decorated side**: aicli d98596a (by the aicli session) changes the `cosmetic` description of `slice_plan`: the model is to look at the renders and name every side with relief, engraving or text, not only the top. Only sessions started after it get the new text. |
| 2026-12-23 | **Drain holes off cosmetic sides** (M5 open item): the cosmetic sides, turned into the plate frame, go to the hole planner (`drains.avoid`). A hole whose direction is within 60° of one ranks after every other way out. Each hole in the plan names the cosmetic side it still goes through (`cosmetic`), with a risk and a report line. Hollow 30 mm cube on the plate: with its holes' side marked cosmetic, both move to the opposite side. With all four sides cosmetic, the drain still goes through one (the plate seals the bottom) and says so, and the vent goes up through the top. t/07. |
| 2026-12-23 | **Supports go around the part** (M4 open item): a support that would stand on the part (not inside a closed cavity) now looks for a way around it. Below its tip cone it goes aside at 45° to a knee, then straight down to the raft or plate. The nearest knee wins, up to `route_max_mm` (10 mm; 0 turns it off). Every cell of the rod and the column, widened by its radius plus the 0.3 mm clearance, must be air, and knees may lie outside the part's footprint. It is built as a tip cone, a slanted 12-sided rod and a column with its base cone. The raft covers the knees, and the clearance and through-part checks follow the new path. A slab half over a low step: 5 of 6 supports that stood on the step go around it, and the result is clean and byte-identical. The maze cover lying on its side: 8 of 56 inside supports go around; the rest are deep in the tube with no way out at 45°. Plans count them (`supports.routed`), and the report says so. t/06. 433 tests. |
| 2026-12-23 | **M5 lattice**: a hollow part's cavity can hold a lattice of struts along the four body diagonals (±1, ±1, 1), 1.5 mm thick on a 10 mm grid, anchored at the part's corner. Each strut leans 55° from level, so it builds on itself and needs no supports; it holds the inner roof from below instead of internal supports. Plan choice `lattice` (`auto`, the default, `yes` or `no`; CLI `--lattice`). Auto tries it when the plain hollow plan needs ≥ 20 supports inside, keeps it when its plan is clean, and records the offer (supports inside and resin, with and without). A 40 mm cube on the plate: 57 supports inside and 17.3 ml without, 0 and 21.2 ml with (the lattice is 5.4 ml); export and replay byte-identical. The report says which and why. t/05, t/07. 476 tests. aicli b676b2e names `lattice` in the `slice_plan` `choices` description (live after its next deploy). |
| 2026-12-23 | **M11 v0, proposals for own designs**: part choices take `design` (`downloaded`, the default, or `own`) and `accept` (proposal ids). Proposals are made only for `own`, and accepting one on a downloaded part is refused (exit 2, options `own`). The first proposal is `vent`: a hole at the floor of each suction cup of the chosen orientation, meaning air that, while a layer prints, is open only toward the vat. Each cup of at least 100 mm² gets one. It is found by a cups mode of the drain planner (the same per-layer venting as the suction measure), kept off cosmetic sides, and dry-run on the part as oriented. The proposal gives the cup before and after; accepted, the hole is cut in the part as printed and the check confirms the cup is gone. A 20 mm open cup on the plate: 256 mm² → 0 with one 3 mm hole at the floor, export and replay byte-identical. The report offers each proposal with the exact `accept` to use. AGENTS.md rule 5 now says so. t/14. 465 tests. |
| 2026-12-23 | **Raft chamfer** (M4 open item): the raft's edge slopes in at 45° by `raft_chamfer_mm` (1 mm, at most the raft's thickness and margin): full size on the plate, 1 mm smaller at its top, so a scraper gets under it. The top is the same hull around the same feet at the smaller radius (the hull keeps its vertices, so top and bottom pair up). The plan records it and the report says so. The maze cover (c14, lifted 5.7 mm, 8 supports, raft 628 mm²): clean, replay identical. t/06. 478 tests. |
| 2026-12-23 | **Tip size from the load** (M4 open item, §5.5 step 3): a lifted part hangs on its raft tips while it peels. When its plan has to add tips for that load, it is planned again with the tips it needs anyway made wide enough to carry it (in 0.05 mm steps, up to `tip_d_max_mm` 0.6), and only the rest is added as more tips. A 20 mm cube on a raft (27 base tips): a peak load of 2000 mm² gives 0.45 mm tips and no extra tips instead of 5; 6000 mm² gives 0.6 mm tips and 43 supports instead of 96. The plan records `tip_d_mm` and `tip_d_from_mm`, and the report says why. t/06. 486 tests. |
| 2026-12-24 | **The lattice follows the roof** (M5 open item): each line of the lattice is walked up through the cavity and split into runs (from the floor or a wall up to where it meets solid). A run is kept only when no solid lies within `hollow.lattice_roof_mm` (default half the strut, 0.75 mm) of its top end in its last layer; a run that ends on a wall holds nothing and is left out (< 0 keeps every strut). Since every run starts on solid, a kept strut never starts in the air. 40 mm cube: 36 of 148 struts, 1.2 ml of lattice instead of 5.4, still 0 supports inside, 17.0 ml in all (the plain hollow plan: 17.3 ml with 57 supports inside); 80×60×25 box: 7.4 ml instead of 10.4, the same 29 supports inside. Found on the way: the shallow-overhang measure (orient.c and the planner) counted a thin strut as new solid hanging free, because over the 2 mm window it moves further than its own width; it now measures from any solid in the lower layer, so a 55° strut is steep. And a hollow part whose solid form had no shallow overhangs is planned again with shallow tips when its check finds some. Whistle (c0, 0 supports) and cover (c14, 8) unchanged. Report: how many struts are kept. t/07. 491 tests. |
| 2026-12-24 | **Calibration plate v2** (M7 open items): the base is 80×64 mm and has two more rows. Row D: ramps whose unsupported underside rises at 10–45° from level; the shallowest clean one becomes `support_model.overhang_min_deg`, which the profile passes on as `supports.slope_deg` (the orientation check measures shallow overhangs at that angle, the planner supports them, the risk names it; 25° until calibrated). Row E: square islands of 4–144 mm², each held only by one 0.4 mm tip on a 1 mm shaft; the largest that stayed gives `supports.tip_area_per_load` = 2 × tip area / that island (0.002 until calibrated). `--survived` takes `slope_deg` and `island_mm2` for a v2 plate (required with `plate: ok`, refused with the options when not on the plate); v1 plates still apply without them. Same print time (1 h 19 min), 13.4 ml instead of 6.4. The engine sees row E as islands (its cell is wider than the tips), as expected for a plate meant to fail. t/09. |
| 2026-12-24 | **Tree supports** (M4 open item, branching): after the tips are snapped, supports that stand on the raft or plate (not on the part, not inside a cavity, not already routed) are grouped in a fixed order, up to 4 within `merge_mm` (6 mm) and no more tip area than one shaft carries. The trunk stands under the group's centre; each member goes from below its tip cone at 45° to the trunk's axis, and the trunk's column is built once, from the highest knee. Rods and trunk must pass air with the 0.3 mm clearance, else the farthest member drops out. Rods are at least 1.2 cells thick, so the check's grid sees each layer overlap the one below (a thinner rod read as a row of 1-cell islands on the maze cover). Same tips, fewer columns: a shelf 726 → 376 mm³ of supports (raster), the mushroom 179 → 136; the maze cover c14: 0.71 → 0.50 ml and the raft 628 → 463 mm², c16: 0.72 → 0.65 ml; clean, replay identical. The plan counts `trunks`/`merged`, the report says so. `Makefile.PL` now rebuilds the XS glue when `stlslice.h` changes (a stale struct size crashed it). aicli 8292d67 takes the calibration plate's `slope_deg`/`island_mm2`. t/06. |
| 2026-12-24 | **Resin as cured**: the plan's `resin_ml` and `support_ml` came from the mesh's signed volume, which counts overlapping shells (tip cones in the part, trunks, the raft under the bases) more than once. `_prepare` now also slices the supported mesh into binary layers (about 20 M cells, at least 0.1 mm; `ss_mesh_cured_mm3`) and the plan uses that: the shelf with trunks 4.56 ml (the printer's own slice: 4.58; the mesh sum said 4.62). Supports are the cured total less the part's exact volume, never below 0. |
| 2026-12-24 | **Datasheets per run** (M6 open item, reading the TDS): no bulk scraping of maker sites. When a job needs a resin with no profile, the model finds its TDS with aicli's SearXNG `search` (deployed), saves that one PDF with `fetch` + `output` (aicli dcbccdc: PDF or text only, 20 MB, journaled; squid has no domain allow-list, ports 80/443 only), and `stl2goo datasheet --pdf F [--url U]` (or `--text F`, e.g. aicli `read_document`'s output) reads it: pdftotext with a fixed argv, no network. Every value comes with the line it was read from (exposure and bottom exposure ranges, the light intensity they assume, lifts and speeds, wavelength, density, viscosity, shrinkage, Shore D, tensile, elongation, flexural, impact, HDT, post-cure, the date, from the file name when the text has none); test-method codes (ASTM D2240, ISO 527) and temperature notes are not taken as values; nothing is made up. `data` goes straight into `profiles --new` (the maker's ranges under `datasheet`, which plans check exposures against), and `missing` says what to find elsewhere (Inslogic's TDS has no print settings; they are on its product page). Read correctly: Elegoo ABS-Like 3.0 (every field), Inslogic Nylon-Like Tough and ABS-Like Pro (properties). CLI output is UTF-8 now. Existing databases looked at: Maker Trainer (crowdsourced exposure wiki), Photonsters (settings, mostly Anycubic): exposures, not datasheets. t/15 (made-up sheets in both layouts; no maker text in the repo). 564 tests. |
| 2026-12-24 | **Exact footprints in the layout** (M4/§5.9 open item): parts are kept apart by their real xy footprint, not their bounding box. `ss_mesh_footprint` marks every cell of a 0.5 mm grid that a triangle's projection meets (a separating-axis test per cell, so it never misses one); a supported part's footprint includes its raft. The placed parts are grown by the gap (a disc of gap + √2 cells, one more cell for a part off the grid) into a plate grid, and a new part is tested against it with string ANDs. A spot whose bounding box clears every placed part is taken as before, so layouts that do not nest are unchanged (the maze plate is identical); only where boxes would be too close is the footprint compared, with the part moved onto the grid. If the spot nearest the centre leaves a part without room, the parts are laid out again in rows from the plate's corner. Four 60 mm L shapes: 3 fit by boxes, 4 by footprints (one in the notch of another, 24 mm off diagonally); a 15 mm part goes into the 30 mm hole of a ring, and with an 8 mm gap it does not. Fixed `at` positions are checked the same way. t/03. 578 tests. |
| 2026-12-24 | **Even walls** (M5 open item): the cavity shell is no longer made of voxel faces, which made a 2 mm wall anywhere from 1.35 to 2.39 mm on a 60 mm sphere (cells from the diagonal: 0.52 mm there, about 0.9 mm on a 100 mm part). It is a surface net on the distance field: the depth past the wall is kept per cell (1/32 cell), each dual cell the surface passes gets one vertex at the mean of its edge crossings, and each edge from a cavity cell to another gives a quad with its normal into the cavity; cells made solid by the lattice or a dropped piece cross halfway. The depth now counts half a cell for the part's surface, so the wall is at least about what was asked: the sphere's 2 mm wall is 1.89–2.27 mm (mean 2.16). The sliced volume matches the mesh (closed shell, also for an inside-out part), `cavity_mm3` is the shell's own volume, and valgrind is clean. The wide 80×60×25 box with a lattice now keeps 140 of 296 struts and needs no internal supports (it had 192 and 29): the roof is 0.26 mm lower against the lattice. With the old depth, the smooth shell gives exactly the old 192 and 29. Prepared parts of old jobs are reused by sha, so replay is unchanged. t/07. 581 tests. |

Next, needing the user: the model eval (§8.5) on the user's machine; test
prints of the re-sliced whistle, the maze cover with our plan, a hollow part,
and the calibration plate (`stl2goo calibrate`) for the default resin.
Next without them: the rest of the M4/M5/M11 open items (§10).

## 1. Goal

Feed in an `.stl`, a printer profile and a resin profile; get back a `.goo` that
prints on the first try, with at most **one short human check**. That check is a
review report saying what will happen and why: orientation, supports, holes,
expected time and resin use, and the risks.

Constraints from the brief:

| Constraint | Consequence |
|---|---|
| Language: C wherever it helps, Perl where it glues | The engine is a C library (`libstlslice`) with a CLI (`stl2goo`) and a thin XS binding (`STLSlicer`, built with ExtUtils::MakeMaker, so no extra CPAN tooling). Perl holds profiles, job dirs, report HTML and the aicli glue. |
| Any Linux host; x86_64 first, **aarch64 deferred** | Plain C99 + POSIX, no x86 intrinsics in the reference path, so an ARM build stays possible. Building and testing on ARM is deferred (§10, M10). The Pi is **not** a target host: it is only a browser client of aicli. |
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
| `bottom_xy_comp_mm`, `hole_comp_mm` | elephant foot and small-hole closure compensation |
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

Not yet: Fibonacci-sphere and refined candidates, staircase error, hole axis
preference.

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
| `slice_profile` | `action` (list/printer/resin/new, and datasheet with `path` once aicli has it), `id`, `from`, `data` (JSON), `replace` | profile listing, one profile, or a new resin: stl2goo validates every value and every printer/layer before it writes (built: not a job) | the refusal with its options, or the stored profile and warnings |
| `slice_calibrate` | `printer`, `resin`, `layer`, or `job` + `cantilever_mm`, `pin_d_mm`, `hole_d_mm`, `slope_deg`, `island_mm2` (v2 plates), `plate`, `notes` (after the photo) | make the calibration plate, or write the measured constants (built: a job) | the plate's `.goo` and report, or the changes written to the resin |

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
3. **Progress** (nice to have, not built yet): `loop::spawn` keeps the child's output until
   it exits, so there are no live notes. A small `on_line` hook in
   `loop::spawn` and a custom job `start` that feeds
   `$note->(progress => ...)` would show `stl2goo`'s stderr lines
   (`progress: support verify 2/4`, `progress: layer 312/1200`) on the page's
   job list. That is the same mechanism the 3D and image jobs use.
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
| Resin settings from a datasheet | reads the TDS (`read`, `fetch`, a PDF via `bash pdftotext`, or a bottle photo), writes profile JSON | `slice_profile check`: schema, safe ranges, Beer-Lambert plausibility; marked "needs calibration" |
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
- Architectures (deferred, M10): the same goldens on aarch64 and x86_64,
  byte-identical. The code is already built for it (no `-ffast-math`,
  `-ffp-contract=off`, fixed processing order).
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
   **v0 done 2026-12-22** (§5.5 as built). Open: branching beyond one level (trunks that merge
   again; shared trunks since 2026-12-24, routing around the part instead of standing on
   it since 2026-12-23) (tips on cosmetic sides are counted and avoided
   by orientation since 2026-12-23), tip size per tip from the load it holds (wider tips for the peel load of a lifted part and the raft chamfer done 2026-12-23), exact footprints in the layout (done 2026-12-24)
   (each tip's contact is checked on the exact mesh since 2026-12-23), and calibrating
   `tip_area_per_load`, the cantilever limit and the shallowest overhang from prints (§8.4; the plate measures all three since 2026-12-24).
6. **M5 – hollowing (always offered), drain holes, cup detection.**
   **v0 done 2026-12-22** (§5.4 as built). Lattice instead of
   internal supports for big inner roofs and holes off cosmetic sides done 2026-12-23,
   only the struts that reach a roof and an even wall (smooth cavity) since 2026-12-24. Open:
   a denser lattice under wide flat roofs (now internal supports fill the gaps), a strut size from the roof load,
   the plug-free drain position for how the part is held after printing,
   and the cup model calibrated
   on the maze print.
7. **M6 – profiles from datasheets** (`slice_profile`), thicker bottom layers
   after the firmware test, adaptive lift. **v0 done 2026-12-22**: datasheet
   resins (`profiles --new`), validation, the not-printed risk, profile
   folders, the calibrated cantilever wired in, aicli `slice_profile`. Open:
   thicker bottom layers (firmware test), adaptive lift. Reading the TDS:
   `stl2goo datasheet` since 2026-12-24 (one sheet per run, found by the model
   through aicli's SearXNG search).
8. **M7 – calibration loop**: generated plate, photo reading, profile update.
   **v0 done 2026-12-23**: the plate (arms, pins, holes), its drawing,
   thresholds from the photo, the profile update and exposure steps, aicli
   `slice_calibrate`. v2 (2026-12-24): ramps 10–45° (the shallowest
   overhang) and islands of 4–144 mm² on one tip (tip area per area held).
   Open: an exposure matrix (per-layer exposure bands or grey
   levels), XY/hole compensation from measured sizes, a per-release plate
   (Ultra tilt), arms at several angles (the ramps cover the angle for now). Built since: `hole_min_d_mm` warns about designed openings
   that may close.
9. **M8 – HIP helper**, memory budget next to inference, CPU/GPU equivalence.
10. **M9 – more printers** (other GOO machines as profiles, then other
    encoders such as CTB behind the same interface), optional MCP wrapper,
    upload to the printer.
11. **M10 – ARM (aarch64) build** (deferred, 2026-12-22): build and run the
    test suite on aarch64 and check the goldens are byte-identical to x86_64.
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
    for suction cups. Open: chamfers, a flat to stand on, thicker walls,
    and proposals that make a better orientation possible (re-ranking with
    the change). aicli 7d18404 names `design`/`accept` in the `slice_plan`
    `choices` description (live after its next deploy).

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
session (§8.2). Rev 3: the resin is SUNLU ABS-Like Grey ("default resin",
density from the TDS); the firmware version does not matter for now; the ARM
build is deferred.

Still open:
1. Nice to have: a `.goo` from Elegoo's own slicer (CHITUBOX/VoxelDance
   Tango) to compare the strings and the volume unit.
2. **Test print** of the M1 output (agreed, after a working version: now).
3. **Does the Saturn 4 firmware honour per-layer Z** (thicker bottom layers)?
   A later test file; the firmware version is not needed before that.
4. **Where should the aicli patch live** while it is developed: in this
   repo's `aicli/` folder (my proposal), or straight on aicli `main`? It is
   five tool rows plus two small aicli changes (several offered files per
   call, and a line hook in `loop::spawn` for progress). This session can read
   aicli but not push to it.
5. **Approval gate**: aicli deliberately has no confirm step, so approval is
   the conversational "ok" plus `plan_hash`. Is that enough for you?
6. Which **main model** do you run in rocm-inference today, and does its
   `/v1/models` list `vision`? That decides `image` vs `look` +
   `AI_VISION_MODEL`. Also: would you add schema-constrained tool arguments
   to rocm-inference? aicli does not ask for them.

## 13. First real case: the Aztec death whistle (2026-10 print)

Input: `Aztec Death Whistle.stl` and the `.goo` you printed from Lychee
without supports, flat neck on the plate, 0.03 mm, "default resin"
(`profiles/resins/default.json`). It worked, but it was hard to remove from
the plate. Kept outside git (`*.stl`, `*.goo` and `*.lys` are ignored). The
`.lys` scene data is a proprietary, obfuscated format; we don't read it.

What the engine's analysis says (`tools/goo-dump.pl`, `proto/goo-cups.c`,
STL check in the scratchpad):

| Check | Result | Meaning |
|---|---|---|
| Mesh | 53 754 faces, 63.5 × 56.2 × 58.9 mm, 37.9 ml, one shell, **472 non-manifold edges, 20 degenerate faces** | typical real-world mesh. It slices fine with winding rules, but genus counting (§5.2) needs repair first |
| Islands | **0** | no layer needed support. Your "print as-is" call was right, and supports "everywhere" were over-support |
| Plate contact | **1245 mm²** at 40 s × 5 bottom layers | a large flat base, so stuck-on-plate is expected |
| Peel area | solid 640–1310 mm² per layer | on a non-tilting Saturn 4 |
| **Suction cup** | the skull is hollow and open at the neck. Standing on the plate, the **plate seals the opening**: from 0.1 to ~37 mm the inside is a cup open only toward the FEP, **430–840 mm²** of extra suction per lift. It is vented when the dome closes to the mouthpiece bore and side opening (≈37–39 mm) | effective peel area about doubles for 37 mm of print. The resin inside could not refresh each layer, and the sealed volume also holds the part to the plate when you remove it |
| Trapped resin | ~13 mm³ fully enclosed (small pockets, may be mesh artefacts) | negligible |

What this toolchain would have proposed:
1. **Same orientation** (mouthpiece up, nothing on the face), but **lifted
   ~3–5 mm on 8–12 small supports under the neck rim**, no raft under the
   opening. The neck then faces the vat, so the cavity is vented from the
   first layer, resin flows in and out every lift, the peel load drops to the
   solid area only, and removal means snapping a few tips instead of prying a
   1245 mm² base. No supports inside the dome: it self-supported.
2. Alternative: a slight tilt (10–20°) still on supports. It only helps if
   the part is off the plate. Tilting alone, standing on the plate, keeps the
   cup.
3. Report risks to flag: the windway slit (the sound depends on its width:
   check against `hole_comp_mm` once calibrated), elephant foot if it stays
   on the plate, and the uncalibrated support constants.

So Lychee was partly right: getting the part off the plate was worth a few
supports. But it was right for the vent and the removal, not for the
overhangs it supported.
