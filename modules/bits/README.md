# jxl-bits

Битовый уровень кодека JPEG XL: побитовый I/O, полевые кодеры (field
coders) и мелкие числовые утилиты. Побитово точный порт libjxl
(`dec_bit_reader.h` / `enc_bit_writer.h` / `fields.h` / `quant_weights.h`).

Самый нижний пакет стека `zig-jxl`: **не зависит ни от чего, кроме `bitio`
и стандартной библиотеки**. Все вышележащие пакеты (`jxl-entropy`,
`jxl-modular`, `jxl`) импортируют его как модуль `bits`.

## Состав (`src/`)

| Файл | Содержимое |
| --- | --- |
| `bit_io.zig` | `BitReader` / `BitWriter` — адаптер над `bitio` с семантикой libjxl: тихое zero-padded перечитывание за концом потока (обнаруживается `close()` / `allReadsWithinBounds()`), `skipBits` секций, растущий zero-padded буфер записи. LSB-first, little-endian — как в спецификации JPEG XL |
| `bits.zig` | `floorLog2Nonzero`, `ceilLog2Nonzero`, `divCeil`, `roundUpTo`, ... |
| `fields.zig` | Полевые кодеры заголовков: `U32Coder` (+`val`/`bitsOffset`/`bitsDistr`), `Bundle`, `SizeWriter`, `LZ77Params`, `storeVarLenUint8/16`, `decodeVarLenUint8/16` |
| `hybrid_uint.zig` | `HybridUintConfig` (порт `HybridUintConfig` из `dec_ans.h`): чистая математика token/nbits/bits, константы `kHybridUint420Config` и др. Перенесён сюда из энтропийного слоя — он нужен и полевым кодерам |
| `common.zig` | Общие константы/хелперы (`pixel_type` и пр.) |
| `fast_math.zig` | Быстрые приближения exp/log/pow для энкодера |
| `float_convert.zig` | Конвертация float↔int сэмплов (float-пиксельный путь) |
| `dither.zig` | Дизеринг при декодировании |
| `nlee.zig` | Noise layering / EPF-хелперы |

## Зависимости

```
bitio (path ../../../zig-bitio)   — аккумуляторная механика FastBitReader/FastBitWriter
std
```

Восходящие импорты запрещены: пакет не знает о существовании энтропийного,
modular- и codec-слоёв (это проверяет компилятор: `@import` через границу
пакета не компилируется).

## Сборка и тесты

```sh
zig build test        # 26 тестов
zig build             # статическая библиотека jxl-bits
```

## Использование как зависимости

```zig
// build.zig.zon
.dependencies = .{
    .bits = .{ .path = "../bits" },   // или .url/.hash для опубликованной версии
},
```

```zig
// build.zig
const bits_mod = b.dependency("bits", .{ .target = target, .optimize = optimize })
    .module("jxl-bits");
my_mod.addImport("bits", bits_mod);
```

```zig
const bits = @import("bits");
var br = bits.bit_io.BitReader.init(slice);
const v = bits.fields.U32Coder.read(bits.fields.U32Enc.init(...), &br);
```

## Соответствие libjxl

| Здесь | libjxl |
| --- | --- |
| `bit_io.BitReader` | `jxl::BitReader` (`dec_bit_reader.h`) |
| `bit_io.BitWriter` | `jxl::BitWriter` (`enc_bit_writer.h`) |
| `fields.U32Coder` / `Bundle` | `U32Coder` / `Bundle` (`fields.h`) |
| `hybrid_uint.HybridUintConfig` | `HybridUintConfig` (`dec_ans.h`) |
