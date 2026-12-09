# jxl-headers

Слой заголовков кодестрима JPEG XL: SizeHeader, ImageMetadata (+ animation),
ColorEncoding, FrameHeader, TOC, формат контейнера, кодек ICC-профилей и
пермутационный кодек Лемера (bit-exact порт libjxl `headers/` —
`size.h/cc`, `image_metadata.h/cc`, `frame_header.h/cc`, `toc.h/cc`,
`color_encoding_internal.h/cc`, `icc_codec.h/cc`, `container.h/cc`, плюс
`coeff_order.h/cc` (`DecodePermutation`/`EncodePermutation`) и
`lehmer_code.h`).

Зависит **от `jxl-bits`, `jxl-entropy` и пакета `brotli`** — не знает ни о
modular-слое, ни о codec-, vardct- или jpeg-слоях.

## Состав (`src/`)

| Файл | Содержимое |
| --- | --- |
| `size.zig` | `SizeHeader` / `SizeHeaderInfo` (small/mode/div8/div16), порт `size.cc` |
| `color.zig` | `ColorEncoding`/`ColorEncodingDesc` (grayscale/XYB/ICC, gamma, primaries, white point, transfer), порт `color_encoding_internal.cc` |
| `metadata.zig` | `ImageMetadata` (+ `bit_depth`, `Modular16/32Bit`, animation `AnimationInfo`, `custom xyb_encoded` ...), порт `image_metadata.cc` |
| `frame.zig` | `FrameHeader` (flags, `YCbCrChromaSubsampling`, `Upsampling`, blending/restore info, `extra_channel` ..., pass info), порт `frame_header.cc` |
| `toc.zig` | `Toc`/`readToc`/`writeToc`, TOC-перестановки секций (`readTocWithPermutation`, `--group_order=1`), порт `toc.cc`/`enc_toc.cc` |
| `container.zig` | Формат контейнера (JXL-signature, boxes: jxlc/jxlp/jbrd/brob/blob-порядок), декодирование brob/obrn через brotli, порт `container.cc` |
| `icc.zig` | Декодер ICC-профилей (predict + inflate, `readICC`), порт `icc_codec.cc` (decode) |
| `enc_icc.zig` | Кодер ICC-профилей (`writeICC`: predictICC/writeICC), порт `icc_codec.cc` (encode) |
| `fields_ext.zig` | Расширения field-кодеров, нужные заголовкам (coder-обёртки над `jxl-bits.fields`) |
| `permutation.zig` | Lehmer-перестановки над ANS: `decodePermutation`/`encodePermutation`, `decodeLehmerCode`/`computeLehmerCode` (Fenwick-дерево), `tokenizePermutation`, `kPermutationContexts` — порт `coeff_order.cc` (пермутационная часть) + `lehmer_code.h` |

## Зависимости

```
bits    (path ../bits)    — BitReader/BitWriter, fields, U32-кодеры
entropy (path ../entropy) — dec_ans/enc_ans (перестановки токенизируются ANS)
brotli  (url, zig-brotli) — brob/obrn box'ы контейнера
std
```

Граф слоёв: `bits <- entropy <- headers`; brotli подключается параллельно.
Выше лежат codec/vardct/jpeg/patches (главный проект) — они импортируют
заголовки через модуль `headers`.

## Сборка и тесты

```sh
zig build test        # 24 теста (roundtrip заголовков, ICC, TOC-перестановки,
                      # Lehmer/permutation roundtrip, контейнер, ...)
zig build             # статическая библиотека jxl-headers
```

## Использование как зависимости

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

## Слои и границы

- Импорты bit- и entropy-слоёв — только через `@import("bits")` /
  `@import("entropy")`; относительные пути через границу пакета запрещены
  компилятором.
- **Почему `permutation.zig` здесь**: `DecodePermutation` в libjxl живёт в
  `coeff_order.cc`, которым пользуются и TOC (перестановка секций), и
  VarDCT (кастомные порядки коэффициентов). TOC — первичный пользователь,
  поэтому кодек перестановок лежит в этом пакете, а vardct-слой главного
  проекта импортирует его как `@import("headers").permutation`.
  Поднимать его в `jxl-entropy` нельзя было без dragging ANS-специфики
  заказчиков; держать в vardct — значит оставить headers зависимым снизу
  вверх (старая проблема, которую этот сплит устраняет).
- Интеграционные тесты ICC (проверка против libjxl-производных файлов,
  jpeg/vardct/codec roundtrip'ы) остаются в главном проекте —
  `src/tests_icc.zig`; здесь — только тесты, укладывающиеся в зависимости
  пакета.
