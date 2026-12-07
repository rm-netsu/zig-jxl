//! VarDCT quantization data: QuantizerParams (`quantizer.cc`), the DC
//! dequant values (`quant_weights.cc` DequantMatrices::DecodeDC /
//! `enc_quant_weights.cc` DequantMatricesEncodeDC) and the full
//! DequantMatrices table encoding with the RAW mode used by JPEG
//! transcoding (`QuantEncoding::kQuantModeRAW`: F16 denominator + a
//! modular stream holding the table values).

const std = @import("std");
const bit_io = @import("../base/bit_io.zig");
const fields = @import("../base/fields.zig");
const fields_ext = @import("../header/fields_ext.zig");

const stream = @import("../modular/stream.zig");
const image_mod = @import("../modular/image.zig");
const ma = @import("../modular/ma.zig");
const context_predict = @import("../modular/context_predict.zig");
const enc_ans = @import("../entropy/enc_ans.zig");
const dec_ans = @import("../entropy/dec_ans.zig");
const ma_encode = @import("../modular/ma_encode.zig");

const BitReader = bit_io.BitReader;
const BitWriter = bit_io.BitWriter;
const U32Coder = fields.U32Coder;
const U32Enc = fields.U32Enc;
const Image = image_mod.Image;
const Channel = image_mod.Channel;
const Token = ma_encode.Token;
const FrameDim = stream.FrameDim;
const ModularStreamId = stream.ModularStreamId;
const EntropyCode = stream.EntropyCode;

const block_context = @import("block_context.zig");

/// libjxl `DequantMatrices::kNumQuantTables` (QuantTable enum size).
pub const kNumQuantTables: usize = 17;

/// required_size_x/y of libjxl DequantMatrices (17 tables).
pub const required_size_x = [kNumQuantTables]usize{
    1, 1, 1, 1, 2, 4, 1, 1, 2, 1, 1, 8, 4, 16, 8, 32, 16,
};
pub const required_size_y = [kNumQuantTables]usize{
    1, 1, 1, 1, 2, 4, 2, 4, 4, 1, 1, 8, 8, 16, 16, 32, 32,
};

/// QuantEncoding modes (libjxl QuantEncoding::Mode).
pub const QuantMode = enum(u3) {
    library = 0,
    id = 1,
    dct2 = 2,
    dct4 = 3,
    dct4x8 = 4,
    afv = 5,
    dct = 6,
    raw = 7,
};

/// libjxl `kDCQuant` / `kInvDCQuant` defaults (1/4096, 1/512, 1/256).
pub const kInvDCQuant = [3]f32{ 4096.0, 512.0, 256.0 };

/// QuantizerParams, port of `quantizer.cc QuantizerParams::VisitFields`.
pub const QuantizerParams = struct {
    global_scale: u32 = 1,
    quant_dc: u32 = 16,

    pub const global_scale_enc = U32Enc.init(
        fields.bitsOffset(11, 1),
        fields.bitsOffset(11, 2049),
        fields.bitsOffset(12, 4097),
        fields.bitsOffset(16, 8193),
    );
    pub const quant_dc_enc = U32Enc.init(
        fields.val(16),
        fields.bitsOffset(5, 1),
        fields.bitsOffset(8, 1),
        fields.bitsOffset(16, 1),
    );

    pub fn read(self: *QuantizerParams, br: *BitReader) !void {
        self.global_scale = U32Coder.read(global_scale_enc, br);
        self.quant_dc = U32Coder.read(quant_dc_enc, br);
    }

    pub fn write(self: *const QuantizerParams, writer: *BitWriter) !void {
        try U32Coder.write(
            global_scale_enc,
            self.global_scale,
            writer,
        );
        try U32Coder.write(
            quant_dc_enc,
            self.quant_dc,
            writer,
        );
    }
};

/// DC dequant values (DequantMatrices::DecodeDC / EncodeDC).
/// The JPEG transcode path always writes custom values
/// (dc_quant[c] = quant_dc_value / (8*255)).
pub const DequantDC = struct {
    /// Decoded values; all-default corresponds to kDCQuant.
    dc_quant: [3]f32 = .{
        1.0 / kInvDCQuant[0],
        1.0 / kInvDCQuant[1],
        1.0 / kInvDCQuant[2],
    },
    all_default: bool = false,

    pub fn read(self: *DequantDC, br: *BitReader) !void {
        self.all_default = br.readBits(1) != 0;
        if (!self.all_default) {
            for (&self.dc_quant) |*q| {
                q.* = try fields_ext.readF16(br);
                q.* *= 1.0 / 128.0;
                if (q.* < kAlmostZero) return error.InvalidDCQuant;
            }
        } else {
            for (&self.dc_quant, 0..) |*q, c| {
                q.* = 1.0 / kInvDCQuant[c];
            }
        }
    }

    pub fn write(self: *const DequantDC, writer: *BitWriter) !void {
        var all_default = true;
        for (&self.dc_quant, 0..) |q, c| {
            if (q != 1.0 / kInvDCQuant[c]) all_default = false;
        }
        writer.write(1, @intFromBool(all_default));
        if (!all_default) {
            for (&self.dc_quant) |q| {
                try fields_ext.writeF16(q * 128.0, writer);
            }
        }
    }
};

pub const kAlmostZero: f32 = 1.0 / @as(f32, 1 << 16);

/// The single RAW table used by JPEG transcoding: 3 x 64 values (the
/// transposed JPEG quant tables of channels X, Y, B) plus the F16
/// denominator (1 / (8 * 255)).
pub const RawQuantTable = struct {
    /// qtable[c * 64 + y * 8 + x]: channel c value at image row y, col x.
    values: [3 * 64]i32 = @splat(0),
    /// Serialized denominator; must stay within 1e-8 of 1/(8*255) after the
    /// F16 roundtrip for djxl to accept the file as a JPEG transcode.
    den: f32 = 1.0 / (8.0 * 255.0),

    pub fn read(self: *RawQuantTable, br: *BitReader) !void {
        self.den = try fields_ext.readF16(br);
        if (self.den < kAlmostZero) return error.InvalidQuantTable;
    }
};

/// Computes the DC quant values that libjxl's
/// `DequantMatricesSetCustomDC(dcquantization)` yields for a JPEG:
/// dcquantization[c] = 255*8/quant_dc[c] and the serialized value is its
/// reciprocal times 128.
pub fn jpegDCQuantSerialized(quant_dc_value: i32) f32 {
    const q: f32 = @floatFromInt(quant_dc_value);
    return q * 128.0 / (255.0 * 8.0);
}

/// The modular image of a RAW quant table stream: 3 channels of
/// size_x*8 x size_y*8 values (8x8 per channel for the DCT table).
pub fn buildQuantTableImage(
    allocator: std.mem.Allocator,
    raw: *const RawQuantTable,
    table_index: usize,
) !Image {
    const size_x = required_size_x[table_index] * 8;
    const size_y = required_size_y[table_index] * 8;
    var img = Image.create(allocator);
    errdefer img.deinit();
    for (0..3) |c| {
        var ch = try Channel.create(
            allocator,
            size_x,
            size_y,
            0,
            0,
        );
        for (0..size_y) |y| {
            for (0..size_x) |x| {
                ch.row(y)[x] = raw.values[c * size_x * size_y + y * size_x + x];
            }
        }
        try img.channels.append(allocator, ch);
    }
    return img;
}

/// Reads the RAW table values back from a decoded modular image
/// (`ModularFrameDecoder::DecodeQuantTable` value collection).
pub fn readQuantTableImage(
    img: *const Image,
    table_index: usize,
    out: *RawQuantTable,
) !void {
    const size_x = required_size_x[table_index] * 8;
    const size_y = required_size_y[table_index] * 8;
    if (img.channels.items.len != 3) return error.InvalidQuantTable;
    for (0..3) |c| {
        const ch = &img.channels.items[c];
        if (ch.w != size_x or ch.h != size_y) return error.InvalidQuantTable;
        for (0..size_y) |y| {
            for (0..size_x) |x| {
                const v = ch.row(y)[x];
                if (v <= 0 or v >= 65536) return error.InvalidQuantTable;
                out.values[c * size_x * size_y + y * size_x + x] = v;
            }
        }
    }
}

test "quantizer params + dequant dc roundtrip" {
    const alloc = std.testing.allocator;
    var w = BitWriter.init(alloc);
    defer w.deinit();
    var ddc = DequantDC{};
    ddc.dc_quant[0] = 0.188;
    ddc.dc_quant[1] = 0.188;
    ddc.dc_quant[2] = 0.094;
    try ddc.write(&w);
    try (QuantizerParams{
        .global_scale = 65536,
        .quant_dc = 1,
    }).write(&w);
    w.zeroPadToByte();

    var br = BitReader.init(w.getSpan());
    var ddc2 = DequantDC{};
    try ddc2.read(&br);
    var qp2 = QuantizerParams{};
    try qp2.read(&br);
    try std.testing.expectEqual(
        QuantizerParams{
            .global_scale = 65536,
            .quant_dc = 1,
        },
        qp2,
    );
    try std.testing.expect(@abs(ddc2.dc_quant[0] - 0.188) < 1e-3);
    try std.testing.expect(@abs(ddc2.dc_quant[2] - 0.094) < 1e-3);
}

// ---------------------------------------------------------------------------
// DequantMatrices: the full 17-table set (parse + compute), port of
// quant_weights.cc `DequantMatrices::Decode` / `EnsureComputed` /
// `ComputeQuantTable` and the DequantMatricesLibraryDef defaults.
// ---------------------------------------------------------------------------

const transform_lossy = @import("transform_lossy.zig");
const ac_strategy_mod = @import("ac_strategy.zig");
const AcStrategyType = ac_strategy_mod.AcStrategyType;

/// `kAcStrategyToQuantTableMap`: strategy -> quant-table index.
pub const kAcStrategyToQuantTableMap = [ac_strategy_mod.kNumValidStrategies]u8{
    0,  1,  2,  3,  4,  5,  6,  6,  7,  7, 8, 8, 9, 9,
    10, 10, 10, 10, 11, 12, 12, 13, 14, 14, 15, 16, 16,
};

/// Per-table flat offsets of each channel's dequant values (in floats);
/// `table_offsets[3 * strategy + c]` (per-strategy, built through the
/// quant-table map exactly like libjxl's `table_offsets_`).
pub fn computeTableOffsets(
    table_offsets: *[ac_strategy_mod.kNumValidStrategies * 3]usize,
) void {
    var offsets: [kNumQuantTables * 3]usize = undefined;
    var pos: usize = 0;
    for (0..kNumQuantTables) |i| {
        const num = required_size_x[i] * required_size_y[i] * 64;
        for (0..3) |c| offsets[3 * i + c] = pos + c * num;
        pos += 3 * num;
    }
    for (0..ac_strategy_mod.kNumValidStrategies) |i| {
        for (0..3) |c| {
            table_offsets[i * 3 + c] =
                offsets[@as(usize, kAcStrategyToQuantTableMap[i]) * 3 + c];
        }
    }
}

/// libjxl `kTotalTableSize` (sum of 3 * num over the 17 tables).
pub fn kTotalTableSize() usize {
    var total: usize = 0;
    for (0..kNumQuantTables) |i| {
        total += 3 * required_size_x[i] * required_size_y[i] * 64;
    }
    return total;
}

/// `DctQuantWeightParams`: eccentricity band parameters.
pub const DctParams = struct {
    num_bands: usize = 1,
    /// Band seeds (already `*64`-scaled, as DecodeDctParams leaves them).
    bands: [3][16]f32 = @splat(@splat(0)),
};

/// `kAlmostZero` of quant_weights.cc (1e-8) — distinct from the DC-quant
/// threshold below (quantizer.cc's 2^-16).
const qkAlmostZero: f32 = 1e-8;

/// `Mult` of quant_weights.cc.
fn bandMult2(v: f32) f32 {
    if (v > 0) return 1.0 + v;
    return 1.0 / (1.0 - v);
}

/// `GetQuantWeights(ROWS, COLS, ...)`: fills
/// `out[c * ROWS * COLS + y * COLS + x]` with the geometric
/// interpolation between eccentricity bands (FastPowf, matching the
/// values libjxl computes for its tables).
fn getQuantWeights(
    rows: usize,
    cols: usize,
    params: *const DctParams,
    out: []f32,
) !void {
    const num_bands = params.num_bands;
    for (0..3) |c| {
        var bands: [16]f32 = undefined;
        bands[0] = params.bands[c][0];
        if (bands[0] < qkAlmostZero) return error.InvalidQuantTable;
        for (1..num_bands) |i| {
            bands[i] = bands[i - 1] * bandMult2(params.bands[c][i]);
            if (bands[i] < qkAlmostZero) return error.InvalidQuantTable;
        }
        const scale = @as(f32, @floatFromInt(num_bands - 1)) /
            (std.math.sqrt2 + 1e-6);
        const rcpcol = scale / @as(f32, @floatFromInt(cols - 1));
        const rcprow = scale / @as(f32, @floatFromInt(rows - 1));
        for (0..rows) |y| {
            const dy = @as(f32, @floatFromInt(y)) * rcprow;
            const dy2 = dy * dy;
            for (0..cols) |x| {
                const dx = @as(f32, @floatFromInt(x)) * rcpcol;
                const scaled_dist = @sqrt(@mulAdd(f32, dx, dx, dy2));
                // InterpolateVec semantics.
                const idx: i32 = @intFromFloat(scaled_dist);
                var w: f32 = undefined;
                if (idx + 1 >= num_bands) {
                    w = bands[num_bands - 1];
                } else {
                    const frac = scaled_dist - @as(f32, @floatFromInt(idx));
                    const a = bands[@intCast(idx)];
                    const b = bands[@intCast(idx + 1)];
                    w = a * transform_lossy.fastPowf(b / a, frac);
                }
                out[c * rows * cols + y * cols + x] = w;
            }
        }
    }
}

/// Scalar `Interpolate(pos, max, array, len)` of quant_weights.cc.
fn interpolate(pos: f32, max: f32, array: []const f32) f32 {
    const scaled_pos = pos * @as(f32, @floatFromInt(array.len - 1)) / max;
    const idx: usize = @intFromFloat(scaled_pos);
    const clamped = @min(idx, array.len - 2);
    const frac = scaled_pos - @as(f32, @floatFromInt(clamped));
    const a = array[clamped];
    const b = array[clamped + 1];
    return a * transform_lossy.fastPowf(b / a, frac);
}

/// The AFV frequency table (`kFreqs`).
const kAfvFreqs = [16]f32{
    0xBAD,
    0xBAD,
    0.8517778890324296,
    5.37778436506804,
    0xBAD,
    0xBAD,
    4.734747904497923,
    5.449245381693219,
    1.6598270267479331,
    4,
    7.275749096817861,
    10.423227632456525,
    2.662932286148962,
    7.630657783650829,
    8.962388608184032,
    12.97166202570235,
};

/// One parsed quant-table encoding (the `QuantEncoding` union, flattened).
pub const QuantEncoding = struct {
    mode: QuantMode = .library,
    dct_params: DctParams = .{},
    dct_params_afv_4x4: DctParams = .{},
    idweights: [3][3]f32 = @splat(@splat(0)),
    dct2weights: [3][6]f32 = @splat(@splat(0)),
    dct4multipliers: [3][2]f32 = @splat(@splat(1)),
    dct4x8multipliers: [3]f32 = @splat(1),
    afv_weights: [3][9]f32 = @splat(@splat(0)),
    /// RAW mode: 3 * num values and the F16 denominator.
    raw_values: []i32 = &.{},
    raw_den: f32 = 0,
};

fn readDctParams(br: *BitReader, params: *DctParams) !void {
    params.num_bands = br.readBits(4) + 1;
    for (0..3) |c| {
        for (0..params.num_bands) |i| {
            params.bands[c][i] = try fields_ext.readF16(br);
        }
        if (params.bands[c][0] < qkAlmostZero) return error.InvalidQuantTable;
        params.bands[c][0] *= 64.0;
    }
}

/// `Decode` of one QuantEncoding (3-bit mode + mode-specific fields).
/// The RAW table values are decoded separately by the caller (they need
/// the modular stream).
pub fn readQuantEncoding(
    br: *BitReader,
    table_index: usize,
    enc: *QuantEncoding,
) !void {
    const required_size = required_size_x[table_index] *
        required_size_y[table_index];
    const mode: u3 = @intCast(br.readBits(3));
    enc.mode = @enumFromInt(mode);
    switch (enc.mode) {
        .library => {}, // predefined index is 0 bits (kNumPredefinedTables=1)
        .id => {
            if (required_size != 1) return error.InvalidQuantTable;
            for (0..3) |c| {
                for (0..3) |i| {
                    enc.idweights[c][i] = try fields_ext.readF16(br);
                    if (@abs(enc.idweights[c][i]) < qkAlmostZero)
                        return error.InvalidQuantTable;
                    enc.idweights[c][i] *= 64;
                }
            }
        },
        .dct2 => {
            if (required_size != 1) return error.InvalidQuantTable;
            for (0..3) |c| {
                for (0..6) |i| {
                    enc.dct2weights[c][i] = try fields_ext.readF16(br);
                    if (@abs(enc.dct2weights[c][i]) < qkAlmostZero)
                        return error.InvalidQuantTable;
                    enc.dct2weights[c][i] *= 64;
                }
            }
        },
        .dct4x8 => {
            if (required_size != 1) return error.InvalidQuantTable;
            for (0..3) |c| {
                enc.dct4x8multipliers[c] = try fields_ext.readF16(br);
                if (@abs(enc.dct4x8multipliers[c]) < qkAlmostZero)
                    return error.InvalidQuantTable;
            }
            try readDctParams(br, &enc.dct_params);
        },
        .dct4 => {
            if (required_size != 1) return error.InvalidQuantTable;
            for (0..3) |c| {
                for (0..2) |i| {
                    enc.dct4multipliers[c][i] = try fields_ext.readF16(br);
                    if (@abs(enc.dct4multipliers[c][i]) < qkAlmostZero)
                        return error.InvalidQuantTable;
                }
            }
            try readDctParams(br, &enc.dct_params);
        },
        .afv => {
            if (required_size != 1) return error.InvalidQuantTable;
            for (0..3) |c| {
                for (0..9) |i| {
                    enc.afv_weights[c][i] = try fields_ext.readF16(br);
                }
                for (0..6) |i| {
                    enc.afv_weights[c][i] *= 64;
                }
            }
            try readDctParams(br, &enc.dct_params);
            try readDctParams(br, &enc.dct_params_afv_4x4);
        },
        .dct => {
            try readDctParams(br, &enc.dct_params);
        },
        .raw => {
            enc.raw_den = try fields_ext.readF16(br);
            if (enc.raw_den < kAlmostZero) return error.InvalidQuantTable;
        },
    }
}

// --- Library (Libshroom) defaults, `DequantMatricesLibraryDef` ---

fn mkParams(comptime n: usize, x: [n]f32, y: [n]f32, b: [n]f32) DctParams {
    var p = DctParams{ .num_bands = n };
    p.bands[0] = x ++ @as([16 - n]f32, @splat(0));
    p.bands[1] = y ++ @as([16 - n]f32, @splat(0));
    p.bands[2] = b ++ @as([16 - n]f32, @splat(0));
    return p;
}

/// The 17 library table encodings (`LibraryInit`). Entries follow the
/// QuantTable order; DCT-family tables carry band params, the rest their
/// mode-specific weights.
pub fn libraryEncodings() [kNumQuantTables]QuantEncoding {
    var e: [kNumQuantTables]QuantEncoding = undefined;
    // T0 DCT-8.
    e[0] = .{
        .mode = .dct,
        .dct_params = mkParams(6, .{ 3150.0, 0.0, -0.4, -0.4, -0.4, -2.0 }, .{ 560.0, 0.0, -0.3, -0.3, -0.3, -0.3 }, .{ 512.0, -2.0, -1.0, 0.0, -1.0, -2.0 }),
    };
    // T1 IDENTITY.
    e[1] = .{
        .mode = .id,
        .idweights = .{
            .{ 280.0, 3160.0, 3160.0 },
            .{ 60.0, 864.0, 864.0 },
            .{ 18.0, 200.0, 200.0 },
        },
    };
    // T2 DCT2X2.
    e[2] = .{
        .mode = .dct2,
        .dct2weights = .{
            .{ 3840.0, 2560.0, 1280.0, 640.0, 480.0, 300.0 },
            .{ 960.0, 640.0, 320.0, 180.0, 140.0, 120.0 },
            .{ 640.0, 320.0, 128.0, 64.0, 32.0, 16.0 },
        },
    };
    // T3 DCT4X4.
    e[3] = .{
        .mode = .dct4,
        .dct_params = mkParams(4, .{ 2200.0, 0.0, 0.0, 0.0 }, .{ 392.0, 0.0, 0.0, 0.0 }, .{ 112.0, -0.25, -0.25, -0.5 }),
        .dct4multipliers = .{ .{ 1.0, 1.0 }, .{ 1.0, 1.0 }, .{ 1.0, 1.0 } },
    };
    // T4 DCT16X16.
    e[4] = .{
        .mode = .dct,
        .dct_params = mkParams(7, .{ 8996.8725711814115328, -1.3000777393353804, -0.49424529824571225, -0.439093774457103443, -0.6350101832695744, -0.90177264050827612, -1.6162099239887414 }, .{ 3191.48366296844234752, -0.67424582104194355, -0.80745813428471001, -0.44925837484843441, -0.35865440981033403, -0.31322389111877305, -0.37615025315725483 }, .{ 1157.50408145487200256, -2.0531423165804414, -1.4, -0.50687130033378396, -0.42708730624733904, -1.4856834539296244, -4.9209142884401604 }),
    };
    // T5 DCT32X32.
    e[5] = .{
        .mode = .dct,
        .dct_params = mkParams(8, .{ 15718.40830982518931456, -1.025, -0.98, -0.9012, -0.4, -0.48819395464, -0.421064, -0.27 }, .{ 7305.7636810695983104, -0.8041958212306401, -0.7633036457487539, -0.55660379990111464, -0.49785304658857626, -0.43699592683512467, -0.40180866526242109, -0.27321683125358037 }, .{ 3803.53173721215041536, -3.060733579805728, -2.0413270132490346, -2.0235650159727417, -0.5495389509954993, -0.4, -0.4, -0.3 }),
    };
    // T6 DCT16X8 / DCT8X16 (DCT8X16()).
    e[6] = .{
        .mode = .dct,
        .dct_params = mkParams(7, .{ 7240.7734393502, -0.7, -0.7, -0.2, -0.2, -0.2, -0.5 }, .{ 1448.15468787004, -0.5, -0.5, -0.5, -0.2, -0.2, -0.2 }, .{ 506.854140754517, -1.4, -0.2, -0.5, -0.5, -1.5, -3.6 }),
    };
    // T7 DCT32X8 / DCT8X32 (DCT8X32()).
    e[7] = .{
        .mode = .dct,
        .dct_params = mkParams(8, .{ 16283.2494710648897, -1.7812845336559429, -1.6309059012653515, -1.0382179034313539, -0.85, -0.7, -0.9, -1.2360638576849587 }, .{ 5089.15750884921511936, -0.320049391452786891, -0.35362849922161446, -0.30340000000000003, -0.61, -0.5, -0.5, -0.6 }, .{ 3397.77603275308720128, -0.321327362693153371, -0.34507619223117997, -0.70340000000000003, -0.9, -1.0, -1.0, -1.1754605576265209 }),
    };
    // T8 DCT32X16 / DCT16X32 (DCT16X32()).
    e[8] = .{
        .mode = .dct,
        .dct_params = mkParams(8, .{ 13844.97076442300573, -0.97113799999999995, -0.658, -0.42026, -0.22712, -0.2206, -0.226, -0.6 }, .{ 4798.964084220744293, -0.61125308982767057, -0.83770786552491361, -0.79014862079498627, -0.2692727459704829, -0.38272769465388551, -0.22924222653091453, -0.20719098826199578 }, .{ 1807.236946760964614, -1.2, -1.2, -0.7, -0.7, -0.7, -0.4, -0.5 }),
    };
    // T9 DCT4X8 / DCT8X4.
    e[9] = .{
        .mode = .dct4x8,
        .dct_params = mkParams(4, .{ 2198.050556016380522, -0.96269623020744692, -0.76194253026666783, -0.6551140670773547 }, .{ 764.3655248643528689, -0.92630200888366945, -0.9675229603596517, -0.27845290869168118 }, .{ 527.107573587542228, -1.4594385811273854, -1.450082094097871593, -1.5843722511996204 }),
        .dct4x8multipliers = .{ 1.0, 1.0, 1.0 },
    };
    // T10 AFV (AFV0(): DCT4X8 dct_params + DCT4X4 dct_params + weights).
    e[10] = .{
        .mode = .afv,
        .dct_params = e[9].dct_params,
        .dct_params_afv_4x4 = e[3].dct_params,
        .afv_weights = .{
            .{ 3072.0, 3072.0, 256.0, 256.0, 256.0, 414.0, 0.0, 0.0, 0.0 },
            .{ 1024.0, 1024.0, 50.0, 50.0, 50.0, 58.0, 0.0, 0.0, 0.0 },
            .{ 384.0, 384.0, 12.0, 12.0, 12.0, 22.0, -0.25, -0.25, -0.25 },
        },
    };
    // Large tables: family A (x26629.073922049845) and B (x23629.073922049845)
    // share the band tails; seeds scale per table.
    const famA = struct {
        fn params(comptime mult: f32) DctParams {
            return mkParams(8, .{ mult * 26629.073922049845, -1.025, -0.78, -0.65012, -0.19041574084286472, -0.20819395464, -0.421064, -0.32733845535848671 }, .{ mult * 9311.3238710010046, -0.3041958212306401, -0.3633036457487539, -0.35660379990111464, -0.3443074455424403, -0.33699592683512467, -0.30180866526242109, -0.27321683125358037 }, .{ mult * 4992.2486445538634, -1.2, -1.2, -0.8, -0.7, -0.7, -0.4, -0.5 });
        }
    };
    const famB = struct {
        fn params(comptime mult: f32) DctParams {
            return mkParams(8, .{ mult * 23629.073922049845, -1.025, -0.78, -0.65012, -0.19041574084286472, -0.20819395464, -0.421064, -0.32733845535848671 }, .{ mult * 8611.3238710010046, -0.3041958212306401, -0.3633036457487539, -0.35660379990111464, -0.3443074455424403, -0.33699592683512467, -0.30180866526242109, -0.27321683125358037 }, .{ mult * 4492.2486445538634, -1.2, -1.2, -0.8, -0.7, -0.7, -0.4, -0.5 });
        }
    };
    // T11 DCT64X64 (0.9 x A), T12 DCT32X64 (0.65 x B), T13 DCT128X128
    // (1.8 x A), T14 DCT64X128 (1.3 x B), T15 DCT256X256 (3.6 x A),
    // T16 DCT128X256 (2.6 x B).
    e[11] = .{ .mode = .dct, .dct_params = famA.params(0.9) };
    e[12] = .{ .mode = .dct, .dct_params = famB.params(0.65) };
    e[13] = .{ .mode = .dct, .dct_params = famA.params(1.8) };
    e[14] = .{ .mode = .dct, .dct_params = famB.params(1.3) };
    e[15] = .{ .mode = .dct, .dct_params = famA.params(3.6) };
    e[16] = .{ .mode = .dct, .dct_params = famB.params(2.6) };
    return e;
}

/// `ComputeQuantTable` (decoder side): fills `table` (the dequant values
/// = 1/weights) for one table index from an encoding.
fn computeQuantTable(
    table_index: usize,
    enc: *const QuantEncoding,
    table: []f32,
) !void {
    const wrows = 8 * required_size_x[table_index];
    const wcols = 8 * required_size_y[table_index];
    const num = wrows * wcols;
    var weights: [3 * 64 * 32 * 32]f32 = undefined; // 3 * kMaxCoeffArea
    switch (enc.mode) {
        .library => return error.InvalidQuantTable, // replaced by the caller
        .id => {
            // GetQuantWeightsIdentity.
            for (0..3) |c| {
                for (0..64) |i| weights[64 * c + i] = enc.idweights[c][0];
                weights[64 * c + 1] = enc.idweights[c][1];
                weights[64 * c + 8] = enc.idweights[c][1];
                weights[64 * c + 9] = enc.idweights[c][2];
            }
        },
        .dct2 => {
            // GetQuantWeightsDCT2.
            for (0..3) |c| {
                const start = c * 64;
                weights[start] = 0xBAD;
                weights[start + 1] = enc.dct2weights[c][0];
                weights[start + 8] = enc.dct2weights[c][0];
                weights[start + 9] = enc.dct2weights[c][1];
                for (0..2) |y| {
                    for (0..2) |x| {
                        weights[start + y * 8 + x + 2] = enc.dct2weights[c][2];
                        weights[start + (y + 2) * 8 + x] = enc.dct2weights[c][2];
                    }
                }
                for (0..2) |y| {
                    for (0..2) |x| {
                        weights[start + (y + 2) * 8 + x + 2] = enc.dct2weights[c][3];
                    }
                }
                for (0..4) |y| {
                    for (0..4) |x| {
                        weights[start + y * 8 + x + 4] = enc.dct2weights[c][4];
                        weights[start + (y + 4) * 8 + x] = enc.dct2weights[c][4];
                    }
                }
                for (0..4) |y| {
                    for (0..4) |x| {
                        weights[start + (y + 4) * 8 + x + 4] = enc.dct2weights[c][5];
                    }
                }
            }
        },
        .dct4 => {
            var w4: [3 * 16]f32 = undefined;
            try getQuantWeights(4, 4, &enc.dct_params, &w4);
            for (0..3) |c| {
                for (0..8) |y| {
                    for (0..8) |x| {
                        weights[c * num + y * 8 + x] =
                            w4[c * 16 + (y / 2) * 4 + (x / 2)];
                    }
                }
                weights[c * num + 1] /= enc.dct4multipliers[c][0];
                weights[c * num + 8] /= enc.dct4multipliers[c][0];
                weights[c * num + 8 + 1] /= enc.dct4multipliers[c][1];
            }
        },
        .dct4x8 => {
            var w48: [3 * 32]f32 = undefined;
            try getQuantWeights(4, 8, &enc.dct_params, &w48);
            for (0..3) |c| {
                for (0..8) |y| {
                    for (0..8) |x| {
                        weights[c * num + y * 8 + x] =
                            w48[c * 32 + (y / 2) * 8 + x];
                    }
                }
                weights[c * num + 8] /= enc.dct4x8multipliers[c];
            }
        },
        .dct => {
            try getQuantWeights(wrows, wcols, &enc.dct_params, weights[0 .. 3 * num]);
        },
        .raw => {
            if (enc.raw_values.len != 3 * num) return error.InvalidQuantTable;
            for (0..3 * num) |i| {
                weights[i] = 1.0 / (enc.raw_den * @as(f32, @floatFromInt(enc.raw_values[i])));
            }
        },
        .afv => {
            var w48: [3 * 32]f32 = undefined;
            try getQuantWeights(4, 8, &enc.dct_params, &w48);
            var w44: [3 * 16]f32 = undefined;
            try getQuantWeights(4, 4, &enc.dct_params_afv_4x4, &w44);
            const lo: f32 = 0.8517778890324296;
            const hi: f32 = 12.97166202570235 - lo + 1e-6;
            for (0..3) |c| {
                var bands: [4]f32 = undefined;
                bands[0] = enc.afv_weights[c][5];
                if (bands[0] < qkAlmostZero) return error.InvalidQuantTable;
                for (1..4) |i| {
                    bands[i] = bands[i - 1] * bandMult2(enc.afv_weights[c][i + 5]);
                    if (bands[i] < qkAlmostZero) return error.InvalidQuantTable;
                }
                const start = c * 64;
                weights[start] = 1;
                weights[start + 1 * 8 + 0] = enc.afv_weights[c][0];
                weights[start + 0 * 8 + 1] = enc.afv_weights[c][1];
                weights[start + 2 * 8 + 0] = enc.afv_weights[c][2];
                weights[start + 0 * 8 + 2] = enc.afv_weights[c][3];
                weights[start + 2 * 8 + 2] = enc.afv_weights[c][4];
                for (0..4) |y| {
                    for (0..4) |x| {
                        if (x < 2 and y < 2) continue;
                        const val = interpolate(kAfvFreqs[y * 4 + x] - lo, hi, &bands);
                        weights[start + 2 * y * 8 + 2 * x] = val;
                    }
                }
                for (0..4) |y| {
                    for (0..8) |x| {
                        if (x == 0 and y == 0) continue;
                        weights[start + (2 * y + 1) * 8 + x] = w48[c * 32 + y * 8 + x];
                    }
                }
                for (0..4) |y| {
                    for (0..4) |x| {
                        if (x == 0 and y == 0) continue;
                        weights[start + (2 * y) * 8 + 2 * x + 1] = w44[c * 16 + y * 4 + x];
                    }
                }
            }
        },
    }
    // table = 1/weights (the dequant values).
    for (0..3 * num) |i| {
        if (weights[i] >= 1.0 / qkAlmostZero or weights[i] < qkAlmostZero) {
            return error.InvalidQuantTable;
        }
        table[i] = 1.0 / weights[i];
    }
}

/// The full dequant-matrices set of one frame: parses the codestream
/// encodings and computes the tables for the used strategies
/// (`DequantMatrices::Decode` + `EnsureComputed`).
pub const DequantMatrices = struct {
    encodings: [kNumQuantTables]QuantEncoding = libraryEncodings(),
    /// Flat dequant values, `kTotalTableSize` floats.
    tables: []f32 = &.{},
    table_offsets: [ac_strategy_mod.kNumValidStrategies * 3]usize = @splat(0),
    computed: bool = false,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) DequantMatrices {
        var dm = DequantMatrices{ .allocator = allocator };
        computeTableOffsets(&dm.table_offsets);
        return dm;
    }

    pub fn deinit(self: *DequantMatrices) void {
        for (&self.encodings) |*e| {
            if (e.raw_values.len != 0) {
                self.allocator.free(e.raw_values);
                e.raw_values = &.{};
            }
        }
        if (self.tables.len != 0) {
            self.allocator.free(self.tables);
            self.tables = &.{};
        }
    }

    /// `DequantMatrices::Decode`: the all-default bit, then up to 17
    /// encodings. RAW tables are decoded through the modular stream
    /// (like `DecodeQuantTable`).
    pub fn read(
        self: *DequantMatrices,
        br: *BitReader,
        global: *stream.EntropyCode,
        fd: *const FrameDim,
    ) !void {
        const all_default = br.readBits(1) != 0;
        if (!all_default) {
            for (0..kNumQuantTables) |i| {
                try readQuantEncoding(br, i, &self.encodings[i]);
                if (self.encodings[i].mode == .raw) {
                    const size_x = required_size_x[i] * 8;
                    const size_y = required_size_y[i] * 8;
                    var img = Image.create(self.allocator);
                    defer img.deinit();
                    for (0..3) |_| {
                        const ch = try Channel.create(
                            self.allocator,
                            size_x,
                            size_y,
                            0,
                            0,
                        );
                        try img.channels.append(self.allocator, ch);
                    }
                    const sid = ModularStreamId.quantTable(i).id(fd);
                    try stream.decodeStream(.{
                        .allocator = self.allocator,
                        .br = br,
                        .image = &img,
                        .group_id = sid,
                        .max_chan_size = 0xFFFFFF,
                        .global = global,
                        .undo_transforms = true,
                        .bitdepth = 8,
                    });
                    const num = size_x * size_y;
                    const vals = try self.allocator.alloc(i32, 3 * num);
                    for (0..3) |c| {
                        const ch = &img.channels.items[c];
                        if (ch.w != size_x or ch.h != size_y)
                            return error.InvalidQuantTable;
                        for (0..size_y) |y| {
                            for (0..size_x) |x| {
                                const v = ch.row(y)[x];
                                if (v <= 0 or v >= 65536)
                                    return error.InvalidQuantTable;
                                vals[c * num + y * size_x + x] = v;
                            }
                        }
                    }
                    self.encodings[i].raw_values = vals;
                }
            }
        }
    }

    /// `EnsureComputed(used_acs)`: compute the dequant tables for every
    /// strategy in `used_acs` (library defaults for library entries).
    pub fn ensureComputed(self: *DequantMatrices, used_acs: u32) !void {
        if (self.tables.len == 0) {
            self.tables = try self.allocator.alloc(f32, kTotalTableSize());
        }
        const library = libraryEncodings();
        var kind_mask: u32 = 0;
        for (0..ac_strategy_mod.kNumValidStrategies) |i| {
            if (used_acs & (@as(u32, 1) << @intCast(i)) != 0) {
                kind_mask |= @as(u32, 1) << @as(u5, @intCast(kAcStrategyToQuantTableMap[i]));
            }
        }
        // Per-table flat offsets (EnsureComputed's offsets array).
        var offsets: [kNumQuantTables * 3]usize = undefined;
        var pos: usize = 0;
        for (0..kNumQuantTables) |i| {
            const num = required_size_x[i] * required_size_y[i] * 64;
            for (0..3) |c| offsets[3 * i + c] = pos + c * num;
            pos += 3 * num;
        }
        for (0..kNumQuantTables) |t| {
            if (kind_mask & (@as(u32, 1) << @intCast(t)) == 0) continue;
            const num = required_size_x[t] * required_size_y[t] * 64;
            const toff = offsets[3 * t];
            if (self.encodings[t].mode == .library) {
                try computeQuantTable(t, &library[t], self.tables[toff .. toff + 3 * num]);
            } else {
                try computeQuantTable(t, &self.encodings[t], self.tables[toff .. toff + 3 * num]);
            }
        }
        self.computed = true;
    }

    /// `DequantMatrix(kind, c)`: the dequant values of a strategy and
    /// channel (length = covered_blocks * 64).
    pub fn matrix(self: *const DequantMatrices, kind: AcStrategyType, c: usize) []const f32 {
        const off = self.table_offsets[@intFromEnum(kind) * 3 + c];
        const num = required_size_x[kAcStrategyToQuantTableMap[@intFromEnum(kind)]] *
            required_size_y[kAcStrategyToQuantTableMap[@intFromEnum(kind)]] * 64;
        return self.tables[off .. off + num];
    }
};

test "dequant matrix library values match the DCT-8 port" {
    const alloc = std.testing.allocator;
    var dm = DequantMatrices.init(alloc);
    defer dm.deinit();
    try dm.ensureComputed(1); // DCT-8 only.
    const m = dm.matrix(.dct, 0);
    const w = transform_lossy.libshroomDct8QuantWeights();
    for (0..64) |k| {
        try std.testing.expectApproxEqAbs(1.0 / w[k], m[k], 1e-3);
    }
}

test "dequant matrices: all strategies compute, monotone-ish weights" {
    const alloc = std.testing.allocator;
    var dm = DequantMatrices.init(alloc);
    defer dm.deinit();
    try dm.ensureComputed(0xFFFFFFFF); // every strategy.
    // DC heaviest (smallest dequant value) for the DCT-8 and 32x32 tables.
    const m8 = dm.matrix(.dct, 1);
    try std.testing.expect(m8[0] < m8[63]);
    const m32 = dm.matrix(.dct32x32, 1);
    try std.testing.expect(m32[0] < m32[1023]);
    const m16x8 = dm.matrix(.dct16x8, 0);
    try std.testing.expect(m16x8[0] < m16x8[127]);
    // Identity: flat idweights[c][0] outside the special positions.
    const mi = dm.matrix(.identity, 1);
    try std.testing.expectApproxEqAbs(1.0 / 60.0, mi[2], 1e-6);
    try std.testing.expectApproxEqAbs(1.0 / 864.0, mi[1], 1e-6);
}
