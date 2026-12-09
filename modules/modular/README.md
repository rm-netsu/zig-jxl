# jxl-modular

Modular-режим JPEG XL: MA-деревья, предикторы, трансформации и групповой
потоковый кодер (bit-exact порт libjxl `modular/`).

Зависит **только от `jxl-bits` (модуль `bits`) и `jxl-entropy` (модуль
`entropy`)** — не знает о codec-, vardct- и jpeg-слоях.

## Состав (`src/`)

| Файл | Содержимое |
| --- | --- |
| `common.zig` | Общие типы modular-слоя (packSigned/unpackSigned и пр.) |
| `options.zig` | `ModularOptions` — ручки энкодера; `Predictor` (16 предикторов, включая энкодерные `best`/`variable`), `kNumModularPredictors` |
| `image.zig` | `Plane(T)`, `Channel`, `Image` — хранилище сэмплов |
| `ma.zig` | MA-дерево: `PropertyDecisionNode`, контексты `MATreeContext`, `validateTree`, `decodeTree` (побитово точный декодер) |
| `ma_encode.zig` | Обучение и токенизация дерева: `TreeSamples` (порт `TreeSamples`), `computeBestTree`, `collectPixelSamples`, `tokenizeTree` |
| `context_predict.zig` | Свойства, предсказание+обучение (`predictLearnAll`), WP (`weighted.Header`/`State`), `FlatTree`/`MATreeLookup`, `precomputeReferences` |
| `stream.zig` | `ModularStreamId`, `FrameDim`, `GroupHeader`, кодирование/декодирование групп |
| `symbol_reader.zig` | `PrefixCode` + `PrefixSymbolReader` — чтение токенов на prefix-кодах (аналог `ANSSymbolReader` при `use_prefix_code=1`) |
| `hybrid_uint.zig` | Гибридное uint-кодирование токенов: кодер поверх `bits.hybrid_uint.HybridUintConfig` + `decodeUintConfig` |
| `prefix_code.zig` | Brotli-совместимые prefix-коды: `huffmanCodeLengths`, `canonicalCodes`, `writePrefixCodeHeader` (простые коды RFC 7932 §9.6.2 + сложный код), `HuffmanDecodingData.readFromBitStream`, `readSymbol` |
| `rng.zig` | PRNG для сэмплирования дерева |
| `transforms.zig` | Трансформации (декодер): RCT / Palette / Squeeze, `metaApply`-структуры |
| `enc_transforms.zig` | Трансформации (энкодер): поиск и применение RCT/Palette/Squeeze |
| `tests_roundtrip.zig` | Интеграционные тесты: обучение дерева → битстрим → декодирование (`.variable`, WP-only, offset/multiplier) |
| `tests_group_palette.zig` | Тесты групп и палитр |

## Зависимости

```
bits    (path ../bits)     — bit I/O, fields, hybrid_uint-конфиг
entropy (path ../entropy)  — ANS (ans_common, enc_ans, dec_ans)
std
```

## Сборка и тесты

```sh
zig build test        # 65 тестов, включая полные modular roundtrip'ы
zig build             # статическая библиотека jxl-modular
```

## Использование как зависимости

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

## Заметки реализации

- `prefix_code.writePrefixCodeHeader` пишет простые коды строго в формах
  RFC 7932 §9.6.2: NSYM=1 — вырожденный (0 бит на символ), NSYM=2 — (1,1),
  NSYM=3 — (1,2,2), NSYM=4 — (2,2,2,2) или (1,2,3,3) с пятым битом;
  символы пишутся в порядке (длина, id), т.к. декодер отдаёт самый
  короткий код первому записанному символу. Формы, не подходящие под
  простые коды, автоматически уходят в сложный код.
- Энкодерные предикторы `best` (14) и `variable` (15) никогда не попадают
  в битстрим: при обучении дерева `TreeSamples.setPredictor` разворачивает
  их в конкретные предикторы 0..13 (`kNumModularPredictors`).
