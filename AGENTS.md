# Agents

Guidance for AI agents (and humans) working in this repository. Read
[PLAN.md](PLAN.md) first; it is the source of truth for scope and architecture.

## What this project is

An unattended `.stl` → `.goo` toolchain for resin (MSLA) printers, first the
Elegoo Saturn 4 (and Saturn 4 Ultra as a second profile). The engine is a C
library (`libstlslice`) with a Perl CLI (`bin/stl2goo`) over an XS binding.
It is used from **aicli** as `job => 1` tool calls (`slice_inspect`,
`slice_plan`, `slice_export`, `slice_profile`, `slice_calibrate`). The chat
model of aicli, served by rocm-inference, makes the judgement calls between
those steps.

## Hard rules

1. **The engine never calls an LLM.** No HTTP client, no API key. aicli tool
   children get no key by design. Judgement arrives as typed CLI/tool
   arguments, and the engine validates every one (ids exist, the candidate is
   within tolerance, values are inside profile limits). Refusals name the
   reason and the valid options so the model can retry.
2. **Every argument has a deterministic default**, so every tool works with no
   model at all (tests, `replay`).
3. **Same input + same profiles + same arguments = byte-identical `.goo`**, on
   x86_64 and aarch64 (`tools/cross-check.sh` compares the engine under
   qemu-user, PLAN.md M10).
   No `-ffast-math`. Use fixed-point or a fixed order
   where float order would change pixels. `job.json` records every input and
   decision, and `stl2goo replay <job>` rebuilds the output.
4. **Share the machine with inference.** rocm-inference holds most of the
   128 GB UMA. Stay inside the memory budget (`--mem-max`, default 2 GB),
   stream layer by layer, cap threads, and keep the GPU path opt-in with a CPU
   fallback when allocation fails.
5. **Never remove or close holes the model was designed with.** Through-holes,
   drain holes and openings that exist in the input are preserved; only
   *enclosed* cavities get new drain/vent holes. Any other change to the
   geometry (M11) is a proposal, made only for a part marked
   `"design": "own"` (the default is `downloaded`, which is never changed),
   and applied only when the user accepts it by id.
6. **Supports are minimal and justified.** Every support point is traceable to
   a reason (island, cantilever over the calibrated limit, peel load). No
   blanket "every face below N degrees" support.
7. **Numbers in the report come from the engine**, never from model prose.
   Model text (`notes`) is shown as the model's rationale, HTML-escaped.
8. **No `.goo` without a verified plan**: `export` needs the `plan_hash` of a
   plan whose verify pass was clean.

## Conventions

- C: C99 + POSIX, `-Wall -Wextra -Werror`, no x86 intrinsics in the reference
  path (an optional SIMD path must match the reference bit for bit). Check
  every return value. No global state, so the XS binding stays re-entrant.
- Perl: `use v5.36;`, strict, warnings, signatures. Core modules only
  (`JSON::PP`, `Getopt::Long`, `POSIX`, `Digest::SHA`, `IO::Compress::*`,
  `MIME::Base64`); XS built with ExtUtils::MakeMaker. Ask before adding a CPAN
  module.
- CLI output: one JSON object on stdout (the tool result), human messages on
  stderr. Exit code 0 means success; a refusal is a JSON `error` with
  `reason` and `options`, and exit code 2.
- Build: `perl Makefile.PL && make && make test` (the C engine is built as
  `src/libstlslice.a` with the strict flags in Makefile.PL; XS links it).
- Layout: `src/` (C), `STLSlicer.xs` (XS glue), `lib/` (Perl), `bin/`, `hip/`,
  `aicli/` (the aicli tool patch and its tests), `profiles/printers`,
  `profiles/resins`, `t/` (`prove -lr t`), `t/data/` (tiny fixtures only),
  `docs/` (verified formats: `docs/goo-format.md` is the GOO reference;
  `docs/progress.md` is the dated log, `docs/cases.md` the reference prints),
  `tools/` (dev tools, e.g. `goo-dump.pl`), `proto/` (throw-away prototypes,
  not part of the engine).
- Units: millimetres, seconds, mm/min for speeds (as GOO stores them), µm
  only for the pixel pitch. Name variables with the unit when it is not mm
  (`_s`, `_um`).
- GOO is **big-endian**. Write it with explicit big-endian packing
  (`pack ">"` in Perl, byte-wise stores in C), and keep one table of fields.
- A job dir is `<aicli project>/slices/<name>/`: `job.json`, per-stage blobs
  keyed by input hash, `renders/`, `report.html`, `<name>.goo`.
- Large scratch data (layer batches, voxel grids) goes in the job dir or
  `/dev/shm`, never in the repo. GPU buffers follow the rocm-hip zero-copy
  pattern (`/dev/shm` file → `mmap` → `hipHostRegister`, no `hipMemcpy`).
- The aicli patch follows aicli's AGENTS.md: async jobs, children only through
  `loop::spawn`/`tools::_run`, paths through `tools::_path()`, no shell, no
  threads, no new CPAN modules.

## Testing

- Run tests under a memory cap (`( ulimit -v 4000000; prove -lr t )`): the host
  is shared with inference, and a runaway test once got rocm-inference
  OOM-killed. Every test file stays under about 250 MB.
- Unit tests for every encoder/decoder (RLE round-trip, header field offsets).
- Golden tests on generated meshes (see `t/02_slice.t`); the same bytes on
  aarch64: run `tools/cross-check.sh out/cc some.stl` after changing `src/`.
- Vendor parity: decode a vendor-sliced `.goo` for the same mesh and compare
  header fields and layer images.
- A CPU-vs-HIP layer equivalence test whenever `hip/` changes.
- After changing how `src/` reads or walks a mesh: `tools/fuzz.sh out/fuzz 20000`
  (AddressSanitizer + UBSan; needs no `ulimit -v`, the grids are capped).
- aicli tool tests with a scripted model (aicli's `t/lib/TestAI.pm` style).
- Don't commit generated `.goo`, `.stl` (outside `t/data`), `.gguf` or renders.

## Git

- Commit to the branch that is checked out (`main`, pushed to
  `github.com:aardbeiplantje/stl-slicer`); don't create branches unless asked.
