# jxl-patches

Reference patches of JPEG XL (spec §6.10.3): repeated fragments coded once
in a `kReferenceOnly` frame saved into a reference slot and blended back at
their occurrences (bit-exact port of libjxl `patches.h/cc` — the
`PatchDictionary` deserialization — and `enc_patches.h/cc` — the
encoder-side patch search and serialization).

Depends on **`jxl-bits`, `jxl-entropy`, `jxl-modular` and `jxl-headers`** —
no knowledge of the codec-, vardct- or jpeg-layers.

## Contents (`src/`)

| File | Contents |
| --- | --- |
| `dictionary.zig` | `PatchDictionary`: `PatchInfo`/`PatchPosition`/`PatchReferenceSize` deserialization (`PatchDictionaryId`, xQm/adjust ops, delta positions), port of `patches.cc` `PatchDictionary::VisitFields` |
| `enc_patches.zig` | Encoder-side search: repeated-fragment detection with `kMaxNumReferencePatches` budget, reference-frame bookkeeping, `PatchOverride` switch for tests, position serialization, port of `enc_patches.cc` `FindTextLikePatch`/`EncodePatches` |

## Dependencies

```
bits    (path ../bits)    — BitReader/BitWriter, float_convert
entropy (path ../entropy) — dec_ans/enc_ans (positions are ANS-coded)
modular (path ../modular) — image/channel types, common, stream (FrameDim)
headers (path ../headers) — metadata/frame headers, fields_ext
std
```

Layer graph: `bits <- entropy <- {modular, headers} <- patches`.

## Build and tests

```sh
zig build test        # 11 tests (dictionary roundtrips, position coding)
zig build             # static library jxl-patches
```

The end-to-end patch roundtrips (integer + fp16, blend modes at patch
occurrences, validated against libjxl) live in the main package —
`src/tests_patches.zig` — because they drive the codec/animation layers.

## Using as a dependency

```zig
// build.zig.zon
.dependencies = .{
    .patches = .{ .path = "../patches" },
},
```

```zig
const patches = @import("patches");
var pd = try patches.dictionary.PatchDictionary.read(gpa, &br, metadata);
```

## Layers and boundaries

- Imports of lower layers go only through `@import("bits")` /
  `@import("entropy")` / `@import("modular")` / `@import("headers")` —
  the compiler rejects any relative import across a package boundary.
- The blend math applied at patch occurrences stays with the frame
  pipeline in the main package (`codec/animation.zig`), mirroring libjxl
  where patches are decoded inside the frame decoder.
