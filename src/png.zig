//! PNG image I/O through the zig-png package (the counterpart of pnm.zig):
//! streaming decode into the interleaved PixelBuffer and streaming encode
//! out of it, with color-metadata passthrough between the PNG chunk world
//! (iCCP / sRGB / cICP / cHRM / gAMA) and the JXL ColorEncoding bundle.
//!
//! Pixel fidelity: samples are taken from the packed scanlines zig-png
//! reconstructs (`nextRow`), NOT from its RGBA8 expansion — 16-bit PNGs
//! stay 16-bit end to end, sub-8-bit gray (1/2/4) is scaled to 8-bit with
//! the same rounding the PNM path uses (bit replication and (v*255+max/2)/max
//! coincide for power-of-two depths), indexed images expand through the
//! PLTE/tRNS palette, grayscale/truecolor tRNS becomes a binary alpha
//! channel, and Adam7 rows scatter by their pass geometry.
//!
//! Color fidelity (lossless path): an iCCP profile is carried verbatim
//! into the JXL codestream's ICC stream (and back out into the output
//! PNG); cICP/sRGB/cHRM+gAMA map onto the JXL ColorEncoding enums and
//! custom white-point/primaries/gamma fields (and back), so no
//! source-tagged PNG loses its color declaration.
//!
//! Memory model: decode never holds the source file or the PNG raster —
//! zig-png streams scanlines (64 KiB inflate window + two scanlines +
//! a 64 KiB caller input buffer); encode writes IDAT chunks straight into
//! the caller's writer (bounded 64 KiB deflate output + one packed
//! scanline). Only the codec's whole-image PixelBuffer is allocated.

const std = @import("std");
const png = @import("png");
const pixel_mod = @import("codec/pixel.zig");
const color_mod = @import("headers").color;

const Allocator = std.mem.Allocator;
const PixelBuffer = pixel_mod.PixelBuffer;
const ColorEncoding = color_mod.ColorEncoding;

/// True when `data` starts with the PNG signature.
pub fn isPng(data: []const u8) bool {
    return data.len >= png.signature.len and
        std.mem.eql(u8, data[0..png.signature.len], &png.signature);
}

/// The color metadata found in a source PNG, resolved in PNG priority
/// order (cICP, iCCP, sRGB, cHRM/gAMA).
pub const SourceColor = struct {
    /// Raw ICC profile bytes from iCCP (allocated; caller frees) or null.
    icc: ?[]u8 = null,
    /// sRGB-chunk rendering intent (PNG priority: below iCCP).
    srgb_intent: ?png.color.RenderingIntent = null,
    /// gAMA file gamma (e.g. 0.45455), null without a gAMA chunk.
    gamma: ?f64 = null,
    /// cHRM primaries/white point, null without a cHRM chunk.
    chromaticities: ?png.color.Chromaticities = null,
    /// cICP signaling (PNG Third Edition), null without a cICP chunk.
    cicp: ?png.color.Cicp = null,
};

/// Decoded PNG: pixels plus the source color metadata.
pub const SourceImage = struct {
    pixels: PixelBuffer,
    color: SourceColor,

    pub fn deinit(self: *SourceImage) void {
        self.pixels.deinit();
    }
};

/// Reads one sub-byte (1/2/4-bit) MSB-first packed gray sample.
inline fn readSubByte(row: []const u8, index: usize, depth: u3) u16 {
    const bit_index = index * depth;
    const shift: u3 = @intCast(8 - @as(u4, depth) - (bit_index & 7));
    const mask: u8 = @intCast((@as(u16, 1) << depth) - 1);
    return (row[bit_index >> 3] >> shift) & mask;
}

/// Scales a `depth`-bit sample (depth 1/2/4) to 0..255 with the PNM-path
/// rounding (identical to bit replication for power-of-two depths).
inline fn scaleTo8(v: u16, depth: u8) u8 {
    const max: u16 = @intCast((@as(u16, 1) << @intCast(depth)) - 1);
    return @intCast((@as(u32, v) * 255 + max / 2) / max);
}

/// Streams a PNG from `input` into a PixelBuffer plus color metadata.
/// `input` is consumed scanline by scanline; the source file never has to
/// be resident in memory.
pub fn read(allocator: Allocator, input: *std.Io.Reader) !SourceImage {
    var decoder: png.Decoder = undefined;
    try decoder.init(allocator, input, .{});
    defer decoder.deinit();

    const info = decoder.info;
    var layout: pixel_mod.Layout = undefined;
    var has_alpha = false;
    switch (info.color_type) {
        .grayscale => {
            layout = .gray;
            has_alpha = decoder.transparency != .none;
        },
        .grayscale_alpha => {
            layout = .gray;
            has_alpha = true;
        },
        .truecolor => {
            layout = .rgb;
            has_alpha = decoder.transparency != .none;
        },
        .truecolor_alpha => {
            layout = .rgb;
            has_alpha = true;
        },
        .indexed => {
            layout = .rgb;
            has_alpha = blk: {
                for (decoder.palette.slice()) |entry| {
                    if (entry.a != 255) break :blk true;
                }
                break :blk false;
            };
        },
    }
    // 1/2/4/8-bit inputs become 8-bit samples (like every PNG reader,
    // libjxl included); 16 stays 16.
    const bitdepth: u8 = if (info.bit_depth == 16) 16 else 8;

    var pb = try PixelBuffer.create(
        allocator,
        info.width,
        info.height,
        layout,
        has_alpha,
        bitdepth,
    );
    errdefer pb.deinit();

    // Indexed rows expand through the palette/tRNS with zig-png's
    // validated expander (a per-pass-width scratch row).
    const indexed_scratch: ?[]png.Rgba8 = if (info.color_type == .indexed)
        try allocator.alloc(png.Rgba8, info.width)
    else
        null;
    defer if (indexed_scratch) |s| allocator.free(s);

    const nch = pb.numChannels();
    const wide = bitdepth == 16;
    const alpha_max: u16 = @intCast((@as(u32, 1) << @intCast(bitdepth)) - 1);
    const trns_gray: ?u16 = switch (decoder.transparency) {
        .grayscale => |v| v,
        else => null,
    };
    const trns_rgb: ?struct { r: u16, g: u16, b: u16 } = switch (decoder.transparency) {
        .truecolor => |v| .{ .r = v.r, .g = v.g, .b = v.b },
        else => null,
    };

    while (try decoder.nextRow()) |row| {
        const y: usize = row.y;
        switch (info.color_type) {
            .indexed => {
                const scratch = indexed_scratch.?[0..row.pixels];
                try png.expandRgba8(
                    info,
                    &decoder.palette,
                    decoder.transparency,
                    row.bytes,
                    row.pixels,
                    scratch,
                );
                var i: usize = 0;
                while (i < row.pixels) : (i += 1) {
                    const x: usize = row.x_start + i * row.x_step;
                    const dst = (y * pb.xsize + x) * nch;
                    pb.data[dst] = scratch[i].r;
                    pb.data[dst + 1] = scratch[i].g;
                    pb.data[dst + 2] = scratch[i].b;
                    if (has_alpha) pb.data[dst + 3] = scratch[i].a;
                }
            },
            .grayscale => {
                const alpha_ch: usize = if (has_alpha) 1 else 0;
                const sub: bool = info.bit_depth < 8;
                var i: usize = 0;
                while (i < row.pixels) : (i += 1) {
                    const x: usize = row.x_start + i * row.x_step;
                    const dst = (y * pb.xsize + x) * nch;
                    const raw: u16 = if (wide)
                        std.mem.readInt(u16, row.bytes[i * 2 ..][0..2], .big)
                    else if (sub)
                        readSubByte(row.bytes, i, @intCast(info.bit_depth))
                    else
                        row.bytes[i];
                    const v: u16 = if (sub) scaleTo8(raw, info.bit_depth) else raw;
                    pb.data[dst] = v;
                    if (alpha_ch != 0) {
                        pb.data[dst + 1] =
                            if (raw == trns_gray.?) 0 else alpha_max;
                    }
                }
            },
            .grayscale_alpha => {
                var i: usize = 0;
                while (i < row.pixels) : (i += 1) {
                    const x: usize = row.x_start + i * row.x_step;
                    const dst = (y * pb.xsize + x) * nch;
                    if (wide) {
                        const base = i * 4;
                        pb.data[dst] = std.mem.readInt(u16, row.bytes[base..][0..2], .big);
                        pb.data[dst + 1] = std.mem.readInt(u16, row.bytes[base + 2 ..][0..2], .big);
                    } else {
                        pb.data[dst] = row.bytes[i * 2];
                        pb.data[dst + 1] = row.bytes[i * 2 + 1];
                    }
                }
            },
            .truecolor => {
                var i: usize = 0;
                while (i < row.pixels) : (i += 1) {
                    const x: usize = row.x_start + i * row.x_step;
                    const dst = (y * pb.xsize + x) * nch;
                    if (wide) {
                        const base = i * 6;
                        const r = std.mem.readInt(u16, row.bytes[base..][0..2], .big);
                        const g = std.mem.readInt(u16, row.bytes[base + 2 ..][0..2], .big);
                        const b = std.mem.readInt(u16, row.bytes[base + 4 ..][0..2], .big);
                        pb.data[dst] = r;
                        pb.data[dst + 1] = g;
                        pb.data[dst + 2] = b;
                        if (has_alpha) {
                            const t = trns_rgb.?;
                            pb.data[dst + 3] =
                                if (r == t.r and g == t.g and b == t.b) 0 else alpha_max;
                        }
                    } else {
                        const base = i * 3;
                        const r = row.bytes[base];
                        const g = row.bytes[base + 1];
                        const b = row.bytes[base + 2];
                        pb.data[dst] = r;
                        pb.data[dst + 1] = g;
                        pb.data[dst + 2] = b;
                        if (has_alpha) {
                            const t = trns_rgb.?;
                            pb.data[dst + 3] =
                                if (r == t.r and g == t.g and b == t.b) 0 else alpha_max;
                        }
                    }
                }
            },
            .truecolor_alpha => {
                var i: usize = 0;
                while (i < row.pixels) : (i += 1) {
                    const x: usize = row.x_start + i * row.x_step;
                    const dst = (y * pb.xsize + x) * nch;
                    if (wide) {
                        const base = i * 8;
                        pb.data[dst] = std.mem.readInt(u16, row.bytes[base..][0..2], .big);
                        pb.data[dst + 1] = std.mem.readInt(u16, row.bytes[base + 2 ..][0..2], .big);
                        pb.data[dst + 2] = std.mem.readInt(u16, row.bytes[base + 4 ..][0..2], .big);
                        pb.data[dst + 3] = std.mem.readInt(u16, row.bytes[base + 6 ..][0..2], .big);
                    } else {
                        const base = i * 4;
                        pb.data[dst] = row.bytes[base];
                        pb.data[dst + 1] = row.bytes[base + 1];
                        pb.data[dst + 2] = row.bytes[base + 2];
                        pb.data[dst + 3] = row.bytes[base + 3];
                    }
                }
            },
        }
    }

    var color = SourceColor{};
    if (decoder.color_metadata.icc_profile.len > 0) {
        color.icc = try allocator.dupe(u8, decoder.color_metadata.icc_profile);
        errdefer allocator.free(color.icc.?);
    }
    color.srgb_intent = decoder.color_metadata.srgb_intent;
    color.gamma = decoder.color_metadata.gamma;
    color.chromaticities = decoder.color_metadata.chromaticities;
    color.cicp = decoder.color_metadata.cicp;

    return .{ .pixels = pb, .color = color };
}

/// How the output PNG declares its color space.
pub const OutputColor = union(enum) {
    /// No color chunks at all.
    none,
    /// An sRGB chunk with the given rendering intent.
    srgb: png.color.RenderingIntent,
    /// An iCCP chunk (profile must be an RGB matrix/TRC ICC v2/v4).
    icc: IccOut,
    /// A cICP chunk (PNG Third Edition).
    cicp: png.color.Cicp,
    /// gAMA (and cHRM when chromaticities are known).
    gamma_chromaticities: png.color.Encoding.GammaChromaticities,

    pub const IccOut = struct {
        name: []const u8 = "ICC profile",
        profile: []const u8,
    };
};

/// True when `profile` is an ICC v2/v4 RGB matrix/TRC profile zig-png can
/// serialize into an iCCP chunk (LUT/A2B pipelines are out of its scope).
pub fn iccSupported(profile: []const u8) bool {
    if (profile.len < 132) return false;
    _ = png.chroma.icc.MatrixTrcProfile.parse(profile) catch return false;
    return true;
}

/// Streams a PixelBuffer as a PNG into `output` (IDAT chunks are emitted
/// incrementally; nothing raster-sized is buffered).
pub fn write(
    allocator: Allocator,
    output: *std.Io.Writer,
    pb: *const PixelBuffer,
    color: OutputColor,
) !void {
    const color_type: png.ColorType = switch (pb.layout) {
        .gray => if (pb.has_alpha) .grayscale_alpha else .grayscale,
        .rgb => if (pb.has_alpha) .truecolor_alpha else .truecolor,
    };
    const info: png.ImageInfo = .{
        .width = @intCast(pb.xsize),
        .height = @intCast(pb.ysize),
        .bit_depth = pb.bitdepth,
        .color_type = color_type,
        .interlace = .none,
    };
    info.validate() catch return error.InvalidPngOutput;

    var metadata: png.Encoder.Metadata = .{};
    switch (color) {
        .none => metadata.color = .none,
        .srgb => |intent| metadata.color = .{ .srgb = intent },
        .icc => |icc| {
            if (!iccSupported(icc.profile)) return error.UnsupportedIccProfile;
            metadata.color = .{ .icc = .{
                .name = icc.name,
                .profile = icc.profile,
            } };
        },
        .cicp => |value| metadata.color = .{ .cicp = value },
        .gamma_chromaticities => |value| metadata.color = .{ .gamma_chromaticities = value },
    }

    var encoder: png.Encoder = undefined;
    try encoder.init(allocator, output, info, metadata, .{
        .filter = .adaptive,
    });
    defer encoder.deinit();

    const row_bytes = try info.rowBytes(info.width);
    const row_buf = try allocator.alloc(u8, row_bytes);
    defer allocator.free(row_buf);

    const nch = pb.numChannels();
    var y: usize = 0;
    while (y < pb.ysize) : (y += 1) {
        const src = pb.data[y * pb.xsize * nch .. (y + 1) * pb.xsize * nch];
        if (pb.bitdepth == 16) {
            var o: usize = 0;
            for (src) |v| {
                row_buf[o] = @intCast(v >> 8);
                row_buf[o + 1] = @intCast(v & 0xFF);
                o += 2;
            }
        } else {
            // Mask like the PNM writer: values above the nominal range
            // (a caller-side invariant violation) fold instead of
            // trapping.
            for (src, 0..) |v, i| row_buf[i] = @intCast(v & 0xFF);
        }
        try encoder.writeRow(row_buf);
    }
    try encoder.finish();
}

/// Serializes a PixelBuffer as an in-memory PNG (test/CLI convenience).
pub fn writeToBytes(
    allocator: Allocator,
    pb: *const PixelBuffer,
    color: OutputColor,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try write(allocator, &out.writer, pb, color);
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// PNG <-> JXL color-metadata mapping
// ---------------------------------------------------------------------------

const kTol = 0.0005; // snapping tolerance for enum coordinates

fn cieClose(a: f64, b: f64) bool {
    return @abs(a - b) <= kTol;
}

/// Standard cHRM coordinates of the JXL enum spaces (values as published
/// for each standard; JXL serializes the enums, PNG the coordinates).
const srgb_primaries = .{ .r = .{ .x = 0.640, .y = 0.330 }, .g = .{ .x = 0.300, .y = 0.600 }, .b = .{ .x = 0.150, .y = 0.060 } };
const bt2100_primaries = .{ .r = .{ .x = 0.708, .y = 0.292 }, .g = .{ .x = 0.170, .y = 0.797 }, .b = .{ .x = 0.131, .y = 0.046 } };
const p3_primaries = .{ .r = .{ .x = 0.680, .y = 0.320 }, .g = .{ .x = 0.265, .y = 0.690 }, .b = .{ .x = 0.150, .y = 0.060 } };

/// Maps a source PNG's non-ICC color metadata (sRGB chunk, cHRM/gAMA)
/// onto the JXL ColorEncoding the codestream should declare. Returns
/// null for "default sRGB" — and for anything not representable; callers
/// then keep the default and warn.
/// ICC profiles and cICP are NOT handled here: they follow PNG priority
/// order (cICP > iCCP > sRGB > cHRM/gAMA) in the caller — see
/// `jxlFromCicp` for the cICP leg and `EncodeOptions.icc` for the ICC
/// leg.
pub fn jxlColorEncoding(gray: bool, color: SourceColor) ?ColorEncoding {
    if (color.srgb_intent) |intent| {
        var ce = if (gray) ColorEncoding.graySrgb() else ColorEncoding.srgb();
        ce.rendering_intent = jxlIntentFromPng(intent);
        return ce;
    }
    if (color.gamma != null or color.chromaticities != null) {
        return jxlFromGammaChrm(gray, color.gamma, color.chromaticities);
    }
    return null;
}

fn jxlIntentFromPng(intent: png.color.RenderingIntent) color_mod.RenderingIntent {
    return switch (intent) {
        .perceptual => .perceptual,
        .relative_colorimetric => .relative,
        .saturation => .saturation,
        .absolute_colorimetric => .absolute,
    };
}

fn pngIntentFromJxl(intent: color_mod.RenderingIntent) png.color.RenderingIntent {
    return switch (intent) {
        .perceptual => .perceptual,
        .relative => .relative_colorimetric,
        .saturation => .saturation,
        .absolute => .absolute_colorimetric,
    };
}

/// Maps a PNG cICP declaration onto the JXL ColorEncoding enums
/// (primaries {srgb, bt2100, p3(-D65 / DCI)}, transfers {srgb, linear,
/// bt709, pq, hlg}). Returns null for anything not representable — the
/// caller then falls through to iCCP (PNG priority order) or the sRGB
/// default with a warning.
pub fn jxlFromCicp(gray: bool, value: png.color.Cicp) ?ColorEncoding {
    // PNG image data itself is RGB/gray; a nonzero matrix cannot be
    // honored and limited-range is pathological.
    if (value.matrix_coefficients != 0) return null;
    if (!value.full_range) return null;

    var ce = if (gray) ColorEncoding.graySrgb() else ColorEncoding.srgb();
    switch (value.color_primaries) {
        1 => {
            ce.primaries = .srgb;
            ce.white_point = .d65;
        },
        9 => {
            ce.primaries = .bt2100;
            ce.white_point = .d65;
        },
        11 => {
            ce.primaries = .p3;
            ce.white_point = .dci;
        },
        12 => {
            ce.primaries = .p3;
            ce.white_point = .d65;
        },
        else => return null,
    }
    switch (value.transfer_characteristics) {
        13 => ce.tf.transfer_function = .srgb,
        8 => ce.tf.transfer_function = .linear,
        1 => ce.tf.transfer_function = .bt709,
        16 => ce.tf.transfer_function = .pq,
        18 => ce.tf.transfer_function = .hlg,
        else => return null,
    }
    return ce;
}

fn jxlFromGammaChrm(
    gray: bool,
    gamma: ?f64,
    chrm: ?png.color.Chromaticities,
) ?ColorEncoding {
    var ce = if (gray) ColorEncoding.graySrgb() else ColorEncoding.srgb();

    if (chrm) |c| {
        // White point: snap to the enum spaces, else custom coordinates.
        if (cieClose(c.white.x, 0.3127) and cieClose(c.white.y, 0.3290)) {
            ce.white_point = .d65;
        } else if (cieClose(c.white.x, 1.0 / 3.0) and cieClose(c.white.y, 1.0 / 3.0)) {
            ce.white_point = .e;
        } else if (cieClose(c.white.x, 0.314) and cieClose(c.white.y, 0.351)) {
            ce.white_point = .dci;
        } else {
            ce.white_point = .custom;
            ce.custom_white = .{
                .x = @intFromFloat(@round(c.white.x * 1.0e6)),
                .y = @intFromFloat(@round(c.white.y * 1.0e6)),
            };
        }
        if (!gray) {
            // Primaries: snap, else custom coordinates.
            const s = srgb_primaries;
            const b = bt2100_primaries;
            const p = p3_primaries;
            if (cieClose(c.red.x, s.r.x) and cieClose(c.red.y, s.r.y) and
                cieClose(c.green.x, s.g.x) and cieClose(c.green.y, s.g.y) and
                cieClose(c.blue.x, s.b.x) and cieClose(c.blue.y, s.b.y))
            {
                ce.primaries = .srgb;
            } else if (cieClose(c.red.x, b.r.x) and cieClose(c.red.y, b.r.y) and
                cieClose(c.green.x, b.g.x) and cieClose(c.green.y, b.g.y) and
                cieClose(c.blue.x, b.b.x) and cieClose(c.blue.y, b.b.y))
            {
                ce.primaries = .bt2100;
            } else if (cieClose(c.red.x, p.r.x) and cieClose(c.red.y, p.r.y) and
                cieClose(c.green.x, p.g.x) and cieClose(c.green.y, p.g.y) and
                cieClose(c.blue.x, p.b.x) and cieClose(c.blue.y, p.b.y))
            {
                ce.primaries = .p3;
            } else {
                ce.primaries = .custom;
                ce.custom_red = .{
                    .x = @intFromFloat(@round(c.red.x * 1.0e6)),
                    .y = @intFromFloat(@round(c.red.y * 1.0e6)),
                };
                ce.custom_green = .{
                    .x = @intFromFloat(@round(c.green.x * 1.0e6)),
                    .y = @intFromFloat(@round(c.green.y * 1.0e6)),
                };
                ce.custom_blue = .{
                    .x = @intFromFloat(@round(c.blue.x * 1.0e6)),
                    .y = @intFromFloat(@round(c.blue.y * 1.0e6)),
                };
            }
        }
    }

    // Transfer: exact gamma, defaulting to sRGB when gAMA is absent
    // (the modern PNG recommendation for untagged halves).
    if (gamma) |g| {
        // JXL serializes gamma * 1e7 in [1, 1e7]; PNG gAMA below 1e-4 or
        // above 1.0 is not representable.
        const scaled = @round(g * 1.0e7);
        if (!(scaled >= 1.0) or scaled > 1.0e7) return null;
        ce.tf.have_gamma = true;
        ce.tf.gamma = @intFromFloat(scaled);
    }
    return ce;
}

/// The encode-side color plan for one source PNG, following PNG priority
/// order (cICP > iCCP > sRGB > cHRM/gAMA): a JXL ColorEncoding override,
/// or an ICC profile to embed via `EncodeOptions.icc` — or nothing when
/// the PNG is untagged (the codestream default, sRGB, applies).
pub const JxlColorPlan = struct {
    /// Override for `EncodeOptions.color_encoding` (null = default sRGB).
    encoding: ?ColorEncoding = null,
    /// Profile bytes for `EncodeOptions.icc` (borrowed from the source;
    /// empty = none).
    icc: []const u8 = &.{},
    /// True when the source carried color metadata this plan could not
    /// represent (unsupported cICP combo, out-of-range gamma, ...) —
    /// callers should warn that the pixels will be treated as sRGB.
    dropped: bool = false,
};

pub fn jxlColorPlan(gray: bool, color: SourceColor) JxlColorPlan {
    if (color.cicp) |value| {
        if (jxlFromCicp(gray, value)) |ce| return .{ .encoding = ce };
    }
    if (color.icc) |profile| return .{ .icc = profile };
    if (jxlColorEncoding(gray, color)) |ce| return .{ .encoding = ce };
    return .{ .dropped = color.cicp != null or color.srgb_intent != null or
        color.gamma != null or color.chromaticities != null };
}

/// Maps a decoded JXL ColorEncoding (plus the codestream's raw ICC bytes
/// when present) onto the best PNG color declaration. ICC profiles that
/// zig-png cannot serialize (LUT/A2B pipelines) fall back to the enum
/// declaration, exactly like libjxl writing to PNG.
pub fn pngColorFromJxl(
    ce: *const ColorEncoding,
    icc_bytes: ?[]const u8,
) OutputColor {
    if (ce.want_icc) {
        if (icc_bytes) |profile| {
            if (iccSupported(profile)) {
                return .{ .icc = .{ .profile = profile } };
            }
        }
        // Unusable/unavailable ICC: the direct fields still hold the
        // SetICCRaw placeholder (color space only) — fall through to the
        // enum mapping below (want_icc files have default fields).
    }

    // sRGB-family color spaces (rgb or gray, D65, sRGB primaries, sRGB
    // transfer — with any rendering intent) declare the sRGB chunk, the
    // most widely understood tag; cICP serves the non-sRGB enum spaces.
    const fields_srgb_like = !ce.want_icc and
        (ce.color_space == .rgb or ce.color_space == .gray) and
        ce.white_point == .d65 and
        ce.primaries == .srgb and
        ce.tf.isDefault();
    if (ce.isAllDefault() or fields_srgb_like) {
        return .{ .srgb = pngIntentFromJxl(ce.rendering_intent) };
    }

    // cICP-able combos: D65-primaried RGB spaces with an H.273 transfer.
    if (ce.color_space == .rgb and ce.white_point == .d65) {
        const primaries: u8 = switch (ce.primaries) {
            .srgb => 1,
            .bt2100 => 9,
            .p3 => 12,
            .custom => 0,
        };
        if (primaries != 0) {
            const transfer: ?u8 = if (ce.tf.have_gamma) null else switch (ce.tf.transfer_function) {
                .srgb => 13,
                .linear => 8,
                .bt709 => 1,
                .pq => 16,
                .hlg => 18,
                else => null,
            };
            if (transfer) |t| {
                return .{ .cicp = .{
                    .color_primaries = primaries,
                    .transfer_characteristics = t,
                    .matrix_coefficients = 0,
                    .full_range = true,
                } };
            }
        }
    }

    // gAMA (+ cHRM) best-effort: exact for gamma/linear/sRGB transfers.
    var out: png.color.Encoding.GammaChromaticities = .{ .gamma = 0 };
    var have_gamma = false;
    var have_chrm = false;
    if (pngChromaticities(ce)) |chrm| {
        out.chromaticities = chrm;
        have_chrm = true;
    }
    if (ce.tf.have_gamma) {
        const g = @as(f64, @floatFromInt(ce.tf.gamma)) / 1.0e7;
        const scaled = @round(g * 1.0e5);
        if (scaled >= 1.0 and scaled <= @as(f64, @floatFromInt(std.math.maxInt(u32)))) {
            out.gamma = g;
            have_gamma = true;
        }
    } else if (ce.tf.transfer_function == .linear) {
        out.gamma = 1.0;
        have_gamma = true;
    } else if (ce.tf.transfer_function == .srgb) {
        // The standard png_set_sRGB_gAMA_and_cHRM approximation.
        out.gamma = 0.45455;
        have_gamma = true;
    }
    if (!have_gamma and !have_chrm) return .none;
    return .{ .gamma_chromaticities = out };
}

/// Builds PNG cHRM coordinates (white point + primaries) for the
/// enum/custom JXL fields.
fn pngChromaticities(ce: *const ColorEncoding) ?png.color.Chromaticities {
    var out: png.color.Chromaticities = .{
        .white = .{ .x = 0.3127, .y = 0.3290 },
        .red = .{ .x = 0.640, .y = 0.330 },
        .green = .{ .x = 0.300, .y = 0.600 },
        .blue = .{ .x = 0.150, .y = 0.060 },
    };
    switch (ce.white_point) {
        .d65 => {},
        .e => out.white = .{ .x = 1.0 / 3.0, .y = 1.0 / 3.0 },
        .dci => out.white = .{ .x = 0.314, .y = 0.351 },
        .custom => {
            const w = ce.custom_white;
            if (w.x == 0 and w.y == 0) return null;
            out.white = .{
                .x = @as(f64, @floatFromInt(w.x)) / 1.0e6,
                .y = @as(f64, @floatFromInt(w.y)) / 1.0e6,
            };
        },
    }
    if (ce.color_space == .rgb or ce.color_space == .unknown) {
        switch (ce.primaries) {
            .srgb => {},
            .bt2100 => {
                out.red = .{ .x = 0.708, .y = 0.292 };
                out.green = .{ .x = 0.170, .y = 0.797 };
                out.blue = .{ .x = 0.131, .y = 0.046 };
            },
            .p3 => {
                out.red = .{ .x = 0.680, .y = 0.320 };
                out.green = .{ .x = 0.265, .y = 0.690 };
                out.blue = .{ .x = 0.150, .y = 0.060 };
            },
            .custom => {
                const r = ce.custom_red;
                const g = ce.custom_green;
                const b = ce.custom_blue;
                if ((r.x == 0 and r.y == 0) or
                    (g.x == 0 and g.y == 0) or
                    (b.x == 0 and b.y == 0)) return null;
                out.red = .{
                    .x = @as(f64, @floatFromInt(r.x)) / 1.0e6,
                    .y = @as(f64, @floatFromInt(r.y)) / 1.0e6,
                };
                out.green = .{
                    .x = @as(f64, @floatFromInt(g.x)) / 1.0e6,
                    .y = @as(f64, @floatFromInt(g.y)) / 1.0e6,
                };
                out.blue = .{
                    .x = @as(f64, @floatFromInt(b.x)) / 1.0e6,
                    .y = @as(f64, @floatFromInt(b.y)) / 1.0e6,
                };
            },
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectPixelEq(a: *const PixelBuffer, b: *const PixelBuffer) !void {
    try std.testing.expectEqual(a.xsize, b.xsize);
    try std.testing.expectEqual(a.ysize, b.ysize);
    try std.testing.expectEqual(a.layout, b.layout);
    try std.testing.expectEqual(a.has_alpha, b.has_alpha);
    try std.testing.expectEqual(a.bitdepth, b.bitdepth);
    try std.testing.expectEqualSlices(u16, a.data, b.data);
}

test "png gray/rgb/rgba 8/16-bit write-read roundtrips" {
    const alloc = std.testing.allocator;
    inline for (.{
        .{ pixel_mod.Layout.gray, false, 8 },
        .{ pixel_mod.Layout.gray, false, 16 },
        .{ pixel_mod.Layout.gray, true, 8 },
        .{ pixel_mod.Layout.gray, true, 16 },
        .{ pixel_mod.Layout.rgb, false, 8 },
        .{ pixel_mod.Layout.rgb, false, 16 },
        .{ pixel_mod.Layout.rgb, true, 8 },
        .{ pixel_mod.Layout.rgb, true, 16 },
    }) |case| {
        var pb = try PixelBuffer.create(alloc, 37, 9, case[0], case[1], case[2]);
        defer pb.deinit();
        const max = pb.maxValue();
        for (pb.data, 0..) |*v, i| v.* = @intCast((i * 35831) % (@as(usize, max) + 1));
        const bytes = try writeToBytes(alloc, &pb, .none);
        defer alloc.free(bytes);
        var input: std.Io.Reader = .fixed(bytes);
        var src = try read(alloc, &input);
        defer {
            src.deinit();
            if (src.color.icc) |b| alloc.free(b);
        }
        try expectPixelEq(&pb, &src.pixels);
    }
}

test "png indexed input expands through the palette" {
    const alloc = std.testing.allocator;
    const info: png.ImageInfo = .{
        .width = 4,
        .height = 2,
        .bit_depth = 2,
        .color_type = .indexed,
    };
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    const palette = [_]png.Rgba8{
        .{ .r = 255, .g = 0, .b = 0, .a = 255 },
        .{ .r = 0, .g = 255, .b = 0, .a = 128 },
        .{ .r = 0, .g = 0, .b = 255, .a = 0 },
        .{ .r = 9, .g = 10, .b = 11, .a = 255 },
    };
    var encoder: png.Encoder = undefined;
    try encoder.init(alloc, &output.writer, info, .{ .palette = &palette }, .{});
    defer encoder.deinit();
    try encoder.writeRow(&.{0b00_01_10_11});
    try encoder.writeRow(&.{0b11_10_01_00});
    try encoder.finish();

    var input: std.Io.Reader = .fixed(output.written());
    var src = try read(alloc, &input);
    defer {
        src.deinit();
        if (src.color.icc) |b| alloc.free(b);
    }
    try std.testing.expect(src.pixels.layout == .rgb);
    try std.testing.expect(src.pixels.has_alpha);
    try std.testing.expect(src.pixels.bitdepth == 8);
    const pb = &src.pixels;
    try std.testing.expectEqual(@as(u16, 255), pb.at(0, 0, 0));
    try std.testing.expectEqual(@as(u16, 0), pb.at(0, 0, 2));
    try std.testing.expectEqual(@as(u16, 128), pb.at(1, 0, 3));
    try std.testing.expectEqual(@as(u16, 0), pb.at(2, 0, 3));
    try std.testing.expectEqual(@as(u16, 9), pb.at(3, 0, 0));
    try std.testing.expectEqual(@as(u16, 9), pb.at(0, 1, 0));
    try std.testing.expectEqual(@as(u16, 10), pb.at(0, 1, 1));
    try std.testing.expectEqual(@as(u16, 11), pb.at(0, 1, 2));
    try std.testing.expectEqual(@as(u16, 255), pb.at(1, 1, 2));
}

test "png tRNS becomes a binary alpha channel" {
    const alloc = std.testing.allocator;
    // Grayscale + tRNS.
    {
        const info: png.ImageInfo = .{ .width = 3, .height = 1, .bit_depth = 8, .color_type = .grayscale };
        var output: std.Io.Writer.Allocating = .init(alloc);
        defer output.deinit();
        var encoder: png.Encoder = undefined;
        try encoder.init(alloc, &output.writer, info, .{
            .transparency = .{ .grayscale = 7 },
        }, .{});
        defer encoder.deinit();
        try encoder.writeRow(&.{ 7, 100, 255 });
        try encoder.finish();

        var input: std.Io.Reader = .fixed(output.written());
        var src = try read(alloc, &input);
        defer src.deinit();
        try std.testing.expect(src.pixels.layout == .gray);
        try std.testing.expect(src.pixels.has_alpha);
        try std.testing.expectEqual(@as(u16, 0), src.pixels.at(0, 0, 1));
        try std.testing.expectEqual(@as(u16, 255), src.pixels.at(1, 0, 1));
    }
    // 16-bit truecolor + tRNS: the transparent color matches at full
    // 16-bit precision.
    {
        const info: png.ImageInfo = .{ .width = 2, .height = 1, .bit_depth = 16, .color_type = .truecolor };
        var output: std.Io.Writer.Allocating = .init(alloc);
        defer output.deinit();
        var encoder: png.Encoder = undefined;
        try encoder.init(alloc, &output.writer, info, .{
            .transparency = .{ .truecolor = .{ .r = 0x1234, .g = 0x5678, .b = 0x9abc } },
        }, .{});
        defer encoder.deinit();
        try encoder.writeRow(&.{
            0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc,
            0x12, 0x34, 0x56, 0x79, 0x9a, 0xbc, // differs in one LSB
        });
        try encoder.finish();

        var input: std.Io.Reader = .fixed(output.written());
        var src = try read(alloc, &input);
        defer src.deinit();
        try std.testing.expect(src.pixels.has_alpha);
        try std.testing.expect(src.pixels.bitdepth == 16);
        try std.testing.expectEqual(@as(u16, 0), src.pixels.at(0, 0, 3));
        try std.testing.expectEqual(@as(u16, 0x1234), src.pixels.at(0, 0, 0));
        try std.testing.expectEqual(@as(u16, 65535), src.pixels.at(1, 0, 3));
    }
}

test "png Adam7 input scatters into the full image" {
    const alloc = std.testing.allocator;
    const size: u32 = 9; // deliberately not a multiple of 8
    const info: png.ImageInfo = .{
        .width = size,
        .height = size,
        .bit_depth = 8,
        .color_type = .truecolor,
        .interlace = .adam7,
    };
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    var encoder: png.Encoder = undefined;
    try encoder.init(alloc, &output.writer, info, .{}, .{});
    defer encoder.deinit();
    var row: [size * 3]u8 = undefined;
    while (try encoder.expectedRow()) |expected| {
        for (0..expected.pixels) |i| {
            const x = expected.x_start + i * expected.x_step;
            row[i * 3] = @intCast((expected.y * 7 + x * 3) % 256);
            row[i * 3 + 1] = @intCast((expected.y * 11 + x * 5) % 256);
            row[i * 3 + 2] = @intCast((expected.y * 13 + x) % 256);
        }
        try encoder.writeRow(row[0..expected.bytes]);
    }
    try encoder.finish();

    var input: std.Io.Reader = .fixed(output.written());
    var src = try read(alloc, &input);
    defer src.deinit();
    var y: u32 = 0;
    while (y < size) : (y += 1) {
        var x: u32 = 0;
        while (x < size) : (x += 1) {
            try std.testing.expectEqual(@as(u16, @intCast((y * 7 + x * 3) % 256)), src.pixels.at(x, y, 0));
            try std.testing.expectEqual(@as(u16, @intCast((y * 11 + x * 5) % 256)), src.pixels.at(x, y, 1));
            try std.testing.expectEqual(@as(u16, @intCast((y * 13 + x) % 256)), src.pixels.at(x, y, 2));
        }
    }
}

test "png sub-8-bit gray scales to 8-bit" {
    const alloc = std.testing.allocator;
    const info: png.ImageInfo = .{ .width = 4, .height = 1, .bit_depth = 2, .color_type = .grayscale };
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    var encoder: png.Encoder = undefined;
    try encoder.init(alloc, &output.writer, info, .{}, .{});
    defer encoder.deinit();
    try encoder.writeRow(&.{0b00_01_10_11});
    try encoder.finish();

    var input: std.Io.Reader = .fixed(output.written());
    var src = try read(alloc, &input);
    defer src.deinit();
    try std.testing.expectEqual(@as(u16, 0), src.pixels.at(0, 0, 0));
    try std.testing.expectEqual(@as(u16, 85), src.pixels.at(1, 0, 0));
    try std.testing.expectEqual(@as(u16, 170), src.pixels.at(2, 0, 0));
    try std.testing.expectEqual(@as(u16, 255), src.pixels.at(3, 0, 0));
}

test "png color metadata: sRGB chunk, gamma/chromaticities, cICP" {
    const alloc = std.testing.allocator;
    // sRGB chunk roundtrip through the JXL mapping.
    {
        var pb = try PixelBuffer.create(alloc, 2, 2, .rgb, false, 8);
        defer pb.deinit();
        const bytes = try writeToBytes(alloc, &pb, .{ .srgb = .perceptual });
        defer alloc.free(bytes);
        var input: std.Io.Reader = .fixed(bytes);
        var src = try read(alloc, &input);
        defer src.deinit();
        try std.testing.expect(src.color.srgb_intent == .perceptual);
        const ce = jxlColorEncoding(false, src.color);
        try std.testing.expect(ce != null);
        // srgb() defaults + the preserved intent (not all_default anymore).
        try std.testing.expect(!ce.?.isAllDefault());
        try std.testing.expect(ce.?.rendering_intent == .perceptual);
    }
    // gAMA 0.5 + custom primaries map to the JXL custom fields.
    {
        var pb = try PixelBuffer.create(alloc, 2, 2, .rgb, false, 8);
        defer pb.deinit();
        const bytes = try writeToBytes(alloc, &pb, .{ .gamma_chromaticities = .{
            .gamma = 0.5,
            .chromaticities = .{
                .white = .{ .x = 0.313, .y = 0.329 },
                .red = .{ .x = 0.700, .y = 0.292 },
                .green = .{ .x = 0.200, .y = 0.710 },
                .blue = .{ .x = 0.140, .y = 0.060 },
            },
        } });
        defer alloc.free(bytes);
        var input: std.Io.Reader = .fixed(bytes);
        var src = try read(alloc, &input);
        defer src.deinit();
        try std.testing.expect(src.color.gamma != null);
        const ce = jxlColorEncoding(false, src.color).?;
        try std.testing.expect(ce.tf.have_gamma);
        try std.testing.expectEqual(@as(u32, 5000000), ce.tf.gamma);
        // The primaries are far from every enum space -> custom coordinates.
        try std.testing.expect(ce.primaries == .custom);
        try std.testing.expectEqual(@as(i32, 700000), ce.custom_red.x);
        try std.testing.expectEqual(@as(i32, 710000), ce.custom_green.y);
        // And back out: cHRM + gAMA with the same values.
        const out = pngColorFromJxl(&ce, null);
        try std.testing.expect(out == .gamma_chromaticities);
        const gc = out.gamma_chromaticities;
        try std.testing.expect(gc.chromaticities != null);
        try std.testing.expect(cieClose(gc.chromaticities.?.red.x, 0.700));
        try std.testing.expectEqual(@as(f64, 0.5), gc.gamma);
    }
    // cICP P3-D65 + sRGB transfer maps to the JXL enums, and back.
    {
        var pb = try PixelBuffer.create(alloc, 2, 2, .rgb, false, 8);
        defer pb.deinit();
        const bytes = try writeToBytes(alloc, &pb, .{ .cicp = .{
            .color_primaries = 12,
            .transfer_characteristics = 13,
            .matrix_coefficients = 0,
            .full_range = true,
        } });
        defer alloc.free(bytes);
        var input: std.Io.Reader = .fixed(bytes);
        var src = try read(alloc, &input);
        defer src.deinit();
        try std.testing.expect(src.color.cicp != null);
        const ce = jxlFromCicp(false, src.color.cicp.?).?;
        try std.testing.expectEqual(color_mod.Primaries.p3, ce.primaries);
        try std.testing.expectEqual(color_mod.WhitePoint.d65, ce.white_point);
        try std.testing.expectEqual(color_mod.TransferFunction.srgb, ce.tf.transfer_function);
        const out = pngColorFromJxl(&ce, null);
        try std.testing.expect(out == .cicp);
        try std.testing.expectEqual(@as(u8, 12), out.cicp.color_primaries);
        try std.testing.expectEqual(@as(u8, 13), out.cicp.transfer_characteristics);
    }
    // JXL enum -> PNG cHRM for a space cICP cannot express (E white).
    {
        var ce = ColorEncoding.srgb();
        ce.white_point = .e;
        ce.tf.transfer_function = .linear;
        const out = pngColorFromJxl(&ce, null);
        try std.testing.expect(out == .gamma_chromaticities);
        const gc = out.gamma_chromaticities;
        try std.testing.expect(gc.chromaticities != null);
        try std.testing.expectEqual(@as(f64, 1.0), gc.gamma);
        try std.testing.expect(cieClose(gc.chromaticities.?.white.x, 1.0 / 3.0));
        try std.testing.expect(cieClose(gc.chromaticities.?.white.y, 1.0 / 3.0));
    }
}

test "png roundtrip keeps the sRGB intent from the source chunk" {
    const alloc = std.testing.allocator;
    var pb = try PixelBuffer.create(alloc, 3, 3, .gray, false, 8);
    defer pb.deinit();
    for (pb.data, 0..) |*v, i| v.* = @intCast(i);
    const bytes = try writeToBytes(alloc, &pb, .{ .srgb = .relative_colorimetric });
    defer alloc.free(bytes);
    var input: std.Io.Reader = .fixed(bytes);
    var src = try read(alloc, &input);
    defer src.deinit();
    try std.testing.expect(src.color.srgb_intent == .relative_colorimetric);
    const ce = jxlColorEncoding(true, src.color).?;
    try std.testing.expect(ce.color_space == .gray);
    try std.testing.expect(ce.rendering_intent == .relative);
    // And back out: gray-sRGB declares the sRGB chunk.
    const out = pngColorFromJxl(&ce, null);
    try std.testing.expect(out == .srgb);
    try std.testing.expect(out.srgb == .relative_colorimetric);
}
