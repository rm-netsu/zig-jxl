const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // bitio: shared bit-level I/O primitives (accumulator mechanics).
    const bitio_dep = b.dependency("bitio", .{});
    const bitio_mod = bitio_dep.module("bitio");

    const lib_mod = b.addModule("jxl-bits", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_mod.addImport("bitio", bitio_mod);

    const lib = b.addLibrary(.{
        .name = "jxl-bits",
        .root_module = lib_mod,
    });
    b.installArtifact(lib);

    const lib_tests = b.addTest(.{ .root_module = lib_mod });
    const run_lib_tests = b.addRunArtifact(lib_tests);
    const test_step = b.step("test", "Run jxl-bits tests");
    test_step.dependOn(&run_lib_tests.step);
}
