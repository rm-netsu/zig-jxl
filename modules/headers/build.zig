const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const bits_mod = b.dependency("bits", .{
        .target = target,
        .optimize = optimize,
    }).module("jxl-bits");

    const entropy_mod = b.dependency("entropy", .{
        .target = target,
        .optimize = optimize,
    }).module("jxl-entropy");

    const brotli_dep = b.dependency("brotli", .{
        .target = target,
        .optimize = optimize,
    });

    const lib_mod = b.addModule("jxl-headers", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_mod.addImport("bits", bits_mod);
    lib_mod.addImport("entropy", entropy_mod);
    lib_mod.addImport("brotli", brotli_dep.module("brotli"));

    const lib = b.addLibrary(.{
        .name = "jxl-headers",
        .root_module = lib_mod,
    });
    b.installArtifact(lib);

    const lib_tests = b.addTest(.{ .root_module = lib_mod });
    const run_lib_tests = b.addRunArtifact(lib_tests);
    const test_step = b.step("test", "Run jxl-headers tests");
    test_step.dependOn(&run_lib_tests.step);
}
