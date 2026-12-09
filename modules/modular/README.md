# jxl-modular

The modular mode of JPEG XL: MA trees, predictors, transforms, and the
group streaming coder (a bit-exact port of libjxl `modular/`).

Depends **only on `jxl-bits` (the `bits` module) and `jxl-entropy` (the
`entropy` module)** — it knows nothing about the codec, vardct, or jpeg
layers.

## Contents (`src/`)

| File | Contents |
| --- | --- |
| `common.zig` | Shared types of the modular layer (packSigned/unpackSigned etc.) |
| `options.zig` | `ModularOptions` — encoder knobs; `Predictor` (16 predictors, including the encoder-only `best`/`variable`), `kNumModularPredictors` |
| `image.zig` | `Plane(T)`, `Channel`, `Image` — sample storage |
| `ma.zig` | The MA tree: `PropertyDecisionNode`, the `MATreeContext` contexts, `validateTree`, `decodeTree` (a bit-exact decoder) |
| `ma_encode.zig` | Tree learning and tokenization: `TreeSamples` (port of `TreeSamples`), `computeBestTree`, `collectPixelSamples`, `tokenizeTree` |
| `context_predict.zig` | Properties, prediction + learning (`predictLearnAll`), WP (`weighted.Header`/`State`), `FlatTree`/`MATreeLookup`, `precomputeReferences` |
| `stream.zig` | `ModularStreamId`, `FrameDim`, `GroupHeader`, group encoding/decoding |
| `symbol_reader.zig` | `PrefixCode` + `PrefixSymbolReader` — reading tokens with prefix codes (the counterpart of `ANSSymbolReader` when `use_prefix_code=1`) |
| `hybrid_uint.zig` | Hybrid uint token coding: an encoder on top of `bits.hybrid_uint.HybridUintConfig` + `decodeUintConfig` |
| `prefix_code.zig` | Brotli-compatible prefix codes: `huffmanCodeLengths`, `canonicalCodes`, `writePrefixCodeHeader` (the simple codes of RFC 7932 §9.6.2 + the complex code), `HuffmanDecodingData.readFromBitStream`, `readSymbol` |
| `rng.zig` | PRNG for tree sampling |
| `transforms.zig` | Transforms (decoder): RCT / Palette / Squeeze, `metaApply` structures |
| `enc_transforms.zig` | Transforms (encoder): RCT/Palette/Squeeze search and application |
| `tests_roundtrip.zig` | Integration tests: tree learning → bitstream → decoding (`.variable`, WP-only, offset/multiplier) |
| `tests_group_palette.zig` | Group and palette tests |

## Dependencies

```
bits    (path ../bits)     — bit I/O, fields, hybrid_uint config
entropy (path ../entropy)  — ANS (ans_common, enc_ans, dec_ans)
std
```

## Build and tests

```sh
zig build test        # 65 tests, including full modular roundtrips
zig build             # static library jxl-modular
```

## Usage as a dependency

```zig
// build.zig.zon
.dependencies = .{
    .modular = .{ .path = "../modular" },
},
```

```zig
const modular = @import("modular");
var tree = modular.ma.Tree.empty;
try modular.ma.decodeTree(&br, &symbol_reader, &tree, gpa, 1 << 20);
```

## Implementation notes

- `prefix_code.writePrefixCodeHeader` writes simple codes strictly in the
  RFC 7932 §9.6.2 forms: NSYM=1 is the degenerate form (0 bits per symbol),
  NSYM=2 is (1,1), NSYM=3 is (1,2,2), NSYM=4 is (2,2,2,2) or (1,2,3,3) with
  the fifth bit; symbols are written in (length, id) order, because the
  decoder assigns the shortest code to the first written symbol. Shapes that
  do not fit the simple codes automatically fall back to the complex code.
- The encoder-only predictors `best` (14) and `variable` (15) never reach
  the bitstream: during tree learning `TreeSamples.setPredictor` expands
  them into concrete predictors 0..13 (`kNumModularPredictors`).
