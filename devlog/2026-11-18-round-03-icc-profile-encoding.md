# Round 3: ICC profiles in the codestream headers (vs. libjxl v0.12.0)

*§9-§10 of the original CHANGES.md. Landed 2026-11-18 in commit `c52ba45`
("dump best effort") — the initial repository dump that carried rounds
1-11 together; the dump date is the earliest recorded date for this work.*

The port could parse `want_icc` files (the full `icc_codec.cc` decoder was
already in place) but could not *write* them: the encoder always serialized
an enum ColorEncoding, and the JPEG transcode path forced sRGB headers for
ICC-carrying JPEGs, keeping the profile only inside the `jbrd` blob.

## 9. ICC encoder: `predictICC` + `writeICC` (was: decode-only)

**libjxl**: `enc_icc_codec.cc` transforms a raw ICC profile into a
commands+data stream (tag keyword/offset prediction, per-tag-type linear
prediction of multi-byte values, byte interleaving) and `WriteICC`
entropy-codes it (prefix codes, LZ77) into the header position after
CustomTransformData.

**Implemented** (`src/header/enc_icc.zig`, port of `enc_icc_codec.cc`):
- `predictICC`: all 23 ICC commands (`kColorEncoding`, `kTrc`, `kChad`...),
  the tag-table prediction (`PredictTag`/`PredictSize` byte games), the
  per-tag-type predictors (XYZ, `curv`, `parag`, `para`-family, text,
  `mluc`, `mft1/2`, `sf32`), unshuffle of both commands and data, and the
  41-context stream layout; `writeICC` builds histograms (kFast clustering,
  kRLE LZ77) and writes the U64 size prefix + entropy-coded stream.
- The decoder side (`icc.zig`) gained the `shuffle`/`unpredict` paths that
  the encoder exercises (roundtrip-tested over random inputs and over
  plausible synthetic profiles, incl. `mluc`/`desc`/`text` tag shapes).
- `--icc <file.icc>` on `jxltool encode` embeds a real profile
  (`ColorEncoding.wantIcc`); `--dump-icc` extracts it back byte-exactly.

## 10. JPEG transcode with ICC (was: forced sRGB headers)

`jpeg-transcode` now detects a canonically chunked APP2 ICC profile
(`DetectIccProfile`), extracts it, and when it is a complete profile rides
it through the codestream headers (`SetFieldsFromICC` semantics: `want_icc`
+ the compressed ICC stream) instead of an sRGB enum; the APP2 payloads are
then no longer stored in `jbrd`. `jpeg-untranscode` rebuilds the APP2
chunk sequence from the codestream profile (`SetJPEGDataFromICC`), and
cjxl-produced containers are handled in both directions: Exif/XMP payloads
that cjxl moves into `brob`/`Exif`/`xml ` container boxes are decompressed
and restored into their typed APP1 markers (Brotli via zig-brotli).

**Validation** (libjxl v0.12.0): 26/26 - encode `--icc` x 4 profiles
(sRGB/gray/AdobeRGB/linear, lcms2-generated) decode in djxl with
byte-identical ICC in the PNG `iCCP` chunk and identical pixels; the
20-file JPEG corpus still reconstructs byte-exactly through djxl (incl.
the ICC JPEG, which cjxl itself rejects); fresh valid ICC JPEGs
(PIL/lcms2) round-trip byte-exactly in both directions (port->djxl and
cjxl->port).

---

