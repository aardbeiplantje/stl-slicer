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
- **Hosts:** any Linux, aarch64 or x86_64. It shares a 128 GB Strix Halo with
  the inference server, so it stays inside a small memory budget.
- **AI:** aicli's chat model (with vision) makes the judgement calls between
  steps. The engine validates every choice and writes the numbers.
- **Human in the loop:** one approval in the chat, backed by an HTML report
  saved in the project (renders, support map, risks, and *why*).

Printers: **Elegoo Saturn 4** first, with the **Saturn 4 Ultra** as a second
profile. Printers and resins are JSON profiles.

Status: planning. See [PLAN.md](PLAN.md) for the feasibility study and roadmap,
and [AGENTS.md](AGENTS.md) for contributor/agent conventions.
