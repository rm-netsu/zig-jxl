//! PNG <-> JXL lossless-path integration tests: pixel-exact roundtrips
//! through the full codec (png.read -> encode -> decode -> png.write) for
//! the geometry/depth/layout matrix, and color-metadata fidelity
//! (iCCP ICC passthrough, cICP enum mapping, cHRM/gAMA custom fields,
//! sRGB intent preservation).

const std = @import("std");
const bit_io = @import("bits").bit_io;
const color_mod = @import("headers").color;
const png = @import("png");

const pixel_mod = @import("codec/pixel.zig");
const encoder = @import("codec/encoder.zig");
const decoder = @import("codec/decoder.zig");
const pngio = @import("png.zig");

const Allocator = std.mem.Allocator;
const PixelBuffer = pixel_mod.PixelBuffer;
const BitWriter = bit_io.BitWriter;

fn expectPixelsEqual(a: *const PixelBuffer, b: *const PixelBuffer) !void {
    try std.testing.expectEqual(a.xsize, b.xsize);
    try std.testing.expectEqual(a.ysize, b.ysize);
    try std.testing.expectEqual(a.layout, b.layout);
    try std.testing.expectEqual(a.has_alpha, b.has_alpha);
    try std.testing.expectEqual(a.bitdepth, b.bitdepth);
    try std.testing.expectEqualSlices(u16, a.data, b.data);
}

fn fillPattern(pb: *PixelBuffer) void {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const max: u32 = @as(u32, 1) << @intCast(pb.bitdepth);
    for (pb.data) |*v| v.* = @intCast(prng.random().uintLessThan(u32, max));
}

/// PNG -> JXL -> PNG with the encode-side color plan applied from the
/// source PNG, verifying pixels (both legs) plus the color metadata.
fn pngJxlPngRoundtrip(
    alloc: Allocator,
    pb: *const PixelBuffer,
    color: pngio.OutputColor,
    opts: encoder.EncodeOptions,
) !void {
    const bytes = try pngio.writeToBytes(alloc, pb, color);
    defer alloc.free(bytes);

    var input: std.Io.Reader = .fixed(bytes);
    var src = try pngio.read(alloc, &input);
    defer {
        if (src.color.icc) |b| alloc.free(b);
        src.deinit();
    }
    try expectPixelsEqual(pb, &src.pixels);

    const plan = pngio.jxlColorPlan(pb.layout == .gray, src.color);
    var enc_opts = opts;
    enc_opts.icc = plan.icc;
    enc_opts.color_encoding = plan.encoding;

    var w = BitWriter.init(alloc);
    defer w.deinit();
    try encoder.encode(alloc, &src.pixels, enc_opts, &w);
    w.zeroPadToByte();
    const cs = try w.takeBytes();
    defer alloc.free(cs);

    var icc_out: ?[]u8 = null;
    defer if (icc_out) |b| alloc.free(b);
    var ce_out: color_mod.ColorEncoding = .{};
    var img = try decoder.decode(alloc, cs, .{
        .icc_out = &icc_out,
        .color_out = &ce_out,
    });
    defer img.deinit();

    switch (img) {
        .int => |*pb2| try expectPixelsEqual(pb, pb2),
        .float => return error.UnexpectedFloat,
    }

    // The decoded metadata must reflect the plan.
    if (plan.icc.len > 0) {
        try std.testing.expect(ce_out.want_icc);
        try std.testing.expect(icc_out != null);
        try std.testing.expectEqualSlices(u8, plan.icc, icc_out.?);
    }
    if (plan.encoding) |*ce| {
        try std.testing.expect(!ce_out.want_icc);
        try std.testing.expectEqual(ce.primaries, ce_out.primaries);
        try std.testing.expectEqual(ce.white_point, ce_out.white_point);
        try std.testing.expectEqual(ce.tf.have_gamma, ce_out.tf.have_gamma);
        try std.testing.expectEqual(ce.tf.gamma, ce_out.tf.gamma);
        try std.testing.expectEqual(ce.tf.transfer_function, ce_out.tf.transfer_function);
        try std.testing.expectEqual(ce.rendering_intent, ce_out.rendering_intent);
        try std.testing.expectEqual(ce.color_space, ce_out.color_space);
    }

    // And back out to PNG: pixels again + the metadata survives.
    const out_color = pngio.pngColorFromJxl(&ce_out, icc_out);
    const bytes2 = try pngio.writeToBytes(
        alloc,
        &img.int,
        out_color,
    );
    defer alloc.free(bytes2);
    var input2: std.Io.Reader = .fixed(bytes2);
    var src2 = try pngio.read(alloc, &input2);
    defer {
        if (src2.color.icc) |b| alloc.free(b);
        src2.deinit();
    }
    try expectPixelsEqual(pb, &src2.pixels);

    // Metadata parity after the full roundtrip.
    if (plan.icc.len > 0) {
        try std.testing.expect(src2.color.icc != null);
        try std.testing.expectEqualSlices(u8, plan.icc, src2.color.icc.?);
    }
    switch (color) {
        .srgb => |intent| try std.testing.expect(src2.color.srgb_intent == intent),
        .cicp => |value| {
            try std.testing.expect(src2.color.cicp != null);
            try std.testing.expectEqual(value.color_primaries, src2.color.cicp.?.color_primaries);
            try std.testing.expectEqual(value.transfer_characteristics, src2.color.cicp.?.transfer_characteristics);
        },
        .gamma_chromaticities => |value| {
            try std.testing.expect(src2.color.gamma != null);
            try std.testing.expect(@abs(src2.color.gamma.? - value.gamma) < 1e-4);
            try std.testing.expect(src2.color.chromaticities != null);
            try std.testing.expect(@abs(src2.color.chromaticities.?.white.x - value.chromaticities.?.white.x) < 1e-4);
            try std.testing.expect(@abs(src2.color.chromaticities.?.red.x - value.chromaticities.?.red.x) < 1e-4);
        },
        else => {},
    }
}

test "png <-> jxl pixel roundtrips (layouts, depths, geometry)" {
    const alloc = std.testing.allocator;
    inline for (.{
        .{ pixel_mod.Layout.gray, false, 8, 61, 43 },
        .{ pixel_mod.Layout.gray, false, 16, 61, 43 },
        .{ pixel_mod.Layout.gray, true, 8, 61, 43 },
        .{ pixel_mod.Layout.gray, true, 16, 61, 43 },
        .{ pixel_mod.Layout.rgb, false, 8, 61, 43 },
        .{ pixel_mod.Layout.rgb, false, 16, 61, 43 },
        .{ pixel_mod.Layout.rgb, true, 8, 61, 43 },
        .{ pixel_mod.Layout.rgb, true, 16, 61, 43 },
        // Multi-group geometry (300x200 at the default 256 group shift,
        // 517x389 for odd edges).
        .{ pixel_mod.Layout.rgb, true, 8, 300, 200 },
        .{ pixel_mod.Layout.rgb, true, 16, 517, 389 },
        .{ pixel_mod.Layout.gray, false, 16, 517, 389 },
    }) |case| {
        var pb = try PixelBuffer.create(alloc, case[3], case[4], case[0], case[1], case[2]);
        defer pb.deinit();
        fillPattern(&pb);
        try pngJxlPngRoundtrip(alloc, &pb, .none, .{});
    }
}

test "png <-> jxl roundtrips with responsive/progressive/patches" {
    const alloc = std.testing.allocator;
    var pb = try PixelBuffer.create(alloc, 300, 200, .rgb, true, 8);
    defer pb.deinit();
    fillPattern(&pb);
    try pngJxlPngRoundtrip(alloc, &pb, .none, .{ .responsive = true });
    try pngJxlPngRoundtrip(alloc, &pb, .none, .{ .progressive = true });
    try pngJxlPngRoundtrip(alloc, &pb, .none, .{ .group_order = true });
    var pb16 = try PixelBuffer.create(alloc, 129, 131, .rgb, false, 16);
    defer pb16.deinit();
    fillPattern(&pb16);
    try pngJxlPngRoundtrip(alloc, &pb16, .none, .{ .effort = 8 });
}

test "png -> jxl roundtrip at effort 11 (kTectonicPlate attempts)" {
    const alloc = std.testing.allocator;
    // 8-bit RGBA noise and 16-bit RGB noise: the probe pair picks either
    // the LessPalette or the MorePalette attempt matrix (whichever side
    // wins on the input), the driver keeps the smallest codestream of
    // the ~22 attempts, and the winner must decode pixel-exactly like
    // any other effort. The attempts run at the glacier tier with the
    // reference-property knob set, so this also exercises reference
    // properties end to end (gather, split search, tree tokens, the
    // decoder's reference-channel property computation).
    var pb = try PixelBuffer.create(alloc, 48, 36, .rgb, true, 8);
    defer pb.deinit();
    fillPattern(&pb);
    var w = BitWriter.init(alloc);
    defer w.deinit();
    try encoder.encodeTectonic(alloc, &pb, .{}, &w);
    w.zeroPadToByte();
    const cs = try w.takeBytes();
    defer alloc.free(cs);
    var icc_out: ?[]u8 = null;
    defer if (icc_out) |b| alloc.free(b);
    var ce_out: color_mod.ColorEncoding = .{};
    var img = try decoder.decode(alloc, cs, .{
        .icc_out = &icc_out,
        .color_out = &ce_out,
    });
    defer img.deinit();
    try expectPixelsEqual(&pb, &img.int);

    var pb16 = try PixelBuffer.create(alloc, 40, 30, .rgb, false, 16);
    defer pb16.deinit();
    fillPattern(&pb16);
    var w16 = BitWriter.init(alloc);
    defer w16.deinit();
    try encoder.encodeTectonic(alloc, &pb16, .{}, &w16);
    w16.zeroPadToByte();
    const cs16 = try w16.takeBytes();
    defer alloc.free(cs16);
    var icc16: ?[]u8 = null;
    defer if (icc16) |b| alloc.free(b);
    var ce16: color_mod.ColorEncoding = .{};
    var img16 = try decoder.decode(alloc, cs16, .{
        .icc_out = &icc16,
        .color_out = &ce16,
    });
    defer img16.deinit();
    try expectPixelsEqual(&pb16, &img16.int);
}

// ---------------------------------------------------------------------------
// Synthetic matrix/TRC ICC profile (chroma + the JXL ICC codec accept it)
// ---------------------------------------------------------------------------

fn writeS15Fixed16(out: *std.ArrayList(u8), alloc: Allocator, value: f64) !void {
    const raw: u32 = @bitCast(@as(i32, @intFromFloat(@round(value * 65536.0))));
    var be: [4]u8 = undefined;
    std.mem.writeInt(u32, &be, raw, .big);
    try out.appendSlice(alloc, &be);
}

fn appendXyzTag(out: *std.ArrayList(u8), alloc: Allocator, x: f64, y: f64, z: f64) !void {
    try out.appendSlice(alloc, "XYZ ");
    try out.appendNTimes(alloc, 0, 4);
    try writeS15Fixed16(out, alloc, x);
    try writeS15Fixed16(out, alloc, y);
    try writeS15Fixed16(out, alloc, z);
}

fn appendGammaTrc(out: *std.ArrayList(u8), alloc: Allocator, gamma8: u16) !void {
    try out.appendSlice(alloc, "curv");
    try out.appendNTimes(alloc, 0, 4); // reserved
    var be: [4]u8 = undefined;
    std.mem.writeInt(u32, &be, 1, .big); // entry count at offset 8
    try out.appendSlice(alloc, &be);
    var g: [2]u8 = undefined;
    std.mem.writeInt(u16, &g, gamma8, .big);
    try out.appendSlice(alloc, &g);
}

/// A minimal valid ICC v2 matrix/TRC sRGB-ish profile: header, 7-tag table
/// (rXYZ gXYZ bXYZ wtpt rTRC gTRC bTRC), gamma-2.2 TRCs.
fn buildMatrixIcc(alloc: Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    // 128-byte header + 4-byte tag count.
    var header: [132]u8 = @splat(0);
    header[8] = 2; // version major (2.4)
    header[10] = 0x40;
    @memcpy(header[12..16], "mntr");
    @memcpy(header[16..20], "RGB ");
    @memcpy(header[20..24], "XYZ ");
    @memcpy(header[36..40], "acsp");
    // D50 illuminant at offset 68.
    std.mem.writeInt(u32, header[68..72], 0x0000F6D6, .big);
    std.mem.writeInt(u32, header[72..76], 0x00010000, .big);
    std.mem.writeInt(u32, header[76..80], 0x0000D32D, .big);
    std.mem.writeInt(u32, header[128..132], 7, .big); // tag count
    try out.appendSlice(alloc, &header);

    // Tag table: keyword, offset, length. Payloads start after the table.
    const payload_base: u32 = 132 + 7 * 12;
    const tag_lens = [_]u32{ 20, 20, 20, 20, 14, 14, 14 };
    const keywords = [_][]const u8{ "rXYZ", "gXYZ", "bXYZ", "wtpt", "rTRC", "gTRC", "bTRC" };
    var offset: u32 = payload_base;
    for (keywords, tag_lens) |kw, len| {
        try out.appendSlice(alloc, kw);
        var be: [4]u8 = undefined;
        std.mem.writeInt(u32, &be, offset, .big);
        try out.appendSlice(alloc, &be);
        std.mem.writeInt(u32, &be, len, .big);
        try out.appendSlice(alloc, &be);
        offset += len;
    }

    // sRGB D50-adapted matrix + media white + gamma-2.2 curves.
    try appendXyzTag(&out, alloc, 0.4360, 0.2225, 0.0139);
    try appendXyzTag(&out, alloc, 0.3851, 0.7168, 0.0971);
    try appendXyzTag(&out, alloc, 0.1431, 0.0606, 0.7141);
    try appendXyzTag(&out, alloc, 0.9642, 1.0000, 0.8249);
    try appendGammaTrc(&out, alloc, 563); // 2.19921875
    try appendGammaTrc(&out, alloc, 563);
    try appendGammaTrc(&out, alloc, 563);

    const bytes = try out.toOwnedSlice(alloc);
    std.mem.writeInt(u32, bytes[0..4], @intCast(bytes.len), .big);
    return bytes;
}

test "png iCCP profile passes through the jxl codestream byte-exactly" {
    const alloc = std.testing.allocator;
    const profile = try buildMatrixIcc(alloc);
    defer alloc.free(profile);
    try std.testing.expect(pngio.iccSupported(profile));

    var pb = try PixelBuffer.create(alloc, 37, 29, .rgb, false, 8);
    defer pb.deinit();
    fillPattern(&pb);

    var seen: encoder.EncodeOptions = .{};
    seen.icc = profile;
    try pngJxlPngRoundtrip(alloc, &pb, .{ .icc = .{
        .name = "ICC profile",
        .profile = profile,
    } }, .{});

    // The plan path (source PNG carrying iCCP) produces the same result.
    try pngJxlPngRoundtrip(alloc, &pb, .{ .icc = .{
        .name = "ICC profile",
        .profile = profile,
    } }, seen);
}

test "png cICP and cHRM/gAMA metadata survive the jxl roundtrip" {
    const alloc = std.testing.allocator;

    // P3-D65 + sRGB transfer through cICP.
    var pb = try PixelBuffer.create(alloc, 61, 43, .rgb, false, 8);
    defer pb.deinit();
    fillPattern(&pb);
    try pngJxlPngRoundtrip(alloc, &pb, .{ .cicp = .{
        .color_primaries = 12,
        .transfer_characteristics = 13,
        .matrix_coefficients = 0,
        .full_range = true,
    } }, .{});

    // BT.2100 PQ.
    try pngJxlPngRoundtrip(alloc, &pb, .{ .cicp = .{
        .color_primaries = 9,
        .transfer_characteristics = 16,
        .matrix_coefficients = 0,
        .full_range = true,
    } }, .{});

    // Custom gamma + custom primaries via gAMA/cHRM.
    try pngJxlPngRoundtrip(alloc, &pb, .{ .gamma_chromaticities = .{
        .gamma = 0.55,
        .chromaticities = .{
            .white = .{ .x = 0.310, .y = 0.330 },
            .red = .{ .x = 0.700, .y = 0.292 },
            .green = .{ .x = 0.200, .y = 0.710 },
            .blue = .{ .x = 0.140, .y = 0.060 },
        },
    } }, .{});

    // Gray + sRGB chunk with a non-default intent.
    var pg = try PixelBuffer.create(alloc, 61, 43, .gray, false, 8);
    defer pg.deinit();
    fillPattern(&pg);
    try pngJxlPngRoundtrip(alloc, &pg, .{ .srgb = .perceptual }, .{});
}
