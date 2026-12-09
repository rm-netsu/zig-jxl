# jxl-headers

The header layer of the JPEG XL codestream: SizeHeader, ImageMetadata
(+ animation), ColorEncoding, FrameHeader, the TOC, the container format,
the ICC profile codec, and the Lehmer permutation codec (a bit-exact port
of libjxl `headers/` — `size.h/cc`, `image_metadata.h/cc`,
`frame_header.h/cc`, `toc.h/cc`, `color_encoding_internal.h/cc`,
`icc_codec.h/cc`, `container.h/cc`, plus `coeff_order.h/cc`
(`DecodePermutation`/`EncodePermutation`) and `lehmer_code.h`).

Depends **on `jxl-bits`, `jxl-entropy`, and the `brotli` package** — it
knows nothing about the modular layer or the codec, vardct, or jpeg layers.

## Contents (`src/`)

| File | Contents |
| --- | --- |
| `size.zig` | `SizeHeader` / `SizeHeaderInfo` (small/mode/div8/div16), port of `size.cc` |
| `color.zig` | `ColorEncoding`/`ColorEncodingDesc` (grayscale/XYB/ICC, gamma, primaries, white point, transfer), port of `color_encoding_internal.cc` |
| `metadata.zig` | `ImageMetadata` (+ `bit_depth`, `Modular16/32Bit`, the animation `AnimationInfo`, `custom xyb_encoded` ...), port of `image_metadata.cc` |
| `frame.zig` | `FrameHeader` (flags, `YCbCrChromaSubsampling`, `Upsampling`, blending/restore info, `extra_channel` ..., pass info), port of `frame_header.cc` |
| `toc.zig` | `Toc`/`readToc`/`writeToc`, TOC permutations of sections (`readTocWithPermutation`, `--group_order=1`), port of `toc.cc`/`enc_toc.cc` |
| `container.zig` | The container format (JXL signature, boxes: jxlc/jxlp/jbrd/brob/blob order), brob/obrn decoding via brotli, port of `container.cc` |
| `icc.zig` | The ICC profile decoder (predict + inflate, `readICC`), port of `icc_codec.cc` (decode) |
| `enc_icc.zig` | The ICC profile encoder (`writeICC`: predictICC/writeICC), port of `icc_codec.cc` (encode) |
| `fields_ext.zig` | Field coder extensions needed by the headers (coder wrappers over `jxl-bits.fields`) |
| `permutation.zig` | Lehmer permutations over ANS: `decodePermutation`/`encodePermutation`, `decodeLehmerCode`/`computeLehmerCode` (Fenwick tree), `tokenizePermutation`, `kPermutationContexts` — port of `coeff_order.cc` (the permutation part) + `lehmer_code.h` |

## Dependencies

```
bits    (path ../bits)    — BitReader/BitWriter, fields, U32 coders
entropy (path ../entropy) — dec_ans/enc_ans (permutations are tokenized with ANS)
brotli  (url, zig-brotli) — the brob/obrn boxes of the container
std
```

The layer graph: `bits <- entropy <- headers`; brotli is attached in
parallel. Above sit codec/vardct/jpeg/patches (the main project) — they
import the headers through the `headers` module.

## Build and tests

```sh
zig build test        # 24 tests (header roundtrips, ICC, TOC permutations,
                      # Lehmer/permutation roundtrips, container, ...)
zig build             # static library jxl-headers
```

## Usage as a dependency

```zig
// build.zig.zon
.dependencies = .{
    .headers = .{ .path = "../headers" },
},
```

```zig
const headers = @import("headers");
var mh = try headers.metadata.ImageMetadata.read(&br);
try headers.toc.writeToc(gpa, &sizes, &writer);
```

## Layers and boundaries

- The bit and entropy layers are imported only via `@import("bits")` /
  `@import("entropy")`; relative paths across a package boundary are
  forbidden by the compiler.
- **Why `permutation.zig` lives here**: in libjxl, `DecodePermutation` is in
  `coeff_order.cc`, which is used both by the TOC (section permutation) and
  by VarDCT (custom coefficient orders). The TOC is the primary user, so the
  permutation codec lives in this package, and the vardct layer of the main
  project imports it as `@import("headers").permutation`. Moving it up into
  `jxl-entropy` would have dragged ANS specifics into all of its consumers;
  keeping it in vardct would have left headers with an upward dependency
  (the old problem this split eliminates).
- The ICC integration tests (checking against libjxl-derived files,
  jpeg/vardct/codec roundtrips) stay in the main project —
  `src/tests_icc.zig`; only tests that fit within this package's
  dependencies live here.
