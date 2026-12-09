# jxl-entropy

Энтропийный слой JPEG XL: ANS + prefix-коды (bit-exact порт libjxl
`entropy_coding.h/cc`, `ans_common.h/cc`, `dec_ans.cc`, `enc_ans.cc`,
`dec_huffman.cc`, `enc_huffman.cc`, `enc_cluster.cc`, `enc_context_map.cc`,
`enc_lz77.cc`).

Зависит **только от `jxl-bits`** (bit I/O, field coders, fast math) — не
знает ни о modular-слое, ни о codec-слое.

## Состав (`src/`)

| Файл | Содержимое |
| --- | --- |
| `ans_common.zig` | Общие ANS-параметры (`ans_log_tab_size`, `ans_tab_size`, `ans_signature`), типы ошибок `EncodeError`/`DecodeError` (разрывают циклы inferred error set), alias-таблицы (`AliasEntry`, `initAliasTable`, `aliasLookup`), реэкспорт `HybridUintConfig` из `jxl-bits` |
| `dec_ans.zig` | Декодер ANS: `ANSCode`, `readHistogram`, `decodeANSCodes`, `decodeUintConfig(s)`, special distances |
| `enc_ans.zig` | Кодер ANS: `Token`, `ANSCoder`, стратегии `ANSHistogramStrategy`, кластеризация, выбор hybrid-uint конфигураций |
| `dec_huffman.zig` | Таблица Хаффмана (`buildHuffmanTable`, `HuffmanDecodingData`) для prefix-кодов |
| `enc_huffman.zig` | Построение и запись Хаффман-дерева (`createHuffmanTree`, `writeHuffmanTree`, `convertBitDepthsToSymbols`, `buildAndStoreHuffmanTree`) |
| `enc_cluster.zig` | Кластеризация гистограмм (`clusterHistograms`, расстояния, entropy-оценки) |
| `enc_context_map.zig` | Кодирование context map (`encodeContextMap`) |
| `enc_lz77.zig` | LZ77 в энтропийных потоках (`applyLZ77`) |
| `rans.zig` | rANS-примитивы + hub-реэкспорт всех модулей пакета |

## Зависимости

```
bits (path ../bits)   — модуль "bits": BitReader/BitWriter, fields, fast_math, hybrid_uint
std
```

## Сборка и тесты

```sh
zig build test        # 22 теста (alias-таблицы, ANS/prefix roundtrip, LZ77, ...)
zig build             # статическая библиотека jxl-entropy
```

## Использование как зависимости

```zig
// build.zig.zon
.dependencies = .{
    .entropy = .{ .path = "../entropy" },
},
```

```zig
const entropy = @import("entropy");
var code = entropy.dec_ans.ANSCode{};
try entropy.dec_ans.readHistogram(gpa, ans_log_tab_size, &counts, &br);
```

## Слои и границы

- Пакет импортирует bit-слой только через `@import("bits")` — относительные
  пути `../base/...` больше не существуют; компилятор принуждает границу.
- `HybridUintConfig` живёт в `jxl-bits/src/hybrid_uint.zig` (чистая
  математика, нужна и полевым кодерам); `ans_common` реэкспортирует его для
  совместимости — не импортируйте тип напрямую из `bits` и из `entropy`
  вперемешку, это один и тот же тип.
