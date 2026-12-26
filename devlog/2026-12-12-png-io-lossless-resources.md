# N+7. PNG image I/O through the zig-png dependency + lossless-path resource optimizations

*§N+7 of the original CHANGES.md. Landed 2026-12-12 in commit `5da9a9a`
("PNG I/O via the zig-png dependency + lossless-path resource
optimizations").*

**libjxl/cjxl**: `lib/extras/dec/apng.cc` + `lib/extras/enc/apng.cc` read and
write PNG (all color types and depths, palettes, tRNS, Adam7, iCCP/sRGB/
cHRM/gAMA color metadata); the CLI picks its format by extension and carries
the color declaration into the codestream headers.

**Port before**: PNG was not readable or writable at all (`pnm.zig` only);
the CLI buffered the whole input file next to the pixel buffer; the token
stream was held twice in RAM (one token-by-token duplicate during entropy
coding); the encoder-side patch search leaked one positions `ArrayList` per
discarded patch candidate (dozens per typical encode at the default effort
— visible as DebugAllocator reports on any text-like image).

**Implemented**:
- `src/png.zig` — the PNG counterpart of `pnm.zig`, over the
  [zig-png](https://github.com/rm-netsu/zig-png) dependency (pinned by
  package hash in `build.zig.zon`; zig-chroma resolved transitively):
  - `read(allocator, *Reader)` streams a PNG scanline by scanline into the
    codec `PixelBuffer`: samples come from zig-png's packed `nextRow` rows,
    **not** its RGBA8 expansion, so 16-bit PNGs stay 16-bit end to end;
    1/2/4-bit gray scales to 8-bit (bit-replication-equivalent rounding);
    indexed images expand through PLTE/tRNS; grayscale/truecolor tRNS
    becomes a binary alpha channel matched at full source precision;
    Adam7 rows scatter by pass geometry; iCCP/cICP/sRGB/gAMA/cHRM are
    collected into a `SourceColor`.
  - `write(allocator, *Writer, pb, OutputColor)` streams the pixel buffer
    out as a PNG (adaptive per-row filtering, 64 KiB IDAT chunks, zlib
    level 6): gray/RGB ± alpha at 8/16 bits, color metadata chunks per the
    `OutputColor` (sRGB intent, iCCP, cICP, or gAMA+cHRM).
- **Color-metadata fidelity** (the critical missing piece of the lossless
  PNG<->JXL path — pixels used to roundtrip but every color declaration
  was silently dropped):
  - encoder: `EncodeOptions.color_encoding` (new) lets the codestream
    declare a non-default `ColorEncoding`; `png.jxlColorPlan` maps a source
    PNG in PNG priority order (cICP > iCCP > sRGB > cHRM/gAMA) onto either
    an ICC embed (`EncodeOptions.icc`, the pre-existing want_icc path) or
    the enum/custom ColorEncoding fields (primaries {sRGB, BT.2100, P3},
    white points {D65, E, DCI, custom}, transfers {sRGB, linear, BT.709,
    PQ, HLG, exact gamma} with 5e-4 enum snapping; custom cHRM coordinates
    map to the JXL custom_x/y fields);
  - decoder: `DecodeOptions.color_out` (new) exposes the decoded
    `ColorEncoding`; `png.pngColorFromJxl` picks the best PNG declaration
    for it (iCCP when the profile is a matrix/TRC ICC — chroma-validated
    pre-flight, sRGB-chunk fallback otherwise; cICP for the D65 enum
    spaces; gAMA/cHRM for the rest), so a tagged PNG roundtrips with its
    color declaration intact;
  - `jxltool decode x.jxl out.png` now picks PNG output by the `.png`
    extension (cjxl/djxl convention) and tags it from the codestream;
    float output to `.png` is refused with a hint to use `.pfm`.
- **Resource optimizations** (all bitstream-neutral, verified below):
  - PNG input streams from the file reader (no whole-file buffer in RAM);
    PNG output streams rows into the file writer (no whole-output buffer);
    the PNM/PFM paths free the whole-file input right after the pixel
    decode, before the encoder allocates its planes; `decode` frees its
    input before the output stage.
  - `encoder.zig`: the per-stream token lists are now *viewed* as entropy
    tokens in place (the MA `Token` and entropy `Token` are layout-identical
    — asserted at comptime) instead of being copied token-by-token into a
    parallel `all_tokens` structure — for a 12MP RGB photo that removes a
    ~430 MB duplicate allocation plus the copy pass at exactly zero output
    change (the two structs already carried identical bytes).
  - `modules/patches/enc_patches.zig`: the duplicate-run merge now frees
    every discarded group's positions (two leak paths: under-populated
    runs overwritten by the next group, and the final under-populated run
    dropped by the shrink) — one ArrayList per candidate occurrence used
    to leak on every text-like encode at effort >= 7.

**Validation**: 204/204 `zig build test` (11 new: 7 `src/png.zig` unit tests
— layout/depth roundtrips, indexed/tRNS/Adam7/sub-byte, color-metadata
mappings; 4 `src/tests_png.zig` integration tests — the full
png->encode->decode->png pixel equality over the geometry matrix incl.
multi-group/responsive/progressive, and iCCP/cICP/cHRM+gAMA metadata
survival with a chroma-parsable synthetic matrix ICC). External
cross-validation with PIL as the independent PNG oracle
(`scripts/validate_png.py`): pixel-exact roundtrips for 8/16-bit
gray/RGB/alpha, palette, palette+tRNS, 16-bit gray+tRNS, truecolor tRNS and
Adam7-interlaced input; chunk-level checks confirm iCCP profiles pass
byte-exactly and cICP/gAMA/cHRM survive the codestream.

**Benchmark** (12MP photo-like corpus with 45 text patches, ReleaseFast,
`scripts/bench_one.py`): codestreams byte-identical to the previous build
(`cmp`-verified, 8- and 16-bit); encode peak RSS 1734->1267 MB (-27%) at
equal wall time (313.8 -> 318.1 s, within noise) for the 8-bit PNM path,
1763->1375 MB for the 16-bit path; the PNG-input path peaks at 1263 MB
(the 10.3 MB source file itself is never resident); decode paths unchanged.

