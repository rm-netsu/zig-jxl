//! jxltool: minimal CLI front-end for the JXL library.
//!
//! Usage:
//!   jxltool encode <input.pnm> <output.jxl> [--group-size-shift N]
//!   jxltool decode <input.jxl> <output.pnm>

const std = @import("std");
const jxl = @import("jxl");

/// The sampling profiler reads the Linux x86_64 sigframe's ucontext
/// directly and drives ITIMER_PROF, so it exists on Linux only.
const profile_supported = @import("builtin").os.tag == .linux;

// Root declaration consumed by every jxl-* package through the
// `@import("root")` master-switch lookup in bits.sys: this file is the
// root of the CLI compilation, so the `-Dinstrumentation` build option
// (build.zig) decides for the whole module graph whether the debug
// instrumentation family (--timing stage clocks, RSS/memtrace reports,
// --profile sampler) exists at all. Absent from a consumer's root, the
// family defaults to enabled.
pub const jxl_instrumentation = @import("jxl_build_options").instrumentation;

/// Local spelling of the switch above (comptime constant).
const instrumentation = jxl_instrumentation;

// ---------------------------------------------------------------------------
// --profile: sampling CPU profiler (SIGPROF / ITIMER_PROF, 1 kHz)
//
// Development aid in the --timing family: collects the instruction pointers
// of the encode process and dumps the raw address histogram to a file, to
// be symbolized offline (sort | uniq -c | addr2line). The Linux x86_64
// sigframe's ucontext layout is stable ABI; gregs[REG_RIP=16] sits at byte
// offset 40 + 16*8 = 168 of the context pointer.
// Every method below is a comptime no-op when instrumentation is compiled
// out (the flag itself is rejected by the arg parser in that case).
// ---------------------------------------------------------------------------
var prof_samples: []u64 = &.{};
var prof_next: usize = 0;

fn profHandler(
    sig: std.posix.SIG,
    info: *const std.os.linux.siginfo_t,
    ctx: ?*anyopaque,
) callconv(.c) void {
    _ = sig;
    _ = info;
    const words: [*]align(1) const u64 = @ptrCast(ctx.?);
    const rip = words[21];
    if (prof_next < prof_samples.len) {
        prof_samples[prof_next] = rip;
        prof_next += 1;
    }
}

/// The kernel's `struct itimerval` (interval first, value second), passed
/// to the raw setitimer(2) — std.posix does not model it in 0.16.
const ITimerVal = extern struct {
    interval_sec: isize = 0,
    interval_usec: isize = 0,
    value_sec: isize = 0,
    value_usec: isize = 0,
};

fn setItimer(which: i32, itv: ITimerVal) void {
    _ = std.os.linux.syscall3(
        .setitimer,
        @intCast(which),
        @intFromPtr(&itv),
        0,
    );
}

const Profiler = struct {
    enabled: bool = false,

    fn start(self: *Profiler, allocator: std.mem.Allocator) !void {
        if (!instrumentation or !profile_supported) return; // comptime no-op otherwise
        if (self.enabled) return;
        prof_samples = try allocator.alloc(u64, 1 << 20);
        var act = std.posix.Sigaction{
            .handler = .{ .sigaction = profHandler },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.SIGINFO | std.posix.SA.RESTART,
        };
        std.posix.sigaction(std.posix.SIG.PROF, &act, null);
        setItimer(2, .{ .interval_sec = 0, .interval_usec = 1000, .value_sec = 0, .value_usec = 1000 }); // ITIMER_PROF = 2
        self.enabled = true;
    }

    /// Stops the timer and writes "count address" lines, most frequent
    /// first, to stderr for post-hoc symbolization.
    fn stop(self: *Profiler, allocator: std.mem.Allocator, stderr: *std.Io.Writer) !void {
        if (!instrumentation or !profile_supported) return; // comptime no-op otherwise
        if (!self.enabled) return;
        self.enabled = false;
        setItimer(2, .{});
        const n = prof_next;
        if (n == 0) return;
        const slice = prof_samples[0..n];
        std.mem.sort(u64, slice, {}, std.sort.asc(u64));
        try stderr.print("[profile] {d} samples\n", .{n});
        var i: usize = 0;
        while (i < n) {
            var j = i + 1;
            while (j < n and slice[j] == slice[i]) j += 1;
            if (j - i >= n / 500) {
                try stderr.print("[profile] {d:6} {x}\n", .{ j - i, slice[i] });
            }
            i = j;
        }
        allocator.free(prof_samples);
        prof_samples = &.{};
    }
};

pub fn main(init: std.process.Init) !void {
    // Counting-allocator wrapper: powers the `--memtrace` live-set
    // reports (see codec/memtrace.zig); the counter itself is always
    // mounted so the reports can be toggled at run time by the CLI flag. In a
    // non-instrumented build the wrapper is not mounted at all — every
    // allocation goes straight to the backing allocator with zero
    // counting overhead.
    var mem_counter: jxl.codec.memtrace.Counter = undefined;
    const allocator = if (instrumentation) blk: {
        mem_counter = .{ .child = init.gpa };
        break :blk mem_counter.allocator();
    } else init.gpa;
    const io = init.io;

    var args_iter = try std.process.Args.Iterator.initAllocator(
        init.minimal.args,
        allocator,
    );
    defer args_iter.deinit();

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    while (args_iter.next()) |arg| {
        try args.append(allocator, arg);
    }

    var stderr_buf: [4096]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buf);
    const stderr = &stderr_writer.interface;

    if (args.items.len < 2) {
        try stderr.print("usage: {s} encode <in.pnm> <out.jxl> [--group-size-shift N]\n", .{args.items[0]});
        try stderr.print("                  [--responsive 0|1] [--progressive|-p] [--colorspace -1..41]\n", .{});
        try stderr.print("                  [--palette-colors N] [--channel-colors-global-pct F]\n", .{});
        try stderr.print("                  [--channel-colors-group-pct F] [--icc <file.icc>]\n", .{});
        try stderr.print("                  [--patches -1|0|1] (cjxl: -1 default, 0 off, 1 on)\n", .{});
        try stderr.print("                  [-d/--distance D]   (lossy VarDCT, D > 0; patches at -d)\n", .{});
        try stderr.print("       {s} decode <in.jxl> <out.pnm> [--dump-icc <file.icc>]\n", .{args.items[0]});
        try stderr.print("       {s} jpeg-roundtrip <in.jpg> <out.jpg>\n", .{args.items[0]});
        try stderr.print("       {s} jpeg-transcode <in.jpg> <out.jxl>\n", .{args.items[0]});
        try stderr.print("       {s} jpeg-untranscode <in.jxl> <out.jpg>\n", .{args.items[0]});
        try stderr.flush();
        std.process.exit(2);
    }

    const cmd = args.items[1];
    if (std.mem.eql(u8, cmd, "encode")) {
        try encodeCommand(allocator, io, args.items[2..], stderr);
    } else if (std.mem.eql(u8, cmd, "decode")) {
        try decodeCommand(allocator, io, args.items[2..], stderr);
    } else if (std.mem.eql(u8, cmd, "decode-anim")) {
        try decodeAnimCommand(allocator, io, args.items[2..], stderr);
    } else if (std.mem.eql(u8, cmd, "encode-anim")) {
        try encodeAnimCommand(allocator, io, args.items[2..], stderr);
    } else if (std.mem.eql(u8, cmd, "jpeg-roundtrip")) {
        try jpegRoundtripCommand(allocator, io, args.items[2..], stderr);
    } else if (std.mem.eql(u8, cmd, "jpeg-transcode")) {
        try jpegTranscodeCommand(allocator, io, args.items[2..], stderr);
    } else if (std.mem.eql(u8, cmd, "jpeg-untranscode")) {
        try jpegUntranscodeCommand(allocator, io, args.items[2..], stderr);
    } else {
        try stderr.print("unknown command: {s}\n", .{cmd});
        try stderr.flush();
        std.process.exit(2);
    }
    try stderr.flush();
}

/// Parses a JPEG, reconstructs it from the parsed representation and
/// verifies byte-exactness. Usage: jxltool jpeg-roundtrip <in.jpg> <out.jpg>
fn jpegRoundtripCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stderr: *std.Io.Writer,
) !void {
    if (args.len != 2) return error.MissingArguments;
    const input = try std.Io.Dir.cwd().readFileAlloc(
        io,
        args[0],
        allocator,
        .limited(1 << 31),
    );
    defer allocator.free(input);

    var jpg = jxl.jpeg.jpeg_data.JPEGData{};
    defer jpg.deinit(allocator);
    try jxl.jpeg.reader.readJpeg(
        input,
        .read_all,
        &jpg,
        allocator,
    );

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try jxl.jpeg.writer.writeJpeg(&jpg, &out, allocator);

    const identical = std.mem.eql(u8, input, out.items);
    if (args[1].len > 0 and !std.mem.eql(u8, args[1], "-")) {
        const file = try std.Io.Dir.cwd().createFile(
            io,
            args[1],
            .{},
        );
        defer file.close(io);
        try file.writeStreamingAll(io, out.items);
    }
    try stderr.print(
        "{s}: {d}x{d} {d} comps {d} scans -> {d} bytes: {s}\n",
        .{
            args[0],
            jpg.width,
            jpg.height,
            jpg.components.items.len,
            jpg.scan_info.items.len,
            out.items.len,
            if (identical) "IDENTICAL" else "MISMATCH",
        },
    );
    if (!identical) return error.JpegRoundtripMismatch;
}

/// Lossless JPEG -> JXL container transcode.
/// Usage: jxltool jpeg-transcode <in.jpg> <out.jxl> [--brotli-effort N]
///        [--no-cfl] [--no-coeff-reorder] [--group-order 0|1]
fn jpegTranscodeCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stderr: *std.Io.Writer,
) !void {
    var options = jxl.jpeg.transcode.EncodeOptions{};
    var positional: [2][]const u8 = undefined;
    var num_positional: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--brotli-effort")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            options.brotli_quality = try std.fmt.parseInt(
                u32,
                args[i],
                10,
            );
            if (options.brotli_quality > 11) return error.InvalidArgument;
        } else if (std.mem.eql(u8, arg, "--no-cfl")) {
            options.cfl = false;
        } else if (std.mem.eql(u8, arg, "--no-coeff-reorder")) {
            options.coeff_orders = false;
        } else if (std.mem.eql(u8, arg, "--group-order") or
            std.mem.eql(u8, arg, "--centerfirst"))
        {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            const v = try std.fmt.parseInt(i32, args[i], 10);
            if (v != 0 and v != 1) return error.InvalidGroupOrder;
            options.group_order = v == 1;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.UnknownOption;
        } else {
            if (num_positional >= 2) return error.TooManyArguments;
            positional[num_positional] = arg;
            num_positional += 1;
        }
    }
    if (num_positional != 2) return error.MissingArguments;
    const input = try std.Io.Dir.cwd().readFileAlloc(
        io,
        positional[0],
        allocator,
        .limited(1 << 31),
    );
    defer allocator.free(input);
    const out_bytes = try jxl.jpeg.transcode.encodeTranscodeOptions(
        allocator,
        input,
        options,
    );
    defer allocator.free(out_bytes);
    const file = try std.Io.Dir.cwd().createFile(
        io,
        positional[1],
        .{},
    );
    defer file.close(io);
    try file.writeStreamingAll(io, out_bytes);
    try stderr.print(
        "{s}: {d} bytes -> {s}: {d} bytes ({d:.2}x){s}{s}{s}\n",
        .{
            positional[0],
            input.len,
            positional[1],
            out_bytes.len,
            if (out_bytes.len > 0)
                @as(f64, @floatFromInt(input.len)) / @as(f64, @floatFromInt(out_bytes.len))
            else
                0,
            if (options.cfl) " cfl" else "",
            if (options.coeff_orders) " coeff-reorder" else "",
            if (options.group_order) " group-order" else "",
        },
    );
}

/// Reconstructs the original JPEG from a transcode container.
/// Usage: jxltool jpeg-untranscode <in.jxl> <out.jpg>
fn jpegUntranscodeCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stderr: *std.Io.Writer,
) !void {
    if (args.len != 2) return error.MissingArguments;
    const input = try std.Io.Dir.cwd().readFileAlloc(
        io,
        args[0],
        allocator,
        .limited(1 << 31),
    );
    defer allocator.free(input);
    const out_bytes = try jxl.jpeg.transcode.decodeTranscode(
        allocator,
        input,
    );
    defer allocator.free(out_bytes);
    const file = try std.Io.Dir.cwd().createFile(
        io,
        args[1],
        .{},
    );
    defer file.close(io);
    try file.writeStreamingAll(io, out_bytes);
    try stderr.print(
        "{s}: {d} bytes -> {s}: {d} bytes\n",
        .{ args[0], input.len, args[1], out_bytes.len },
    );
}

/// Under `--timing`, reports the process peak RSS right after the encode
/// (before the output file write adds its own buffers): one line per
/// encode, so resource profiling needs no external time(1) harness.
/// Comptime no-op in non-instrumented builds.
fn printPeakRss(stderr: *std.Io.Writer) void {
    if (!instrumentation) return;
    if (!jxl.codec.encoder.timing) return;
    const kib = jxl.codec.encoder.peakRssKib();
    if (kib == 0) return;
    stderr.print("[timing] peak-rss: {d} KiB ({d:.1} MiB)\n", .{
        kib,
        @as(f64, @floatFromInt(kib)) / 1024.0,
    }) catch {};
    stderr.flush() catch {};
}

fn encodeCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stderr: *std.Io.Writer,
) !void {
    var profiler = Profiler{};
    defer profiler.stop(allocator, stderr) catch {};
    var group_size_shift: u32 = 1;
    var responsive = false;
    var progressive = false;
    var colorspace: i32 = -1;
    var palette_colors: i32 = 1 << 10;
    var channel_colors_global_percent: f32 = 95.0;
    var channel_colors_group_percent: f32 = 80.0;
    var icc_path: ?[]const u8 = null;
    var resampling: u32 = 1;
    var ec_resampling: u32 = 0;
    var float16 = false;
    var effort: u32 = 7;
    var nb_repeats: ?f32 = null;
    var group_order = false;
    var patches: jxl.patches.enc_patches.PatchOverride = .default;
    var distance: f32 = 0;
    var epf_iters: u32 = 0;
    var photon_noise_iso: f32 = 0;
    var progressive_dc = false;
    var profile = false;
    var allow_expert_options = false;
    var progressive_ac: jxl.vardct.lossy.ProgressiveAc = .off;
    var positional: [2][]const u8 = undefined;
    var num_positional: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--group-size-shift")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            group_size_shift = try std.fmt.parseInt(
                u32,
                args[i],
                10,
            );
            if (group_size_shift > 3) return error.InvalidGroupSizeShift;
        } else if (std.mem.eql(u8, arg, "--nb-repeats")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            const v = try std.fmt.parseFloat(f32, args[i]);
            if (!(v >= 0 and v <= 1)) return error.InvalidNbRepeats;
            nb_repeats = v;
        } else if (std.mem.eql(u8, arg, "--timing")) {
            if (!instrumentation) {
                try stderr.print(
                    "error: this build has the debug instrumentation compiled out (build with -Dinstrumentation=true for --timing)\n",
                    .{},
                );
                try stderr.flush();
                return error.InstrumentationCompiledOut;
            }
            jxl.codec.encoder.timing = true;
        } else if (std.mem.eql(u8, arg, "--memtrace")) {
            // Memory tracing is its own instrumentation class (see
            // codec/memtrace.zig): the live-set reports and the big-alloc
            // tracer answer "what is alive, and who allocated it", while
            // --timing owns the stage clocks and RSS points. Independent
            // — neither flag implies the other.
            if (!instrumentation) {
                try stderr.print(
                    "error: this build has the debug instrumentation compiled out (build with -Dinstrumentation=true for --memtrace)\n",
                    .{},
                );
                try stderr.flush();
                return error.InstrumentationCompiledOut;
            }
            jxl.codec.memtrace.enabled = true;
        } else if (std.mem.eql(u8, arg, "--profile")) {
            if (!instrumentation or !profile_supported) {
                try stderr.print(
                    "error: no sampling profiler in this build (Linux-only dev aid; build Linux with -Dinstrumentation=true for --profile)\n",
                    .{},
                );
                try stderr.flush();
                return error.InstrumentationCompiledOut;
            }
            profile = true;
        } else if (std.mem.eql(u8, arg, "--allow-expert-options")) {
            // cjxl's expert gate: `-e 11` (libjxl kTectonicPlate, the
            // multi-attempt lossless tier) needs this flag.
            allow_expert_options = true;
        } else if (std.mem.eql(u8, arg, "--effort") or
            std.mem.eql(u8, arg, "-e"))
        {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            effort = try std.fmt.parseInt(u32, args[i], 10);
            if (effort < 1 or effort > 11) return error.InvalidEffort;
        } else if (std.mem.eql(u8, arg, "--group-order") or
            std.mem.eql(u8, arg, "--centerfirst"))
        {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            const v = try std.fmt.parseInt(i32, args[i], 10);
            if (v != 0 and v != 1) return error.InvalidGroupOrder;
            group_order = v == 1;
        } else if (std.mem.eql(u8, arg, "--responsive") or
            std.mem.eql(u8, arg, "-R"))
        {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            const v = try std.fmt.parseInt(i32, args[i], 10);
            if (v != 0 and v != 1) return error.InvalidResponsive;
            responsive = v == 1;
        } else if (std.mem.eql(u8, arg, "--progressive") or
            std.mem.eql(u8, arg, "-p"))
        {
            progressive = true;
        } else if (std.mem.eql(u8, arg, "--resampling")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            resampling = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--ec-resampling")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            ec_resampling = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--float16")) {
            float16 = true;
        } else if (std.mem.eql(u8, arg, "--colorspace") or
            std.mem.eql(u8, arg, "-C"))
        {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            colorspace = try std.fmt.parseInt(i32, args[i], 10);
            if (colorspace < -1 or colorspace > 41)
                return error.InvalidColorspace;
        } else if (std.mem.eql(u8, arg, "--palette-colors")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            palette_colors = try std.fmt.parseInt(
                i32,
                args[i],
                10,
            );
        } else if (std.mem.eql(u8, arg, "--channel-colors-global-pct")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            channel_colors_global_percent = try std.fmt.parseFloat(
                f32,
                args[i],
            );
        } else if (std.mem.eql(u8, arg, "--channel-colors-group-pct")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            channel_colors_group_percent = try std.fmt.parseFloat(
                f32,
                args[i],
            );
        } else if (std.mem.eql(u8, arg, "--patches") or
            std.mem.startsWith(u8, arg, "--patches="))
        {
            var v: i32 = undefined;
            if (std.mem.startsWith(u8, arg, "--patches=")) {
                v = std.fmt.parseInt(
                    i32,
                    arg["--patches=".len..],
                    10,
                ) catch return error.InvalidPatches;
            } else {
                i += 1;
                if (i >= args.len) return error.MissingArgument;
                v = std.fmt.parseInt(
                    i32,
                    args[i],
                    10,
                ) catch return error.InvalidPatches;
            }
            if (v < -1 or v > 1) return error.InvalidPatches;
            patches = if (v == 0) .off else if (v == 1) .on else .default;
        } else if (std.mem.eql(u8, arg, "--distance") or
            std.mem.eql(u8, arg, "-d"))
        {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            distance = std.fmt.parseFloat(
                f32,
                args[i],
            ) catch return error.InvalidDistance;
        } else if (std.mem.eql(u8, arg, "--epf")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            epf_iters = try std.fmt.parseInt(u32, args[i], 10);
            if (epf_iters > 3) return error.InvalidEpfIters;
        } else if (std.mem.eql(u8, arg, "--photon-noise")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            photon_noise_iso = std.fmt.parseFloat(
                f32,
                args[i],
            ) catch return error.InvalidNoiseParams;
            if (photon_noise_iso < 0) return error.InvalidNoiseParams;
        } else if (std.mem.eql(u8, arg, "--progressive-dc")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            const v = std.fmt.parseInt(i32, args[i], 10) catch return error.InvalidProgressiveDc;
            if (v < 0 or v > 1) return error.InvalidProgressiveDc;
            progressive_dc = v == 1;
        } else if (std.mem.eql(u8, arg, "--qprogressive-ac")) {
            progressive_ac = .qprogressive;
        } else if (std.mem.eql(u8, arg, "--progressive-ac")) {
            progressive_ac = .progressive;
        } else if (std.mem.eql(u8, arg, "--icc")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            icc_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.UnknownOption;
        } else {
            if (num_positional >= 2) return error.TooManyArguments;
            positional[num_positional] = arg;
            num_positional += 1;
        }
    }
    if (num_positional != 2) return error.MissingArguments;

    // Expert gate (cjxl `--allow_expert_options`): `-e 11` — libjxl
    // kTectonicPlate, the multi-attempt lossless tier — is refused
    // without the flag. Checked after the whole flag pass so the two
    // flags may come in any order.
    if (effort == 11 and !allow_expert_options) {
        try stderr.print(
            "error: effort 11 needs --allow-expert-options\n",
            .{},
        );
        try stderr.flush();
        return error.InvalidEffort;
    }

    var icc_bytes: []const u8 = &.{};
    if (icc_path) |path| {
        icc_bytes = try std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            allocator,
            .limited(1 << 31),
        );
    }
    defer if (icc_bytes.len > 0) allocator.free(icc_bytes);

    var writer = jxl.base.BitWriter.init(allocator);
    defer writer.deinit();

    var encode_opts = jxl.codec.encoder.EncodeOptions{
        .group_size_shift = group_size_shift,
        .responsive = responsive,
        .progressive = progressive,
        .colorspace = colorspace,
        .palette_colors = palette_colors,
        .channel_colors_global_percent = channel_colors_global_percent,
        .channel_colors_group_percent = channel_colors_group_percent,
        .icc = icc_bytes,
        .resampling = resampling,
        .ec_resampling = ec_resampling,
        .float16 = float16,
        .effort = effort,
        .nb_repeats_override = nb_repeats,
        .patches = patches,
        .group_order = group_order,
        .free_input_pixels = true,
        .distance = distance,
        .epf_iters = epf_iters,
        .photon_noise_iso = photon_noise_iso,
        .progressive_dc = progressive_dc,
        .progressive_ac = progressive_ac,
    };

    // --- Input dispatch ---
    // PNG streams scanline by scanline (the source file never sits whole
    // in memory); PNM/PFM buffer the file but release it as soon as the
    // pixels are decoded, so the encoder runs without the input copy.
    if (profile) try profiler.start(allocator);
    var in_file = try std.Io.Dir.cwd().openFile(io, positional[0], .{});
    defer in_file.close(io);
    var in_file_buf: [64 * 1024]u8 = undefined;
    var in_file_reader = in_file.reader(io, &in_file_buf);
    const magic: []const u8 = in_file_reader.interface.peek(8) catch &.{};

    if (jxl.png.isPng(magic)) {
        // PNG input: streamed decode with color-metadata passthrough.
        var src = try jxl.png.read(allocator, &in_file_reader.interface);
        jxl.codec.memtrace.report("png:decode");
        defer src.pixels.deinit();
        defer if (src.color.icc) |b| allocator.free(b);
        const pb = &src.pixels;

        if (icc_bytes.len == 0) {
            // PNG priority order: cICP > iCCP > sRGB > cHRM/gAMA.
            const plan = jxl.png.jxlColorPlan(pb.layout == .gray, src.color);
            if (plan.icc.len > 0) {
                encode_opts.icc = plan.icc;
            } else if (plan.encoding) |ce| {
                encode_opts.color_encoding = ce;
            } else if (plan.dropped) {
                try stderr.print(
                    "warning: {s}: unsupported PNG color metadata; pixels encode as sRGB\n",
                    .{positional[0]},
                );
                try stderr.flush();
            }
        } else if (src.color.cicp != null or src.color.srgb_intent != null or
            src.color.gamma != null or src.color.chromaticities != null or
            src.color.icc != null)
        {
            try stderr.print(
                "note: --icc overrides the PNG color metadata\n",
                .{},
            );
            try stderr.flush();
        }

        try encodeIntPixels(allocator, pb, encode_opts, distance, &writer);
        writer.zeroPadToByte();
        const out_bytes = try writer.takeBytes();
        defer allocator.free(out_bytes);

        printPeakRss(stderr);

        const out_file = try std.Io.Dir.cwd().createFile(
            io,
            positional[1],
            .{},
        );
        defer out_file.close(io);
        try out_file.writeStreamingAll(io, out_bytes);

        const in_stat = std.Io.Dir.cwd().statFile(io, positional[0], .{}) catch null;
        const in_len: usize = if (in_stat) |st| @intCast(st.size) else 0;
        try stderr.print(
            "{s}: {d}x{d} {d}-bit{s}{s}{s}{s} -> {s}: {d} bytes ({d:.2}x)\n",
            .{
                positional[0],
                pb.xsize,
                pb.ysize,
                pb.bitdepth,
                if (pb.has_alpha) "+alpha" else "",
                if (encode_opts.icc.len > 0) " +icc" else "",
                if (encode_opts.color_encoding != null) " +color-md" else "",
                if (distance > 0) " lossy" else "",
                positional[1],
                out_bytes.len,
                if (out_bytes.len > 0)
                    @as(f64, @floatFromInt(in_len)) / @as(f64, @floatFromInt(out_bytes.len))
                else
                    0,
            },
        );
        return;
    }

    // PNM/PFM input: whole-file buffer (released right after the pixel
    // decode, before the encoder allocates its planes).
    const input = try std.Io.Dir.cwd().readFileAlloc(
        io,
        positional[0],
        allocator,
        .limited(1 << 31),
    );

    if (jxl.pnm.isPfm(input)) {
        // Float input (PFM): fp32 by default, --float16 for binary16.
        if (encode_opts.effort == 11) {
            try stderr.print(
                "error: effort 11 supports integer input only (no PFM)\n",
                .{},
            );
            return error.UnsupportedEffort;
        }
        const input_len = input.len;
        var fb = try jxl.pnm.readFloat(
            allocator,
            input,
        );
        allocator.free(input);
        defer fb.deinit();
        try jxl.codec.encoder.encodeFloat(
            allocator,
            &fb,
            encode_opts,
            &writer,
        );
        writer.zeroPadToByte();
        const out_bytes = try writer.takeBytes();
        defer allocator.free(out_bytes);
        printPeakRss(stderr);
        const file = try std.Io.Dir.cwd().createFile(
            io,
            positional[1],
            .{},
        );
        defer file.close(io);
        try file.writeStreamingAll(io, out_bytes);
        const ratio = if (out_bytes.len > 0)
            @as(f64, @floatFromInt(input_len)) / @as(f64, @floatFromInt(out_bytes.len))
        else
            0;
        try stderr.print(
            "{s}: {d}x{d} float{d}{s} -> {s}: {d} bytes ({d:.2}x)\n",
            .{
                positional[0],
                fb.xsize,
                fb.ysize,
                if (float16) @as(u8, 16) else @as(u8, 32),
                if (resampling != 1) " (resampled)" else "",
                positional[1],
                out_bytes.len,
                ratio,
            },
        );
        return;
    }

    const input_len = input.len;
    var pb = try jxl.pnm.read(allocator, input);
    // The input copy is dead weight from here on: the encoder works on
    // the pixel buffer (and its own planes).
    allocator.free(input);
    defer pb.deinit();

    try encodeIntPixels(allocator, &pb, encode_opts, distance, &writer);
    writer.zeroPadToByte();
    const out_bytes = try writer.takeBytes();
    defer allocator.free(out_bytes);
    printPeakRss(stderr);
    const file = try std.Io.Dir.cwd().createFile(
        io,
        positional[1],
        .{},
    );
    defer file.close(io);
    try file.writeStreamingAll(io, out_bytes);

    const ratio = if (out_bytes.len > 0)
        @as(f64, @floatFromInt(input_len)) / @as(f64, @floatFromInt(out_bytes.len))
    else
        0;
    try stderr.print(
        "{s}: {d}x{d} {d}-bit{s}{s}{s} -> {s}: {d} bytes ({d:.2}x)\n",
        .{
            positional[0],
            pb.xsize,
            pb.ysize,
            pb.bitdepth,
            if (pb.has_alpha) "+alpha" else "",
            if (icc_bytes.len > 0) " +icc" else "",
            if (distance > 0) " lossy" else "",
            positional[1],
            out_bytes.len,
            ratio,
        },
    );
}

/// Encodes integer pixels with either the lossless modular or the lossy
/// VarDCT path (cjxl `-d D`). Takes ownership of the buffer's allocation
/// for the lossless path (freed as soon as the encoder has its own
/// planes); the lossy path only reads.
fn encodeIntPixels(
    allocator: std.mem.Allocator,
    pb: *jxl.codec.pixel.PixelBuffer,
    encode_opts: jxl.codec.encoder.EncodeOptions,
    distance: f32,
    writer: *jxl.base.BitWriter,
) !void {
    if (distance > 0) {
        // Lossy VarDCT (cjxl `-d D`): the XYB patch subset. libjxl's
        // kTectonicPlate silently falls back to kGlacier for lossy
        // input, so `-d D -e 11` encodes like `-d D -e 10`.
        var lossy_opts = encode_opts;
        if (lossy_opts.effort > 10) lossy_opts.effort = 10;
        try jxl.codec.encoder.encodeLossy(
            allocator,
            pb,
            lossy_opts,
            writer,
        );
    } else if (encode_opts.effort == 11) {
        // Effort 11 (cjxl `-e 11 --allow-expert_options`, libjxl
        // kTectonicPlate): the multi-attempt lossless expert tier.
        try jxl.codec.encoder.encodeTectonic(
            allocator,
            pb,
            encode_opts,
            writer,
        );
    } else {
        try jxl.codec.encoder.encode(
            allocator,
            pb,
            encode_opts,
            writer,
        );
    }
}

fn decodeCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stderr: *std.Io.Writer,
) !void {
    var icc_path: ?[]const u8 = null;
    var linear = false;
    var positional: [2][]const u8 = undefined;
    var num_positional: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--dump-icc")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            icc_path = args[i];
        } else if (std.mem.eql(u8, arg, "--linear")) {
            linear = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.UnknownOption;
        } else {
            if (num_positional >= 2) return error.TooManyArguments;
            positional[num_positional] = arg;
            num_positional += 1;
        }
    }
    if (num_positional != 2) return error.MissingArguments;

    const input = try std.Io.Dir.cwd().readFileAlloc(
        io,
        positional[0],
        allocator,
        .limited(1 << 31),
    );

    var icc_bytes: ?[]u8 = null;
    defer if (icc_bytes) |b| allocator.free(b);
    // For PNG output the codestream's color declaration tags the file:
    // pass icc_out/color_out unconditionally (both cheap).
    var ce_out: jxl.header.color.ColorEncoding = .{};
    var img = try jxl.codec.decoder.decode(
        allocator,
        input,
        .{
            .icc_out = if (icc_path != null or hasPngExtension(positional[1])) &icc_bytes else null,
            .color_out = if (hasPngExtension(positional[1])) &ce_out else null,
            .prefer_linear_float = linear,
        },
    );
    // The whole-file input is dead from here on; release it before the
    // output stage allocates.
    allocator.free(input);
    defer img.deinit();

    if (icc_path) |path| {
        if (icc_bytes) |b| {
            const icc_file = try std.Io.Dir.cwd().createFile(
                io,
                path,
                .{},
            );
            defer icc_file.close(io);
            try icc_file.writeStreamingAll(io, b);
            try stderr.print(
                "icc: {d} bytes -> {s}\n",
                .{ b.len, path },
            );
        } else {
            try stderr.print("icc: none embedded\n", .{});
        }
    }

    if (hasPngExtension(positional[1])) {
        switch (img) {
            .float => {
                try stderr.print(
                    "error: {s}: PNG cannot carry float samples; use a .pfm output name (or --linear)\n",
                    .{positional[1]},
                );
                try stderr.flush();
                return error.FloatPngOutput;
            },
            .int => |*pb| {
                const out_color = jxl.png.pngColorFromJxl(&ce_out, icc_bytes);
                if (ce_out.want_icc and icc_bytes != null and out_color != .icc) {
                    try stderr.print(
                        "warning: embedded ICC profile is not a PNG-serializable matrix/TRC profile; tagging sRGB instead\n",
                        .{},
                    );
                    try stderr.flush();
                }
                const out_file = try std.Io.Dir.cwd().createFile(
                    io,
                    positional[1],
                    .{},
                );
                defer out_file.close(io);
                var out_file_buf: [64 * 1024]u8 = undefined;
                var out_writer = out_file.writer(io, &out_file_buf);
                try jxl.png.write(allocator, &out_writer.interface, pb, out_color);
                try out_writer.interface.flush();
                const out_stat = std.Io.Dir.cwd().statFile(io, positional[1], .{}) catch null;
                try stderr.print(
                    "{s}: {d}x{d} {d}-bit{s}{s} -> {s}: {d} bytes\n",
                    .{
                        positional[0],
                        pb.xsize,
                        pb.ysize,
                        pb.bitdepth,
                        if (pb.has_alpha) "+alpha" else "",
                        switch (out_color) {
                            .icc => " +icc",
                            .cicp => " +cicp",
                            .srgb => " +srgb",
                            .gamma_chromaticities => " +gAMA/cHRM",
                            .none => "",
                        },
                        positional[1],
                        if (out_stat) |st| st.size else 0,
                    },
                );
            },
        }
        return;
    }

    switch (img) {
        .int => |*pb| {
            const out_bytes = try jxl.pnm.write(allocator, pb);
            defer allocator.free(out_bytes);
            const file = try std.Io.Dir.cwd().createFile(
                io,
                positional[1],
                .{},
            );
            defer file.close(io);
            try file.writeStreamingAll(io, out_bytes);
            try stderr.print(
                "{s}: {d}x{d} {d}-bit{s} -> {s}: {d} bytes\n",
                .{
                    positional[0],
                    pb.xsize,
                    pb.ysize,
                    pb.bitdepth,
                    if (pb.has_alpha) "+alpha" else "",
                    positional[1],
                    out_bytes.len,
                },
            );
        },
        .float => |*fb| {
            const out_bytes = try jxl.pnm.writeFloat(
                allocator,
                fb,
            );
            defer allocator.free(out_bytes);
            const file = try std.Io.Dir.cwd().createFile(
                io,
                positional[1],
                .{},
            );
            defer file.close(io);
            try file.writeStreamingAll(io, out_bytes);
            try stderr.print(
                "{s}: {d}x{d} float{d} (exp {d}) -> {s}: {d} bytes\n",
                .{
                    positional[0],
                    fb.xsize,
                    fb.ysize,
                    fb.bits_per_sample,
                    fb.exponent_bits_per_sample,
                    positional[1],
                    out_bytes.len,
                },
            );
        },
    }
}

/// True when the output name requests PNG (the .png extension, like cjxl
/// picking its format by extension).
fn hasPngExtension(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".png");
}

/// Decodes an animation into per-frame PAM files `<out_prefix>_NNNN.pam`
/// plus a `<out_prefix>.frames.txt` sidecar with one duration_ms per line.
/// Usage: jxltool decode-anim <in.jxl> <out_prefix> [--dump-icc <file.icc>]
fn decodeAnimCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stderr: *std.Io.Writer,
) !void {
    var icc_path: ?[]const u8 = null;
    var positional: [2][]const u8 = undefined;
    var num_positional: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--dump-icc")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            icc_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.UnknownOption;
        } else {
            if (num_positional >= 2) return error.TooManyArguments;
            positional[num_positional] = arg;
            num_positional += 1;
        }
    }
    if (num_positional != 2) return error.MissingArguments;

    const input = try std.Io.Dir.cwd().readFileAlloc(
        io,
        positional[0],
        allocator,
        .limited(1 << 31),
    );
    defer allocator.free(input);

    var icc_bytes: ?[]u8 = null;
    defer if (icc_bytes) |b| allocator.free(b);
    var anim = try jxl.codec.animation.decodeAnimation(
        allocator,
        input,
        .{
            .icc_out = if (icc_path != null) &icc_bytes else null,
        },
    );
    defer anim.deinit();

    if (icc_path) |path| {
        if (icc_bytes) |b| {
            const icc_file = try std.Io.Dir.cwd().createFile(
                io,
                path,
                .{},
            );
            defer icc_file.close(io);
            try icc_file.writeStreamingAll(io, b);
            try stderr.print(
                "icc: {d} bytes -> {s}\n",
                .{ b.len, path },
            );
        } else {
            try stderr.print("icc: none embedded\n", .{});
        }
    }

    var sidecar: std.ArrayList(u8) = .empty;
    defer sidecar.deinit(allocator);
    for (anim.frames.items, 0..) |*f, idx| {
        var name_buf: [512]u8 = undefined;
        const name = try std.fmt.bufPrint(
            &name_buf,
            "{s}_{d:0>4}.pam",
            .{ positional[1], idx },
        );
        const out_bytes = try jxl.pnm.write(
            allocator,
            &f.pixels,
        );
        defer allocator.free(out_bytes);
        const file = try std.Io.Dir.cwd().createFile(
            io,
            name,
            .{},
        );
        defer file.close(io);
        try file.writeStreamingAll(io, out_bytes);
        const dur = anim.frameDurationMs(idx);
        const dur_line = try std.fmt.allocPrint(
            allocator,
            "{d:.3}\n",
            .{dur},
        );
        defer allocator.free(dur_line);
        try sidecar.appendSlice(allocator, dur_line);
        try stderr.print(
            "frame {d}: {d}x{d} {d}-bit{s} duration {d:.3} ms -> {s}\n",
            .{
                idx,
                f.pixels.xsize,
                f.pixels.ysize,
                f.pixels.bitdepth,
                if (f.pixels.has_alpha) "+alpha" else "",
                dur,
                name,
            },
        );
    }
    var sidecar_name_buf: [512]u8 = undefined;
    const sidecar_name = try std.fmt.bufPrint(
        &sidecar_name_buf,
        "{s}.frames.txt",
        .{positional[1]},
    );
    const sf = try std.Io.Dir.cwd().createFile(
        io,
        sidecar_name,
        .{},
    );
    defer sf.close(io);
    try sf.writeStreamingAll(io, sidecar.items);
    try stderr.print(
        "{s}: {d} frames, tps {d}/{d}, loops {d}\n",
        .{
            positional[0],
            anim.frames.items.len,
            anim.tps_numerator,
            anim.tps_denominator,
            anim.num_loops,
        },
    );
}

/// Encodes a sequence of PNM/PAM frames into an animation.
/// Usage: jxltool encode-anim <out.jxl> <f1.pnm> [f2.pnm ...] [--duration-ms N]
///        [--loops N] [--group-size-shift N] [--responsive 0|1] [--progressive] [encode opts]
fn encodeAnimCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stderr: *std.Io.Writer,
) !void {
    var duration_ms: u32 = 100;
    var loops: u32 = 0;
    var group_size_shift: u32 = 1;
    var responsive = false;
    var progressive = false;
    var colorspace: i32 = -1;
    var palette_colors: i32 = 1 << 10;
    var channel_colors_global_percent: f32 = 95.0;
    var channel_colors_group_percent: f32 = 80.0;
    var effort: u32 = 7;
    var group_order = false;
    var patches: jxl.patches.enc_patches.PatchOverride = .default;
    var inputs: std.ArrayList([]const u8) = .empty;
    defer inputs.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--duration-ms")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            duration_ms = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--loops")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            loops = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--group-size-shift")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            group_size_shift = try std.fmt.parseInt(
                u32,
                args[i],
                10,
            );
        } else if (std.mem.eql(u8, arg, "--effort") or
            std.mem.eql(u8, arg, "-e"))
        {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            effort = try std.fmt.parseInt(u32, args[i], 10);
            // Animations are integer-modular only and stay at efforts
            // 1..10 (the kTectonicPlate attempt matrix is not ported
            // for frame sequences).
            if (effort < 1 or effort > 10) return error.InvalidEffort;
        } else if (std.mem.eql(u8, arg, "--group-order") or
            std.mem.eql(u8, arg, "--centerfirst"))
        {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            const v = try std.fmt.parseInt(i32, args[i], 10);
            if (v != 0 and v != 1) return error.InvalidGroupOrder;
            group_order = v == 1;
        } else if (std.mem.eql(u8, arg, "--responsive")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            responsive = try std.fmt.parseInt(
                u32,
                args[i],
                10,
            ) != 0;
        } else if (std.mem.eql(u8, arg, "--progressive") or
            std.mem.eql(u8, arg, "-p"))
        {
            progressive = true;
        } else if (std.mem.eql(u8, arg, "--colorspace")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            colorspace = try std.fmt.parseInt(i32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--palette-colors")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            palette_colors = try std.fmt.parseInt(
                i32,
                args[i],
                10,
            );
        } else if (std.mem.eql(
            u8,
            arg,
            "--channel-colors-global-pct",
        )) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            channel_colors_global_percent = try std.fmt.parseFloat(
                f32,
                args[i],
            );
        } else if (std.mem.eql(u8, arg, "--channel-colors-group-pct")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            channel_colors_group_percent = try std.fmt.parseFloat(
                f32,
                args[i],
            );
        } else if (std.mem.eql(u8, arg, "--patches") or
            std.mem.startsWith(u8, arg, "--patches="))
        {
            var v: i32 = undefined;
            if (std.mem.startsWith(u8, arg, "--patches=")) {
                v = std.fmt.parseInt(
                    i32,
                    arg["--patches=".len..],
                    10,
                ) catch return error.InvalidPatches;
            } else {
                i += 1;
                if (i >= args.len) return error.MissingArgument;
                v = std.fmt.parseInt(
                    i32,
                    args[i],
                    10,
                ) catch return error.InvalidPatches;
            }
            if (v < -1 or v > 1) return error.InvalidPatches;
            patches = if (v == 0) .off else if (v == 1) .on else .default;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.UnknownOption;
        } else {
            try inputs.append(allocator, arg);
        }
    }
    if (inputs.items.len < 2) return error.MissingArguments; // out.jxl + >=1 frame

    var frames: std.ArrayList(*jxl.codec.pixel.PixelBuffer) = .empty;
    defer {
        for (frames.items) |f| {
            f.deinit();
            allocator.destroy(f);
        }
        frames.deinit(allocator);
    }

    // PNG frames stream in with their color metadata; the first frame's
    // color plan tags the codestream (all frames share one header).
    var anim_icc: ?[]u8 = null;
    defer if (anim_icc) |b| allocator.free(b);
    var anim_encoding: ?jxl.header.color.ColorEncoding = null;
    for (inputs.items[1..]) |path| {
        const data = try std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            allocator,
            .limited(1 << 31),
        );
        defer allocator.free(data);
        const pb = try allocator.create(
            jxl.codec.pixel.PixelBuffer,
        );
        errdefer allocator.destroy(pb);
        if (jxl.png.isPng(data)) {
            var input: std.Io.Reader = .fixed(data);
            const src = try jxl.png.read(allocator, &input);
            pb.* = src.pixels;
            const plan = jxl.png.jxlColorPlan(pb.layout == .gray, src.color);
            if (frames.items.len == 0) {
                anim_icc = src.color.icc;
                anim_encoding = plan.encoding;
            } else {
                if (src.color.icc) |b| allocator.free(b);
                if (anim_icc != null or anim_encoding != null) {
                    try stderr.print(
                        "note: {s}: animation color metadata follows the first frame's\n",
                        .{path},
                    );
                    try stderr.flush();
                }
            }
        } else {
            pb.* = try jxl.pnm.read(allocator, data);
        }
        try frames.append(allocator, pb);
    }

    const durations = try allocator.alloc(u32, frames.items.len);
    defer allocator.free(durations);
    @memset(durations, duration_ms);

    var w = jxl.base.BitWriter.init(allocator);
    defer w.deinit();
    try jxl.codec.encoder.encodeAnimation(
        allocator,
        frames.items,
        .{
            .durations = durations,
            .num_loops = loops,
        },
        .{
            .group_size_shift = group_size_shift,
            .responsive = responsive,
            .progressive = progressive,
            .colorspace = colorspace,
            .palette_colors = palette_colors,
            .channel_colors_global_percent = channel_colors_global_percent,
            .channel_colors_group_percent = channel_colors_group_percent,
            .effort = effort,
            .patches = patches,
            .group_order = group_order,
            .icc = if (anim_icc) |b| b else &.{},
            .color_encoding = anim_encoding,
        },
        &w,
    );
    w.zeroPadToByte();
    const bytes = try w.takeBytes();
    defer allocator.free(bytes);

    const file = try std.Io.Dir.cwd().createFile(
        io,
        inputs.items[0],
        .{},
    );
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    try stderr.print(
        "{d} frames ({d}x{d} {d}-bit{s}) -> {s}: {d} bytes\n",
        .{
            frames.items.len,
            frames.items[0].xsize,
            frames.items[0].ysize,
            frames.items[0].bitdepth,
            if (frames.items[0].has_alpha) "+alpha" else "",
            inputs.items[0],
            bytes.len,
        },
    );
}
