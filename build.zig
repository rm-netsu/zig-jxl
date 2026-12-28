const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Build-time master switch of the debug-instrumentation family (the
    // `--timing` stage clocks and RSS points, the `--memtrace` live-set
    // reports and big-alloc tracer, the `--profile` sampling profiler,
    // the fill tracer). Default: disabled — a plain `zig build` is the
    // lean form. With `-Dinstrumentation=true` the family is compiled in
    // and the CLI flags work; otherwise every probe site folds away at
    // comptime (see modules/bits/src/sys.zig: the root-declaration
    // lookup), the CLI rejects `--timing`/`--memtrace`/`--profile` with a
    // clear error, and the counting allocator is not mounted: no
    // clocks, no /tmp log files, no strings, no per-alloc counting
    // overhead. The produced codestreams are byte-identical.
    const instrumentation = b.option(
        bool,
        "instrumentation",
        "compile the debug instrumentation family (--timing/--memtrace/--profile) in (default: false)",
    ) orelse false;
    const build_options = b.addOptions();
    build_options.addOption(bool, "instrumentation", instrumentation);
    // One module instance shared by every import site (addOptions per
    // module would create a second module with the same generated file,
    // which Zig rejects: a file may belong to only one module).
    const build_options_mod = build_options.createModule();

    // jxl-bits: bit-level I/O (over bitio) and field coders (leaf package).
    const bits_dep = b.dependency("bits", .{
        .target = target,
        .optimize = optimize,
    });
    const bits_mod = bits_dep.module("jxl-bits");

    // jxl-entropy: ANS + prefix-coding stack (depends on jxl-bits).
    const entropy_dep = b.dependency("entropy", .{
        .target = target,
        .optimize = optimize,
    });
    const entropy_mod = entropy_dep.module("jxl-entropy");

    // jxl-modular: MA trees, predictors, transforms, group streams.
    const modular_dep = b.dependency("modular", .{
        .target = target,
        .optimize = optimize,
    });
    const modular_mod = modular_dep.module("jxl-modular");

    // jxl-headers: codestream headers + container + ICC (depends on
    // jxl-bits + jxl-entropy + brotli).
    const headers_dep = b.dependency("headers", .{
        .target = target,
        .optimize = optimize,
    });
    const headers_mod = headers_dep.module("jxl-headers");

    // jxl-patches: reference patches (depends on jxl-bits + jxl-entropy +
    // jxl-modular + jxl-headers).
    const patches_dep = b.dependency("patches", .{
        .target = target,
        .optimize = optimize,
    });
    const patches_mod = patches_dep.module("jxl-patches");

    // brotli-zig: full native Zig Brotli (RFC 7932) implementation, used for
    // the `jbrd` payload (real Brotli compression/decompression, replacing
    // the previous stored-meta-block-only stub).
    const brotli_dep = b.dependency("brotli", .{
        .target = target,
        .optimize = optimize,
    });
    const brotli_mod = brotli_dep.module("brotli");

    const bitio_dep = b.dependency("bitio", .{});
    const bitio_mod = bitio_dep.module("bitio");

    // zig-png: streaming PNG decode/encode (depends on zig-chroma for the
    // color metadata side).
    const png_dep = b.dependency("png", .{
        .target = target,
        .optimize = optimize,
    });
    const png_mod = png_dep.module("png");

    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_mod.addImport("bits", bits_mod);
    lib_mod.addImport("entropy", entropy_mod);
    lib_mod.addImport("modular", modular_mod);
    lib_mod.addImport("headers", headers_mod);
    lib_mod.addImport("patches", patches_mod);
    lib_mod.addImport("brotli", brotli_mod);
    lib_mod.addImport("bitio", bitio_mod);
    lib_mod.addImport("png", png_mod);
    // Drives the instrumentation master switch for compilations whose
    // root is src/root.zig (the library's own `zig build test`).
    lib_mod.addImport("jxl_build_options", build_options_mod);

    const lib = b.addLibrary(.{
        .name = "jxl",
        .root_module = lib_mod,
    });
    b.installArtifact(lib);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("jxl", lib_mod);
    exe_mod.addImport("brotli", brotli_mod);
    exe_mod.addImport("bitio", bitio_mod);
    exe_mod.addImport("png", png_mod);
    // The CLI root (src/main.zig) re-exports this as `jxl_instrumentation`,
    // which the bits.sys master-switch lookup reads through
    // `@import("root")` — for the whole module graph of the exe.
    exe_mod.addImport("jxl_build_options", build_options_mod);

    const exe = b.addExecutable(.{
        .name = "jxltool",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const dbg_mod = b.createModule(.{
        .root_source_file = b.path("src/debug_dump.zig"),
        .target = target,
        .optimize = optimize,
    });
    dbg_mod.addImport("jxl", lib_mod);
    dbg_mod.addImport("jxl_build_options", build_options_mod);
    const dbg_exe = b.addExecutable(.{
        .name = "jxldbg",
        .root_module = dbg_mod,
    });
    b.installArtifact(dbg_exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run jxltool");
    run_step.dependOn(&run_cmd.step);

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench_bitio.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_mod.addImport("jxl", lib_mod);
    bench_mod.addImport("bitio", bitio_mod);
    bench_mod.addImport("jxl_build_options", build_options_mod);
    const bench_exe = b.addExecutable(.{
        .name = "bench-bitio",
        .root_module = bench_mod,
    });
    const run_bench = b.addRunArtifact(bench_exe);
    const bench_step = b.step("bench-bitio", "Run bitio vs bit_io benchmark");
    bench_step.dependOn(&run_bench.step);

    const lib_tests = b.addTest(.{ .root_module = lib_mod });
    const run_lib_tests = b.addRunArtifact(lib_tests);
    const test_step = b.step("test", "Run library tests");
    test_step.dependOn(&run_lib_tests.step);
}
