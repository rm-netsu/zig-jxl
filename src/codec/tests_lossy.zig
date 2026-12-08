//! Lossy VarDCT (XYB patch subset) roundtrip and codestream-shape tests.

const std = @import("std");
const pixel_mod = @import("pixel.zig");
const encoder = @import("encoder.zig");
const decoder = @import("decoder.zig");
const bit_io = @import("../base/bit_io.zig");
const container_mod = @import("../header/container.zig");
const size_mod = @import("../header/size.zig");
const metadata_mod = @import("../header/metadata.zig");
const frame_mod = @import("../header/frame.zig");
const toc_mod = @import("../header/toc.zig");
const stream = @import("../modular/stream.zig");

const Allocator = std.mem.Allocator;
const PixelBuffer = pixel_mod.PixelBuffer;
const BitWriter = bit_io.BitWriter;

/// The classic patch corpus shape: uniform light page, repeated identical
/// "glyph" connected components (>= 20 pixels, quantized XYB peaks).
fn makeTextImage(allocator: Allocator, w: usize, h: usize) !PixelBuffer {
    var pb = try PixelBuffer.create(allocator, w, h, .rgb, false, 8);
    errdefer pb.deinit();
    for (pb.data) |*v| v.* = 200;
    const glyph = [_][]const u8{
        &.{ 1, 1, 1, 1, 1, 1 },
        &.{ 0, 0, 1, 1, 0, 0 },
        &.{ 0, 0, 1, 1, 0, 0 },
        &.{ 0, 0, 1, 1, 0, 0 },
        &.{ 0, 0, 1, 1, 0, 0 },
        &.{ 0, 0, 1, 1, 0, 0 },
        &.{ 0, 0, 1, 1, 0, 0 },
        &.{ 0, 0, 1, 1, 0, 0 },
    };
    var gy: usize = 1;
    while (gy * 16 + 8 < h) : (gy += 1) {
        var gx: usize = 1;
        while (gx * 24 + 6 < w) : (gx += 1) {
            for (glyph, 0..) |row, j| {
                for (row, 0..) |ink, i| {
                    if (ink == 0) continue;
                    const x = gx * 24 + i;
                    const y = gy * 16 + j;
                    pb.set(x, y, 0, 30);
                    pb.set(x, y, 1, 25);
                    pb.set(x, y, 2, 45);
                }
            }
        }
    }
    return pb;
}

fn encodeLossyBytes(allocator: Allocator, pb: *const PixelBuffer, distance: f32, patches: anytype) ![]u8 {
    var w = BitWriter.init(allocator);
    defer w.deinit();
    try encoder.encodeLossy(allocator, pb, .{
        .distance = distance,
        .patches = patches,
        .effort = 7,
    }, &w);
    w.zeroPadToByte();
    return w.takeBytes();
}

/// Walks the frame headers of a codestream and returns their types.
const FrameInfo = struct {
    frame_type: frame_mod.FrameType,
    encoding: frame_mod.FrameEncoding,
    flags: u64,
    save_as_reference: u32,
    color_transform: frame_mod.ColorTransform,
    dc_level: u32 = 0,
    num_passes: u32 = 1,
    shift: [4]u32 = .{ 0, 0, 0, 0 },
    num_downsample: u32 = 0,
    downsample: [4]u32 = .{ 1, 1, 1, 1 },
    last_pass: [4]u32 = .{ 0, 0, 0, 0 },
};

fn frameInfos(allocator: Allocator, bytes: []const u8) !std.ArrayList(FrameInfo) {
    var br = bit_io.BitReader.init(bytes);
    _ = br.readFixedBits(16);
    var sh: size_mod.SizeHeader = .{};
    try sh.read(&br);
    var metadata = metadata_mod.ImageMetadata.init(allocator);
    defer metadata.deinit();
    try metadata.read(&br);
    var ctd = metadata_mod.CustomTransformData{};
    try ctd.read(&br, metadata.xyb_encoded);
    if (metadata.color_encoding.want_icc) {
        const icc = try @import("../header/icc.zig").readICC(allocator, &br);
        allocator.free(icc);
    }
    try br.jumpToByteBoundary();

    var out: std.ArrayList(FrameInfo) = .empty;
    errdefer out.deinit(allocator);
    var done = false;
    while (!done) {
        var frame = frame_mod.FrameHeader.init(allocator);
        defer frame.deinit();
        try frame.read(&metadata, &br);
        try out.append(allocator, .{
            .frame_type = frame.frame_type,
            .encoding = frame.encoding,
            .flags = frame.flags,
            .save_as_reference = frame.save_as_reference,
            .color_transform = frame.color_transform,
            .dc_level = frame.dc_level,
            .num_passes = frame.passes.num_passes,
            .shift = frame.passes.shift,
            .num_downsample = frame.passes.num_downsample,
            .downsample = frame.passes.downsample,
            .last_pass = frame.passes.last_pass,
        });
        // A kDCFrame decodes at DivCeil(image, 8^dc_level) pixels — its
        // own TOC geometry (ToFrameDimensions).
        var fx = sh.xsizeOf();
        var fy = sh.ysizeOf();
        if (frame.frame_type == .dc_frame) {
            const total_shift: u6 = @intCast(3 * frame.dc_level);
            fx = @intCast(std.math.divCeil(usize, fx, @as(usize, 1) << total_shift) catch 1);
            fy = @intCast(std.math.divCeil(usize, fy, @as(usize, 1) << total_shift) catch 1);
        }
        const fd = stream.FrameDim.init(fx, fy, frame.group_size_shift, 1);
        const num_toc = toc_mod.numTocEntries(fd.num_groups, fd.num_dc_groups, frame.passes.num_passes);
        const toc_sizes = try toc_mod.readToc(allocator, num_toc, &br);
        defer allocator.free(toc_sizes);
        var total: usize = 0;
        for (toc_sizes) |s| total += s;
        _ = br.skipBits(total * 8);
        done = frame.is_last;
    }
    return out;
}

test "lossy roundtrip: gradient decodes with reasonable quality" {
    const alloc = std.testing.allocator;
    var pb = try PixelBuffer.create(alloc, 64, 48, .rgb, false, 8);
    defer pb.deinit();
    for (0..pb.ysize) |y| {
        for (0..pb.xsize) |x| {
            pb.set(x, y, 0, @intCast((x * 255) / 63));
            pb.set(x, y, 1, @intCast((y * 255) / 47));
            pb.set(x, y, 2, @intCast(((x + y) * 255) / 110));
        }
    }
    const bytes = try encodeLossyBytes(alloc, &pb, 1.0, @import("../patches/enc_patches.zig").PatchOverride.off);
    defer alloc.free(bytes);

    var got = try decoder.decode(alloc, bytes, .{});
    defer got.deinit();
    try std.testing.expect(got == .int);
    try std.testing.expectEqual(@as(usize, 64), got.int.xsize);
    try std.testing.expectEqual(@as(usize, 48), got.int.ysize);
    // Smooth gradient at d=1: mean abs error stays small.
    var sum: usize = 0;
    for (0..pb.ysize) |y| {
        for (0..pb.xsize) |x| {
            for (0..3) |c| {
                const a: usize = @intCast(pb.at(x, y, c));
                const b: usize = @intCast(got.int.at(x, y, c));
                sum += if (a > b) a - b else b - a;
            }
        }
    }
    const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(64 * 48 * 3));
    try std.testing.expect(mean < 4.0);
}

test "lossy patch roundtrip: glyph pixels survive nearly exactly" {
    const alloc = std.testing.allocator;
    var pb = try makeTextImage(alloc, 128, 96);
    defer pb.deinit();
    const bytes = try encodeLossyBytes(alloc, &pb, 1.0, @import("../patches/enc_patches.zig").PatchOverride.on);
    defer alloc.free(bytes);

    var got = try decoder.decode(alloc, bytes, .{});
    defer got.deinit();
    try std.testing.expect(got == .int);

    // The patch content rides in the reference frame quantized onto the
    // enc_factors grid (XYB steps ~1/273 at d=1), so glyph pixels come
    // back well within a few 8-bit steps of the original.
    var max_err: usize = 0;
    for (0..pb.ysize) |y| {
        for (0..pb.xsize) |x| {
            for (0..3) |c| {
                const a: usize = @intCast(pb.at(x, y, c));
                const b: usize = @intCast(got.int.at(x, y, c));
                const d = if (a > b) a - b else b - a;
                if (d > max_err) max_err = d;
            }
        }
    }
    try std.testing.expect(max_err <= 8);
}

test "lossy patches: codestream shape (XYB reference frame + kPatches VarDCT)" {
    const alloc = std.testing.allocator;
    var pb = try makeTextImage(alloc, 128, 96);
    defer pb.deinit();
    const bytes = try encodeLossyBytes(alloc, &pb, 1.0, @import("../patches/enc_patches.zig").PatchOverride.on);
    defer alloc.free(bytes);

    var infos = try frameInfos(alloc, bytes);
    defer infos.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), infos.items.len);
    // Frame 0: the patch reference (modular, XYB, slot 3).
    try std.testing.expectEqual(frame_mod.FrameType.reference_only, infos.items[0].frame_type);
    try std.testing.expectEqual(frame_mod.FrameEncoding.modular, infos.items[0].encoding);
    try std.testing.expectEqual(frame_mod.ColorTransform.xyb, infos.items[0].color_transform);
    try std.testing.expectEqual(@as(u32, 3), infos.items[0].save_as_reference);
    // Frame 1: the VarDCT main frame carrying kPatches.
    try std.testing.expectEqual(frame_mod.FrameType.regular, infos.items[1].frame_type);
    try std.testing.expectEqual(frame_mod.FrameEncoding.var_dct, infos.items[1].encoding);
    try std.testing.expectEqual(frame_mod.ColorTransform.xyb, infos.items[1].color_transform);
    try std.testing.expect(infos.items[1].flags & frame_mod.Flags.kPatches != 0);
    try std.testing.expect(infos.items[1].flags & frame_mod.Flags.kSkipAdaptiveDCSmoothing == 0);

    // ... and without patches the codestream is a single VarDCT frame.
    const bytes_np = try encodeLossyBytes(alloc, &pb, 1.0, @import("../patches/enc_patches.zig").PatchOverride.off);
    defer alloc.free(bytes_np);
    var infos_np = try frameInfos(alloc, bytes_np);
    defer infos_np.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), infos_np.items.len);
    try std.testing.expectEqual(frame_mod.FrameEncoding.var_dct, infos_np.items[0].encoding);
    try std.testing.expect(infos_np.items[0].flags & frame_mod.Flags.kPatches == 0);
}

test "lossy patches shrink text-like images" {
    const alloc = std.testing.allocator;
    var pb = try makeTextImage(alloc, 256, 192);
    defer pb.deinit();
    const with_patches = try encodeLossyBytes(alloc, &pb, 1.0, @import("../patches/enc_patches.zig").PatchOverride.on);
    defer alloc.free(with_patches);
    const without = try encodeLossyBytes(alloc, &pb, 1.0, @import("../patches/enc_patches.zig").PatchOverride.off);
    defer alloc.free(without);
    try std.testing.expect(with_patches.len * 3 < without.len);
}

test "lossy: gray and alpha inputs rejected" {
    const alloc = std.testing.allocator;
    var gray = try PixelBuffer.create(alloc, 32, 32, .gray, false, 8);
    defer gray.deinit();
    var w = BitWriter.init(alloc);
    defer w.deinit();
    const r1 = encoder.encodeLossy(alloc, &gray, .{ .distance = 1 }, &w);
    try std.testing.expectError(error.UnsupportedLossyInput, r1);

    var rgba = try PixelBuffer.create(alloc, 32, 32, .rgb, true, 8);
    defer rgba.deinit();
    const r2 = encoder.encodeLossy(alloc, &rgba, .{ .distance = 1 }, &w);
    try std.testing.expectError(error.UnsupportedLossyInput, r2);

    var rgb = try PixelBuffer.create(alloc, 32, 32, .rgb, false, 8);
    defer rgb.deinit();
    const r3 = encoder.encodeLossy(alloc, &rgb, .{ .distance = 0 }, &w);
    try std.testing.expectError(error.InvalidDistance, r3);
}

test "lossy: distance ladder monotonicity (smaller distance -> bigger file)" {
    const alloc = std.testing.allocator;
    var pb = try makeTextImage(alloc, 128, 96);
    defer pb.deinit();
    const b_half = try encodeLossyBytes(alloc, &pb, 0.5, @import("../patches/enc_patches.zig").PatchOverride.off);
    defer alloc.free(b_half);
    const b_one = try encodeLossyBytes(alloc, &pb, 1.0, @import("../patches/enc_patches.zig").PatchOverride.off);
    defer alloc.free(b_one);
    const b_three = try encodeLossyBytes(alloc, &pb, 3.0, @import("../patches/enc_patches.zig").PatchOverride.off);
    defer alloc.free(b_three);
    try std.testing.expect(b_half.len >= b_one.len);
    try std.testing.expect(b_one.len >= b_three.len);
}

test "lossy: linear float decode output" {
    const alloc = std.testing.allocator;
    var pb = try PixelBuffer.create(alloc, 40, 24, .rgb, false, 8);
    defer pb.deinit();
    for (pb.data) |*v| v.* = 128;
    const bytes = try encodeLossyBytes(alloc, &pb, 1.0, @import("../patches/enc_patches.zig").PatchOverride.off);
    defer alloc.free(bytes);
    var got = try decoder.decode(alloc, bytes, .{ .prefer_linear_float = true });
    defer got.deinit();
    try std.testing.expect(got == .float);
    try std.testing.expectEqual(@as(usize, 40), got.float.xsize);
    // A mid-gray constant decodes to a mid-gray linear constant.
    const v = got.float.at(10, 10, 1);
    try std.testing.expect(v > 0.1 and v < 0.4);
}

// ---------------------------------------------------------------------------
// The render-pipeline completion round: EPF, VarDCT upsampling, noise
// (see CHANGES.md round 12).
// ---------------------------------------------------------------------------

fn encodeLossyBytesOpts(
    allocator: Allocator,
    pb: *const PixelBuffer,
    opts: encoder.EncodeOptions,
) ![]u8 {
    var w = BitWriter.init(allocator);
    defer w.deinit();
    try encoder.encodeLossy(allocator, pb, opts, &w);
    w.zeroPadToByte();
    return w.takeBytes();
}

test "lossy EPF roundtrip: epf 1..3 decode and change pixels" {
    const alloc = std.testing.allocator;
    var pb = try PixelBuffer.create(alloc, 64, 48, .rgb, false, 8);
    defer pb.deinit();
    for (0..pb.ysize) |y| {
        for (0..pb.xsize) |x| {
            pb.set(x, y, 0, @intCast((x * 255) / 63));
            pb.set(x, y, 1, @intCast((y * 255) / 47));
            pb.set(x, y, 2, @intCast(((x + y) * 255) / 110));
        }
    }
    var decoded_bytes: [4][]u8 = undefined;
    var decoded: [4]decoder.DecodedImage = undefined;
    for (0..4) |i| {
        const epf: u32 = @intCast(i);
        decoded_bytes[i] = try encodeLossyBytesOpts(alloc, &pb, .{
            .distance = 1.0,
            .patches = .off,
            .effort = 7,
            .epf_iters = epf,
        });
        decoded[i] = try decoder.decode(alloc, decoded_bytes[i], .{});
    }
    defer for (&decoded) |*d| d.deinit();
    defer for (&decoded_bytes) |b| alloc.free(b);
    for (decoded[1..]) |*d| {
        try std.testing.expect(d.* == .int);
        try std.testing.expectEqual(@as(usize, 64), d.int.xsize);
    }
    // The loop filter actually changes decoded pixels between epf 0 and
    // epf 2 (the edge-preserving smoothing acts on the DCT output).
    var differs = false;
    for (0..64 * 48 * 3) |i| {
        if (decoded[0].int.data[i] != decoded[2].int.data[i]) differs = true;
    }
    try std.testing.expect(differs);
}

test "lossy EPF frame header: epf_iters rides the LoopFilter field" {
    const alloc = std.testing.allocator;
    var pb = try makeTextImage(alloc, 128, 96);
    defer pb.deinit();
    const bytes = try encodeLossyBytesOpts(alloc, &pb, .{
        .distance = 1.0,
        .patches = .off,
        .effort = 7,
        .epf_iters = 3,
    });
    defer alloc.free(bytes);
    var br = bit_io.BitReader.init(bytes);
    _ = br.readFixedBits(16);
    var sh: size_mod.SizeHeader = .{};
    try sh.read(&br);
    var metadata = metadata_mod.ImageMetadata.init(alloc);
    defer metadata.deinit();
    try metadata.read(&br);
    var ctd = metadata_mod.CustomTransformData{};
    try ctd.read(&br, metadata.xyb_encoded);
    try br.jumpToByteBoundary();
    var frame = frame_mod.FrameHeader.init(alloc);
    defer frame.deinit();
    try frame.read(&metadata, &br);
    try std.testing.expectEqual(frame_mod.FrameEncoding.var_dct, frame.encoding);
    try std.testing.expectEqual(@as(u32, 3), frame.loop_filter.epf_iters);
    try std.testing.expect(frame.loop_filter.gab);
}

test "lossy resampling roundtrip: coded at half size, full-size output" {
    const alloc = std.testing.allocator;
    var pb = try PixelBuffer.create(alloc, 99, 77, .rgb, false, 8);
    defer pb.deinit();
    for (0..pb.ysize) |y| {
        for (0..pb.xsize) |x| {
            pb.set(x, y, 0, @intCast((x * 255) / 98));
            pb.set(x, y, 1, @intCast((y * 255) / 76));
            pb.set(x, y, 2, @intCast(((x * 3 + y) % 256)));
        }
    }
    for ([_]u32{ 2, 4 }) |rs| {
        const bytes = try encodeLossyBytesOpts(alloc, &pb, .{
            .distance = 1.0,
            .patches = .off,
            .effort = 7,
            .resampling = rs,
        });
        defer alloc.free(bytes);
        var got = try decoder.decode(alloc, bytes, .{});
        defer got.deinit();
        try std.testing.expect(got == .int);
        try std.testing.expectEqual(@as(usize, 99), got.int.xsize);
        try std.testing.expectEqual(@as(usize, 77), got.int.ysize);
        // A smooth gradient at d=1 with 2x/4x resampling still comes
        // back recognizably (coarser than full-res but bounded).
        var sum: usize = 0;
        for (0..77) |y| {
            for (0..99) |x| {
                for (0..3) |c| {
                    const a: usize = @intCast(pb.at(x, y, c));
                    const b: usize = @intCast(got.int.at(x, y, c));
                    sum += if (a > b) a - b else b - a;
                }
            }
        }
        const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(99 * 77 * 3));
        try std.testing.expect(mean < 24.0);
    }
}

test "lossy photon noise roundtrip: kNoise flag and decodable grain" {
    const alloc = std.testing.allocator;
    var pb = try PixelBuffer.create(alloc, 64, 48, .rgb, false, 8);
    defer pb.deinit();
    for (pb.data) |*v| v.* = 110;
    const bytes = try encodeLossyBytesOpts(alloc, &pb, .{
        .distance = 1.0,
        .patches = .off,
        .effort = 7,
        .photon_noise_iso = 100,
    });
    defer alloc.free(bytes);
    var got = try decoder.decode(alloc, bytes, .{});
    defer got.deinit();
    try std.testing.expect(got == .int);
    try std.testing.expectEqual(@as(usize, 64), got.int.xsize);
    // The kNoise flag rides the VarDCT frame header.
    var br = bit_io.BitReader.init(bytes);
    _ = br.readFixedBits(16);
    var sh: size_mod.SizeHeader = .{};
    try sh.read(&br);
    var metadata = metadata_mod.ImageMetadata.init(alloc);
    defer metadata.deinit();
    try metadata.read(&br);
    var ctd = metadata_mod.CustomTransformData{};
    try ctd.read(&br, metadata.xyb_encoded);
    try br.jumpToByteBoundary();
    var frame = frame_mod.FrameHeader.init(alloc);
    defer frame.deinit();
    try frame.read(&metadata, &br);
    try std.testing.expect(frame.flags & frame_mod.Flags.kNoise != 0);
    // Noise on a constant image: the output varies between pixels.
    var varying = false;
    for (0..64 * 48 * 3) |i| {
        if (got.int.data[i] != got.int.data[0]) varying = true;
    }
    try std.testing.expect(varying);
}

test "lossy EPF + resampling + noise combo roundtrip" {
    const alloc = std.testing.allocator;
    var pb = try PixelBuffer.create(alloc, 128, 96, .rgb, false, 8);
    defer pb.deinit();
    for (0..96) |y| {
        for (0..128) |x| {
            pb.set(x, y, 0, @intCast((x * 255) / 127));
            pb.set(x, y, 1, @intCast((y * 255) / 95));
            pb.set(x, y, 2, @intCast(((x + y) % 256)));
        }
    }
    const bytes = try encodeLossyBytesOpts(alloc, &pb, .{
        .distance = 1.0,
        .patches = .off,
        .effort = 7,
        .epf_iters = 3,
        .resampling = 2,
        .photon_noise_iso = 6400,
    });
    defer alloc.free(bytes);
    var got = try decoder.decode(alloc, bytes, .{});
    defer got.deinit();
    try std.testing.expect(got == .int);
    try std.testing.expectEqual(@as(usize, 128), got.int.xsize);
    try std.testing.expectEqual(@as(usize, 96), got.int.ysize);
}

// ---------------------------------------------------------------------------
// Progressive lossy (kDCFrame / kUseDcFrame + multi-pass AC)
// ---------------------------------------------------------------------------

fn makeGradientImage(allocator: Allocator, w: usize, h: usize) !PixelBuffer {
    var pb = try PixelBuffer.create(allocator, w, h, .rgb, false, 8);
    errdefer pb.deinit();
    for (0..h) |y| {
        for (0..w) |x| {
            pb.set(x, y, 0, @intCast((x * 255) / @max(1, w - 1)));
            pb.set(x, y, 1, @intCast((y * 255) / @max(1, h - 1)));
            pb.set(x, y, 2, @intCast(((x * 7 + y * 13) % 256)));
        }
    }
    return pb;
}

test "progressive DC codestream shape: kDCFrame + kUseDcFrame main frame" {
    const alloc = std.testing.allocator;
    var pb = try makeGradientImage(alloc, 100, 70);
    defer pb.deinit();
    const bytes = try encodeLossyBytesOpts(alloc, &pb, .{
        .distance = 1.0,
        .patches = .off,
        .effort = 7,
        .progressive_dc = true,
    });
    defer alloc.free(bytes);
    var infos = try frameInfos(alloc, bytes);
    defer infos.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), infos.items.len);
    // Frame 0: the level-1 modular XYB kDCFrame at 1/8 resolution.
    const dc = infos.items[0];
    try std.testing.expect(dc.frame_type == .dc_frame);
    try std.testing.expect(dc.encoding == .modular);
    try std.testing.expect(dc.color_transform == .xyb);
    try std.testing.expectEqual(@as(u32, 1), dc.dc_level);
    try std.testing.expect(dc.flags == 0);
    // Frame 1: the last VarDCT frame with kUseDcFrame.
    const main = infos.items[1];
    try std.testing.expect(main.frame_type == .regular);
    try std.testing.expect(main.encoding == .var_dct);
    try std.testing.expect(main.flags & frame_mod.Flags.kUseDcFrame != 0);
}

test "progressive DC roundtrip: decode matches the plain encode closely" {
    const alloc = std.testing.allocator;
    var pb = try makeGradientImage(alloc, 96, 64);
    defer pb.deinit();
    const plain = try encodeLossyBytesOpts(alloc, &pb, .{
        .distance = 1.0,
        .patches = .off,
        .effort = 7,
    });
    defer alloc.free(plain);
    const prog = try encodeLossyBytesOpts(alloc, &pb, .{
        .distance = 1.0,
        .patches = .off,
        .effort = 7,
        .progressive_dc = true,
    });
    defer alloc.free(prog);
    var a = try decoder.decode(alloc, plain, .{});
    defer a.deinit();
    var b = try decoder.decode(alloc, prog, .{});
    defer b.deinit();
    try std.testing.expect(a == .int and b == .int);
    // The DC is the same quantized grid (the DC frame carries exactly the
    // VarDCTDC integers); only the adaptive DC smoothing differs (skipped
    // for kUseDcFrame), so the images agree to a small fraction of an LSB.
    var max_delta: i32 = 0;
    for (a.int.data, b.int.data) |va, vb| {
        const d = @as(i32, @intCast(va)) - @as(i32, @intCast(vb));
        const ad: i32 = if (d < 0) -d else d;
        if (ad > max_delta) max_delta = ad;
    }
    try std.testing.expect(max_delta <= 3);
}

test "progressive AC header: -p writes the 3-pass progressive shape" {
    const alloc = std.testing.allocator;
    var pb = try makeGradientImage(alloc, 80, 60);
    defer pb.deinit();
    const bytes = try encodeLossyBytesOpts(alloc, &pb, .{
        .distance = 1.0,
        .patches = .off,
        .effort = 7,
        .progressive = true, // cjxl -p
    });
    defer alloc.free(bytes);
    var infos = try frameInfos(alloc, bytes);
    defer infos.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), infos.items.len);
    const main = infos.items[1];
    // progressive_passes_dc_vlf_lf_full_ac (SetProgressiveMode): 3
    // passes, coefficient corners 2/3/8 (all shift 0), downsampling
    // brackets {4, 2} ending at passes {0, 1}.
    try std.testing.expectEqual(@as(u32, 3), main.num_passes);
    try std.testing.expectEqual(@as(u32, 0), main.shift[0]);
    try std.testing.expectEqual(@as(u32, 0), main.shift[1]);
    try std.testing.expectEqual(@as(u32, 0), main.shift[2]);
    try std.testing.expectEqual(@as(u32, 2), main.num_downsample);
    try std.testing.expectEqual(@as(u32, 4), main.downsample[0]);
    try std.testing.expectEqual(@as(u32, 2), main.downsample[1]);
    try std.testing.expectEqual(@as(u32, 0), main.last_pass[0]);
    try std.testing.expectEqual(@as(u32, 1), main.last_pass[1]);
    // -p also implies the DC frame.
    try std.testing.expect(main.flags & frame_mod.Flags.kUseDcFrame != 0);
    try std.testing.expect(infos.items[0].frame_type == .dc_frame);
}

test "qprogressive AC header: 2 passes, shift 1 residual" {
    const alloc = std.testing.allocator;
    var pb = try makeGradientImage(alloc, 80, 60);
    defer pb.deinit();
    const bytes = try encodeLossyBytesOpts(alloc, &pb, .{
        .distance = 1.0,
        .patches = .off,
        .effort = 7,
        .progressive_ac = .qprogressive,
    });
    defer alloc.free(bytes);
    var infos = try frameInfos(alloc, bytes);
    defer infos.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), infos.items.len);
    const main = infos.items[0];
    // progressive_passes_dc_quant_ac_full_ac: 2 passes over all
    // coefficients, pass 0 halved (shift 1), pass 1 the residual.
    try std.testing.expectEqual(@as(u32, 2), main.num_passes);
    try std.testing.expectEqual(@as(u32, 1), main.shift[0]);
    try std.testing.expectEqual(@as(u32, 0), main.shift[1]);
    try std.testing.expectEqual(@as(u32, 1), main.num_downsample);
    try std.testing.expectEqual(@as(u32, 2), main.downsample[0]);
    try std.testing.expectEqual(@as(u32, 0), main.last_pass[0]);
}

test "multi-pass AC roundtrip: progressive and qprogressive" {
    const alloc = std.testing.allocator;
    var pb = try makeGradientImage(alloc, 130, 90); // multi-group (>128px)
    defer pb.deinit();
    const plain = try encodeLossyBytesOpts(alloc, &pb, .{
        .distance = 1.0,
        .patches = .off,
        .effort = 7,
    });
    defer alloc.free(plain);
    var a = try decoder.decode(alloc, plain, .{});
    defer a.deinit();
    for ([_][]const u8{ "progressive", "qprogressive" }) |mode| {
        const opts: @import("../vardct/lossy.zig").ProgressiveAc =
            if (mode[0] == 'p') .progressive else .qprogressive;
        const bytes = try encodeLossyBytesOpts(alloc, &pb, .{
            .distance = 1.0,
            .patches = .off,
            .effort = 7,
            .progressive_ac = opts,
        });
        defer alloc.free(bytes);
        var b = try decoder.decode(alloc, bytes, .{});
        defer b.deinit();
        // The passes carry the same quantized coefficients (split by
        // corner / shift); reassembly is exact, so the decoded images
        // equal the single-pass encode bit for bit.
        try std.testing.expect(a == .int and b == .int);
        try std.testing.expectEqualSlices(u16, a.int.data, b.int.data);
    }
}

test "progressive DC + AC (-p) multi-group roundtrip" {
    const alloc = std.testing.allocator;
    var pb = try makeGradientImage(alloc, 300, 200); // 2x2 AC groups
    defer pb.deinit();
    const bytes = try encodeLossyBytesOpts(alloc, &pb, .{
        .distance = 1.0,
        .patches = .off,
        .effort = 7,
        .progressive = true,
    });
    defer alloc.free(bytes);
    var got = try decoder.decode(alloc, bytes, .{});
    defer got.deinit();
    try std.testing.expect(got == .int);
    try std.testing.expectEqual(@as(usize, 300), got.int.xsize);
    try std.testing.expectEqual(@as(usize, 200), got.int.ysize);
    // Gradient quality survives the progressive path: compare against
    // the plain single-pass encode of the same input (identical DC grid
    // and quantized coefficients, so the two agree to a couple of LSBs),
    // and stay within a reasonable absolute bound of the input.
    const plain = try encodeLossyBytesOpts(alloc, &pb, .{
        .distance = 1.0,
        .patches = .off,
        .effort = 7,
    });
    defer alloc.free(plain);
    var ref = try decoder.decode(alloc, plain, .{});
    defer ref.deinit();
    try std.testing.expect(ref == .int);
    var max_delta: i32 = 0;
    for (got.int.data, ref.int.data) |vg, vr| {
        const d = @as(i32, @intCast(vg)) - @as(i32, @intCast(vr));
        const ad: i32 = if (d < 0) -d else d;
        if (ad > max_delta) max_delta = ad;
    }
    try std.testing.expect(max_delta <= 3);
}
