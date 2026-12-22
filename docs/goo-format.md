# GOO V3.0: format as verified

Checked against a real file: Lychee Slicer 8.0.3, Elegoo Saturn 4, 1963
layers at 0.03 mm (the whistle print, which worked on the printer).
`tools/goo-dump.pl` decodes it. Every field below was read back with
plausible values. All 1963 layer checksums match, and every layer's RLE
decodes to exactly 11520 × 5120 pixels. Nothing is left over after the
trailer.

All integers and floats are **big-endian**. Floats are IEEE-754 binary32.
Strings are fixed width and NUL-padded (a long name is cut without a NUL:
`"SUNLU ABS-Like Grey 30um   (Test"` fills all 32 bytes).

## Header (195 477 bytes for V3.0)

| Offset | Type | Field | Whistle file |
|---:|---|---|---|
| 0 | char[4] | version | `V3.0` |
| 4 | u8[8] | magic | `07 00 00 00 44 4C 50 00` |
| 12 | char[32] | software | `Lychee Slicer` |
| 44 | char[24] | software version | `8.0.3` |
| 68 | char[24] | created | `2026-10-23T08:18:35.548Z` |
| 92 | char[32] | printer name | `Elegoo Saturn 4` |
| 124 | char[32] | printer type | `Elegoo Saturn 4` |
| 156 | char[32] | profile (resin) name | `SUNLU ABS-Like Grey 30um   (Test` |
| 188 | u16 | anti-aliasing level | 8 |
| 190 | u16 | grey level | 1 |
| 192 | u16 | blur level | 1 |
| 194 | u16[116×116] | small preview, RGB565 | |
| 27106 | `0D 0A` | delimiter | |
| 27108 | u16[290×290] | big preview, RGB565 | |
| 195308 | `0D 0A` | delimiter | |
| 195310 | u32 | total layers | 1963 |
| 195314 | u16, u16 | x, y resolution | 11520, 5120 |
| 195318 | u8, u8 | x mirror, y mirror | 0, **1** |
| 195320 | f32 ×3 | platform x, y, z (mm) | 218.88, 122.88, 220 |
| 195332 | f32 | layer thickness (mm) | 0.03 |
| 195336 | f32 | exposure (s) | 2.6 |
| 195340 | u8 | exposure delay mode | 1 |
| 195341 | f32 | turn-off time (s) | 0 |
| 195345 | f32 ×3 | bottom: before lift, after lift, after retract (s) | 1, 0, 3 |
| 195357 | f32 ×3 | normal: before lift, after lift, after retract (s) | 1, 0, 1 |
| 195369 | f32 | bottom exposure (s) | 40 |
| 195373 | u32 | bottom layers | 5 |
| 195377 | f32 ×4 | bottom lift mm, speed; lift mm, speed | 3, 60, 3, 60 |
| 195393 | f32 ×4 | bottom retract mm, speed; retract mm, speed | 4, 180, 4, 180 |
| 195409 | f32 ×4 | bottom 2nd lift mm, speed; 2nd lift mm, speed | 4, 180, 4, 180 |
| 195425 | f32 ×4 | bottom 2nd retract mm, speed; 2nd retract mm, speed | 3, 60, 3, 60 |
| 195441 | u16, u16 | bottom PWM, PWM | 255, 255 |
| 195445 | u8 | advance mode | 0 |
| 195446 | u32 | printing time (s) | 22396 (6 h 13 min) |
| 195450 | f32 | total volume | 38212.5 (**mm³**, see below) |
| 195454 | f32 | total weight | 38212.5 |
| 195458 | f32 | total price | 0.955 |
| 195462 | char[8] | price unit | `EUR` |
| 195470 | u32 | layer content offset | 195477 |
| 195474 | u8 | grayscale level | 1 |
| 195475 | u16 | transition layers | 5 |

Speeds are mm/min. The order in the motion block is lift, retract, 2nd lift,
2nd retract (each as bottom pair then normal pair). In this file the first
lift is slow (3 mm at 60) and the second is fast (4 mm at 180). The retract
is fast first (4 mm at 180), then slow for the last 3 mm (at 60).

Print time: the header's printing time is reproduced when `lift2_mm` is the
**total** lift (the fast stage covers lift2 − lift = 1 mm) and `retract_mm` is
the **total** retract (fast stage retract − retract2 = 1 mm, then 3 mm slow).
Per normal layer that is 2.6 s exposure + 2 s waits + (3 + 0.33 + 0.33 + 3) s
motion = 11.27 s. Including the bottom layers and the ramp, both Lychee files
match within 8 s (whistle 22 396 s, maze job 35 984 s). Adding all four
distances as separate moves overestimates by ~18 %. Whether the printer moves
like this is not verified: compare with the time the printer reports.

Volume: Lychee writes the binary lit-pixel volume in **mm³** in the field the
spec calls ml (38 212.5 = sum of lit pixels × 0.019 × 0.024 × 0.03 mm³; the
STL is 37 942 mm³). Weight equals volume, which suggests density 1 or that
the field is unused. Check what the printer shows. Our encoder writes what
the vendor slicer writes once we have a vendor file.

## Layer record

| Type | Field |
|---|---|
| u16 | pause flag |
| f32 | pause Z |
| f32 | layer Z (absolute, mm; the first layer is at 1 × thickness) |
| f32 | exposure (s) |
| f32 | light-off time (s) |
| f32 ×3 | before lift, after lift, after retract (s) |
| f32 ×4 | lift mm, speed, 2nd lift mm, speed |
| f32 ×4 | retract mm, speed, 2nd retract mm, speed |
| u16 | PWM |
| `0D 0A` | delimiter |
| u32 | data size *n* |
| u8[*n*] | `0x55`, RLE stream, checksum byte |
| `0D 0A` | delimiter |

Bottom layers carry the bottom values. Transition layers ramp the exposure
**linearly**, stepping by (bottom − normal) / transition: 40 → 32.52 →
25.04 → 17.56 → 10.08 → 2.6. So the 5th transition layer (layer 9) already has
the normal exposure.

Checksum: `~(sum of the RLE stream bytes) & 0xFF`, over the bytes between
`0x55` and the checksum.

## RLE stream

Pixels in row-major order, 11520 × 5120 per layer. Each chunk starts with a
byte `b0`:

| `b0 >> 6` | Meaning | Following bytes |
|---|---|---|
| `00` | run of 0x00 | length bytes |
| `11` | run of 0xFF | length bytes |
| `01` | run of a grey value | 1 value byte, then length bytes |
| `10` | delta from the previous value | see below |

For `00`, `01` and `11`: `(b0 >> 4) & 3` is the number of extra length
bytes (0–3). **The length is `(extra bytes, big-endian) << 4 | (b0 & 0x0F)`**:
the low nibble holds the *low* 4 bits. An empty layer is
`30 38 40 00`: 0x384000 << 4 = 58 982 400 = 11520 × 5120.

For `10` (delta): bit 5 is the sign (1 = subtract), bit 4 set means one
length byte follows (otherwise the run is 1), and the low nibble is the
delta (0–15). Anti-aliased edges are mostly delta chunks: `41 49 87 87 88 …`
is grey 73, then +7, +7, +8 …

## Not verified yet
- Whether the firmware accepts a per-layer Z step that differs from the
  header thickness (thicker bottom layers).
- How strict the firmware is about the printer name and type strings and
  the software name (we will write our own software string).
- The preview pixel order and the RGB565 byte order (decode and look at
  them).
