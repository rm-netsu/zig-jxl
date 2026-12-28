//! Head-to-head benchmark: zig-jxl `base/bit_io.zig` (the bitio adapter)
//! versus direct `bitio` readers/writers, in the lsb_first little-endian
//! order the JXL codestream uses. Run:
//!   zig build bench-bitio -Doptimize=ReleaseFast
const std = @import("std");
const bitio = @import("bitio");
const bit_io = @import("jxl").bit_io;

// Root declaration for the master-switch lookup (modules/bits/src/sys.zig):
// applies `-Dinstrumentation` to the jxl packages this benchmark links.
pub const jxl_instrumentation = @import("jxl_build_options").instrumentation;

const JxlBitReader = bit_io.BitReader;
const JxlBitWriter = bit_io.BitWriter;

const payload_size = 8 << 20;
const repeats = 5;

/// Widths typical for JXL headers/entropy fields.
const widths_mixed = [_]u32{ 1, 2, 3, 4, 5, 8, 12, 16, 24, 32, 56 };

fn timeIt(io: std.Io, comptime func: anytype, args: anytype) u64 {
    var best: u64 = std.math.maxInt(u64);
    for (0..repeats) |_| {
        const t0 = std.Io.Clock.awake.now(io);
        const chk = @call(.auto, func, args);
        std.mem.doNotOptimizeAway(chk);
        const d = t0.durationTo(std.Io.Clock.awake.now(io));
        const ns: u64 = @intCast(d.nanoseconds);
        best = @min(best, ns);
    }
    return best;
}

fn printRow(name: []const u8, bytes: usize, ns: u64) void {
    const mbps = @as(f64, @floatFromInt(bytes)) / (@as(f64, @floatFromInt(ns)) / 1e9) / 1e6;
    const ms = @as(f64, @floatFromInt(ns)) / 1e6;
    std.debug.print("{s:<40} {d:>10.1} {d:>8.2} ms\n", .{ name, mbps, ms });
}

// ------------------------------------------------------------------
// Reading
// ------------------------------------------------------------------

fn readMixedJxlRuntime(payload: []const u8) u64 {
    var r = JxlBitReader.init(payload);
    var chk: u64 = 0;
    var wi: usize = 0;
    while (wi < payload.len / 3) : (wi += 1) {
        const n = widths_mixed[wi % widths_mixed.len];
        chk ^= r.readBits(n);
    }
    return chk ^ r.totalBitsConsumed();
}

fn readMixedBitioRuntime(payload: []const u8) u64 {
    var r = bitio.FastBitReader(.lsb_first, bitio.SliceSource).init(bitio.SliceSource.init(payload));
    var chk: u64 = 0;
    var wi: usize = 0;
    while (wi < payload.len / 3) : (wi += 1) {
        const n = widths_mixed[wi % widths_mixed.len];
        chk ^= r.readBitsAny(@intCast(n)) catch unreachable;
    }
    return chk;
}

fn readMixedPaddedRuntime(payload: []const u8) u64 {
    var r = bitio.FastBitReader(.lsb_first, bitio.PaddedSliceSource).init(bitio.PaddedSliceSource.init(payload));
    var chk: u64 = 0;
    var wi: usize = 0;
    while (wi < payload.len / 3) : (wi += 1) {
        const n = widths_mixed[wi % widths_mixed.len];
        chk ^= r.readBitsAny(@intCast(n)) catch unreachable;
    }
    return chk;
}

fn readMixedJxlComptime(payload: []const u8) u64 {
    var r = JxlBitReader.init(payload);
    var chk: u64 = 0;
    var wi: usize = 0;
    while (wi < payload.len / 3) : (wi += 1) {
        chk ^= switch (wi % widths_mixed.len) {
            0 => r.readFixedBits(1),
            1 => r.readFixedBits(2),
            2 => r.readFixedBits(3),
            3 => r.readFixedBits(4),
            4 => r.readFixedBits(5),
            5 => r.readFixedBits(8),
            6 => r.readFixedBits(12),
            7 => r.readFixedBits(16),
            8 => r.readFixedBits(24),
            9 => r.readFixedBits(32),
            10 => r.readFixedBits(56),
            else => unreachable,
        };
    }
    return chk;
}

fn readMixedBitioComptime(payload: []const u8) u64 {
    var r = bitio.FastBitReader(.lsb_first, bitio.SliceSource).init(bitio.SliceSource.init(payload));
    var chk: u64 = 0;
    var wi: usize = 0;
    while (wi < payload.len / 3) : (wi += 1) {
        chk ^= switch (wi % widths_mixed.len) {
            0 => r.readBits(1) catch unreachable,
            1 => r.readBits(2) catch unreachable,
            2 => r.readBits(3) catch unreachable,
            3 => r.readBits(4) catch unreachable,
            4 => r.readBits(5) catch unreachable,
            5 => r.readBits(8) catch unreachable,
            6 => r.readBits(12) catch unreachable,
            7 => r.readBits(16) catch unreachable,
            8 => r.readBits(24) catch unreachable,
            9 => r.readBits(32) catch unreachable,
            10 => r.readBits(56) catch unreachable,
            else => unreachable,
        };
    }
    return chk;
}

fn readOnesJxl(payload: []const u8) u64 {
    var r = JxlBitReader.init(payload);
    var chk: u64 = 0;
    var wi: usize = 0;
    while (wi < payload.len * 4) : (wi += 1) {
        chk +%= r.readFixedBits(1);
    }
    return chk;
}

fn readOnesBitio(payload: []const u8) u64 {
    var r = bitio.FastBitReader(.lsb_first, bitio.SliceSource).init(bitio.SliceSource.init(payload));
    var chk: u64 = 0;
    var wi: usize = 0;
    while (wi < payload.len * 4) : (wi += 1) {
        chk +%= r.readBits(1) catch unreachable;
    }
    return chk;
}

// ------------------------------------------------------------------
// Writing
// ------------------------------------------------------------------

fn writeMixedJxl(io: std.Io) u64 {
    const alloc = std.heap.smp_allocator;
    var w = JxlBitWriter.init(alloc);
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(42);
    const rand = prng.random();
    var wi: u32 = 0;
    while (wi < payload_size / 3) : (wi += 1) {
        const n = widths_mixed[wi % widths_mixed.len];
        const v = rand.int(u64) & ((@as(u64, 1) << @intCast(n)) - 1);
        w.write(n, v);
    }
    w.zeroPadToByte();
    var chk: u64 = w.bitsWritten();
    chk ^= @as(u64, w.getSpan().len);
    _ = io;
    return chk;
}

fn writeMixedBitioList(io: std.Io) u64 {
    const alloc = std.heap.smp_allocator;
    var w = bitio.FastBitWriter(.lsb_first, bitio.ListSink).init(bitio.ListSink.init(alloc));
    defer w.sink.deinit();
    var prng = std.Random.DefaultPrng.init(42);
    const rand = prng.random();
    var wi: u32 = 0;
    while (wi < payload_size / 3) : (wi += 1) {
        const n = widths_mixed[wi % widths_mixed.len];
        w.writeBitsAny(rand.int(u64), n) catch unreachable;
    }
    w.finish() catch unreachable;
    var chk: u64 = w.bitPosition();
    chk ^= @as(u64, w.sink.items().len);
    _ = io;
    return chk;
}

fn writeMixedBitioSlice(io: std.Io) u64 {
    const alloc = std.heap.smp_allocator;
    const buf = alloc.alloc(u8, payload_size) catch unreachable;
    defer alloc.free(buf);
    var w = bitio.FastBitWriter(.lsb_first, bitio.SliceSink).init(bitio.SliceSink.init(buf));
    var prng = std.Random.DefaultPrng.init(42);
    const rand = prng.random();
    var wi: u32 = 0;
    while (wi < payload_size / 3) : (wi += 1) {
        const n = widths_mixed[wi % widths_mixed.len];
        w.writeBitsAny(rand.int(u64), n) catch unreachable;
    }
    w.finish() catch unreachable;
    var chk: u64 = w.bitPosition();
    chk ^= @as(u64, w.sink.written().len);
    _ = io;
    return chk;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = std.heap.smp_allocator;
    const payload = try alloc.alloc(u8, payload_size);
    defer alloc.free(payload);
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(payload);

    const n_reads = payload.len / 3;
    const read_bytes = n_reads * 3; // avg width ~24 bits

    std.debug.print("\n== read, mixed widths 1..56 (runtime width) ==\n", .{});
    printRow("jxl BitReader (bitio adapter)", read_bytes, timeIt(io, readMixedJxlRuntime, .{payload}));
    printRow("bitio FastBitReader+SliceSource", read_bytes, timeIt(io, readMixedBitioRuntime, .{payload}));
    printRow("bitio FastBitReader+PaddedSrc", read_bytes, timeIt(io, readMixedPaddedRuntime, .{payload}));

    std.debug.print("\n== read, mixed widths (comptime width) ==\n", .{});
    printRow("jxl BitReader (bitio adapter)", read_bytes, timeIt(io, readMixedJxlComptime, .{payload}));
    printRow("bitio FastBitReader", read_bytes, timeIt(io, readMixedBitioComptime, .{payload}));

    std.debug.print("\n== read, single bits ==\n", .{});
    printRow("jxl BitReader (bitio adapter)", payload.len * 4 / 8, timeIt(io, readOnesJxl, .{payload}));
    printRow("bitio FastBitReader", payload.len * 4 / 8, timeIt(io, readOnesBitio, .{payload}));

    std.debug.print("\n== write, mixed widths ==\n", .{});
    printRow("jxl BitWriter (bitio adapter)", payload_size / 3 * 3, timeIt(io, writeMixedJxl, .{io}));
    printRow("bitio FastBitWriter+ListSink", payload_size / 3 * 3, timeIt(io, writeMixedBitioList, .{io}));
    printRow("bitio FastBitWriter+SliceSink", payload_size / 3 * 3, timeIt(io, writeMixedBitioSlice, .{io}));
}
