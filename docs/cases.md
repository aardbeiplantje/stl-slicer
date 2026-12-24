# Reference cases

Real prints used to check the engine. The files stay outside git (they are
listed by name in `.gitignore`); never commit them.

## The Aztec death whistle (2026-10 print)

Input: `Aztec Death Whistle.stl` and the `.goo` you printed from Lychee
without supports, flat neck on the plate, 0.03 mm, "default resin"
(`profiles/resins/default.json`). It worked, but it was hard to remove from
the plate. Kept outside git (`*.stl`, `*.goo` and `*.lys` are ignored). The
`.lys` scene data is a proprietary, obfuscated format; we don't read it.

What the engine's analysis says (`tools/goo-dump.pl`, `proto/goo-cups.c`,
STL check in the scratchpad):

| Check | Result | Meaning |
|---|---|---|
| Mesh | 53 754 faces, 63.5 × 56.2 × 58.9 mm, 37.9 ml, one shell, **472 non-manifold edges, 20 degenerate faces** | typical real-world mesh. It slices fine with winding rules, but genus counting (PLAN §5.2) needs repair first |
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
3. Thin walls (found 2026-12-24 by the thin-wall check): the lettering cut
   into the base (x ≈ 34.5–36.5 mm, the first 2 mm) leaves solid strips
   and letter centres of about 0.1–0.35 mm between its strokes, below the
   0.6 mm common limit; they may come out soft or missing.
4. Report risks to flag: the windway slit (the sound depends on its width:
   check against `hole_comp_mm` once calibrated), elephant foot if it stays
   on the plate, and the uncalibrated support constants.

So Lychee was partly right: getting the part off the plate was worth a few
supports. But it was right for the vent and the removal, not for the
overhangs it supported.

## The Lina maze puzzle box (printed 2026-12-23)

Input: `obj_2_Lina Maze v2.step.stl` (the maze, 172k triangles),
`obj_1_Lina Maze Cover v2.step.stl` (the cover, 18.5k) and
`kerst_puzzle_dooske.goo`, Lychee's scene with both parts: the maze upright on
the plate, the cover tilted about 40° on a raft and supports. It printed
fine (2026-12-23), but the supports left marks on the Christmas tree relief
on the cover's side, and one support's base pad fused to the rim of the lid.

What we learned, and what the engine does about it:
- The cover as given (open end down) closes its cap over a plate-sealed
  cavity and traps about 109 ml; the cup check flags it (PLAN §5.9).
- Peak FEP load about 3100 mm² (700 from the maze, up to 1670 from the
  cover) printed fine at these settings.
- The cover's decorated sides are +x (tree), −x (stocking) and +z
  (snowflake). With those as cosmetic sides, `orient auto` picks c14 (tilted
  45° about x), clean, with 8 tips on the open-end rim and one shared trunk
  (PLAN §5.3, §5.5). Upright has a 1182 mm² suction cup; lying on its side
  needs 173 supports.
- The design is downloaded, so its walls are never changed (hard rule 5).
