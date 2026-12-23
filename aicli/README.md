# aicli slice tools

`0001-slice-tools.patch` adds four job tools and one quick tool to aicli (made against aicli
`fbf20e7`; on aicli `main` since 1486867, with d6f834e, d98596a and 7d18404 on top, which
change only descriptions and a timeout; the patch here is the record of 1486867):

| tool | runs | gives the model |
|------|------|-----------------|
| `slice_inspect` | `stl2goo inspect --dir <ws>/slices` | the job's name, each part's orientation candidates (id, label, score, hours, `printable_now`, flags, measured numbers, risks), a picture per candidate |
| `slice_plan` | `stl2goo plan --job ... --choices JSON` | `clean`, the problems if not, `plan_hash`, risks; `slices/NAME/report.html` |
| `slice_export` | `stl2goo export --job ... --plan-hash H` | layers, print time, resin used; `slices/NAME/NAME.goo` |
| `slice_calibrate` | `stl2goo calibrate --dir <ws>/slices`, or `--job ... --survived JSON` after the photo | the plate's `.goo` and report, or the constants written into the resin and what changed |
| `slice_profile` (not a job) | `stl2goo profiles [--printer ID \| --resin ID \| --new ID --from BASE --data JSON]` | the profile list, one profile, or the new resin (path, warnings) |

All but `slice_profile` run as jobs: it answers at once, and the result comes into the chat
when it is done. The files stl2goo names come back as `[aicli file]` lines, so
the page shows the renders and the report and offers the `.goo` for download.
An stl2goo refusal (exit 2) is the tool's error, with the reason and the valid
options, so the model can choose again. The engine never calls a model.

## Setup

```
cd stl-slicer && perl Makefile.PL && make         # builds blib/ (XS)
export AI_STL2GOO=$PWD/bin/stl2goo                # or put bin/ on the PATH
# optional: export AI_STL2GOO_PROFILES=/path/to/profiles   (default: <workspace>/slices/profiles)
```

The tools are offered only when the program is found. Time limits:
`AI_SLICE_INSPECT_TIMEOUT` (900 s), `AI_SLICE_PLAN_TIMEOUT` (900 s),
`AI_SLICE_EXPORT_TIMEOUT` (3600 s), `AI_SLICE_CALIBRATE_TIMEOUT` (900 s).
`slice_profile` is not a job, so it gets aicli's `AI_TOOL_TIMEOUT` (120 s), like `bash`
(d6f834e removed the patch's `timeout => 60`, which had no effect).

## Tests

In aicli, `prove -I. t/206_slice_tools.t` uses a stand-in stl2goo. With
`STL2GOO=/path/to/stl-slicer/bin/stl2goo` it also takes a 10 mm cube
through all three steps with the real engine.

## The flow the model follows

The tool descriptions carry this, so nothing has to be added to the prompt.
A project file can make it stricter:

1. `slice_inspect` with the `.stl` files (one per line for a shared plate).
2. Look at the renders (`image` tool, when the model has vision) and the
   numbers. Prefer a `printable_now` candidate. Name every side with visible
   detail (relief, engraving, text), not only the top, in `cosmetic`: the plan
   keeps them off the plate, away from support tips and drain holes, and ranks
   orientations by how layer lines fall on them (d98596a).
3. `slice_plan` with the ids, and `notes` on why it chose them. If the plan
   is not clean, read the problems and choose again.
4. Show the user `report.html`. Its "one check before printing" box is the
   single human step.
5. `slice_export` with the `plan_hash`, only after the user agrees.

For a part the user designed, `choices` may say `"design":"own"`: the plan
then lists proposals (so far `vent`), and one is applied only when planned
again with `"accept":["vent"]`, after the user agrees (7d18404). Downloaded
models (the default) are never changed.
