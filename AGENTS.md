# Agents

Guidance for AI agents (and humans) working in this repository. Read
[PLAN.md](PLAN.md) first; it is the source of truth for scope and architecture.

## What this project is

An unattended `.stl` → `.goo` toolchain for resin (MSLA) printers. Perl
orchestrates; compute-heavy kernels live in XS/C with an optional HIP backend.
A local LLM/VLM, reached through an OpenAI-compatible HTTP API, makes
*judgement calls* (orientation intent, which holes are functional, resin settings
from a datasheet, risk review), but **every AI decision is checked by
deterministic code** before it reaches the output.

## Hard rules

1. **The LLM never emits geometry or raw print parameters that go to the file
   unchecked.** It picks from candidates, or returns JSON that is validated
   against a schema and against profile limits. Reject and retry, never "fix up".
2. **Same input + same profiles + same seed = byte-identical `.goo`.** Record
   model name, prompt hash and AI answers in the job log so runs are replayable
   with `--replay` and no AI.
3. **Must run on Raspberry Pi 5 (aarch64, 16 GB) without a GPU.** The HIP path
   is an accelerator only; the CPU path is the reference and must produce the
   same layers (pixel-exact, or within a documented anti-aliasing tolerance).
4. **Never remove or close holes the model was designed with.** Through-holes,
   drain holes and openings that exist in the input are preserved; only
   *enclosed* cavities get new drain/vent holes.
5. **Supports are minimal and justified.** Every support point must be traceable
   to a reason (island, unsupported overhang beyond the cantilever limit, peel
   load). No blanket "every face below N degrees" support.

## Conventions

- Perl: `use v5.36;` (Raspberry Pi OS Bookworm ships 5.36). Strict, warnings,
  signatures. Core modules only (`JSON::PP`, `HTTP::Tiny`, `IO::Compress::*`,
  `Getopt::Long`, `POSIX`, `Storable`, `Time::HiRes`) unless PLAN.md lists the
  dependency. No Moose; plain packages or `class` only if we bump Perl.
- Layout: `bin/` (CLI + MCP server), `lib/STLSlicer/…` (modules),
  `xs/` or `src/` (C), `hip/` (kernels), `profiles/printers`, `profiles/resins`,
  `t/` (tests, `prove -lr t`), `t/data/` (tiny fixtures only).
- Units: millimetres, seconds, mm/min for speeds (as GOO stores them), µm only in
  printer pixel pitch. Name variables with the unit when it is not mm (`_s`, `_um`).
- GOO is **big-endian**. Write with `pack` using explicit `>` modifiers.
- Each pipeline stage reads/writes a documented intermediate (JSON metadata +
  binary blobs in a job directory) so stages can be run, cached and tested alone.
- Large scratch data (layer bitmaps, voxel grids) goes in `/dev/shm` or the job
  dir, never in the repo. Follow the rocm-hip zero-copy pattern for GPU buffers
  (`/dev/shm` file → `mmap` → `hipHostRegister`, no `hipMemcpy`).

## Testing

- Unit tests for every encoder/decoder (RLE round-trip, header field offsets).
- Golden tests: decode a reference `.goo` produced by the vendor slicer for the
  same simple mesh and compare header + layer images.
- A CPU-vs-HIP layer equivalence test whenever the HIP backend is touched.
- Don't commit generated `.goo`, `.stl` (outside `t/data`), `.gguf` or renders.

## Git

- Commit to the branch that is checked out; don't create branches unless asked.
