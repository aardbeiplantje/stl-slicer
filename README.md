# stl-slicer

Headless, mostly unattended toolchain that turns an `.stl` into a ready-to-print
`.goo` file for Elegoo (and later other) MSLA resin printers.

```
model.stl ──► repair ──► analyse ──► orient ──► hollow/drain ──► support ──► slice ──► model.goo
                          │            │              │              │           │
                          └──── local LLM / VLM (OpenAI-compatible API) proposes,
                                deterministic code verifies ──► one human review
```

- **Language:** Perl (core modules first), hot loops in XS/C, optional HIP (ROCm) backend.
- **Runs on:** Raspberry Pi 5 (aarch64, CPU only) and x86_64 (CPU, or AMD GPU via ROCm/HIP).
- **AI:** any OpenAI-compatible endpoint (llama.cpp `llama-server`, or a ROCm inference
  engine). The AI never produces geometry; it chooses between candidates that code
  generated and checked, and writes the explanation.
- **Interfaces:** CLI (`stl2goo`) and an MCP server (stdio JSON-RPC) exposing the same steps.
- **Human in the loop:** exactly one approval step, backed by a short review report
  (renders, support map, risks, and *why* each choice was made).

First target printer: **Elegoo Saturn 4** (12K, 11520×5120, 19×24 µm pixels).
Printers and resins are plain JSON profiles.

Status: planning. See [PLAN.md](PLAN.md) for the feasibility study and roadmap,
and [AGENTS.md](AGENTS.md) for contributor/agent conventions.
