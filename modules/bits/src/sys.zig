//! Cross-platform system queries for the `--timing` instrumentation,
//! plus the build-time master switch (`instrumentation` below) that
//! every probe site in every jxl package reads.
//!
//! The timing profile (stage clocks, RSS probes, the memtrace log) used
//! to issue raw Linux syscalls from four separate copies (the codec
//! layer, the modular stream, the MA-tree training and the entropy
//! histograms), which does not even compile on Windows — `std.posix`
//! file calls are `@compileError` there — while the `clock_gettime`
//! copies would trap at runtime wherever they did compile. This module is
//! now the single place that talks to the OS: one implementation per
//! supported platform, a degenerate fallback elsewhere, shared by every
//! package that carries timing probes (entropy, modular, the codec
//! layer all import jxl-bits).
//!
//! The probes deliberately stay context-free: the 0.16 `std.Io` file API
//! needs a threaded `Io` instance that is not threaded down to these
//! depths, so Linux keeps using raw syscalls.

const std = @import("std");
const builtin = @import("builtin");

// ---------------------------------------------------------------------------
// Build-time master switch
// ---------------------------------------------------------------------------

/// Whether the debug-instrumentation family (the `--timing` stage clocks,
/// the RSS/memtrace reports, the `--profile` sampler, the fill tracer)
/// exists at all in this compilation.
///
/// The switch is a *root-declaration convention* (the same mechanism
/// `std.Options` uses): every probe site in every package reads it through
/// `@import("root")`, so the *root of the final compilation* decides for
/// the whole module graph:
///
/// - `jxltool` (the CLI): `src/main.zig` re-exports the `-Dinstrumentation`
///   build option here.
/// - the library's own `zig build test`: `src/root.zig` does the same.
/// - a downstream consumer: declare `pub const jxl_instrumentation =
///   true;` (or `= false;`) in your own root file to pick the form for
///   every jxl-* package you depend on — no build plumbing needed.
/// - absent: defaults to disabled — instrumentation is opt-in. (The
///   convention debuted 2026-12-28 defaulting to enabled, the historical
///   behavior; flipped to disabled the same day: a plain build of
///   anything should be the lean form.)
///
/// Sites gate on it with a leading comptime branch (`if (!sys.
/// instrumentation) return …;`), so in a disabled build the probe bodies
/// are not even analyzed — no clocks, no syscalls, no log strings, no
/// counters — and the `timingOn()` accessors (the runtime `--timing`
/// switch ANDed with this constant) fold to comptime false.
pub const instrumentation: bool = blk: {
    const root = @import("root");
    break :blk if (@hasDecl(root, "jxl_instrumentation")) root.jxl_instrumentation else false;
};

/// Monotonic nanoseconds since an arbitrary epoch; for deltas only.
/// Comptime stub (0) when instrumentation is compiled out.
pub fn monotonicNs() u64 {
    if (!instrumentation) return 0;
    switch (builtin.os.tag) {
        .linux => {
            var ts: std.os.linux.timespec = undefined;
            _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.MONOTONIC, &ts);
            return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
        },
        .windows => {
            // The ntdll Rtl* pair is what kernel32's QueryPerformanceCounter
            // / -Frequency forward to; std itself uses it for its clocks.
            // The frequency is constant for the process lifetime, but it is
            // an ~ns-cheap global read — cheaper than caching it safely.
            var counter: std.os.windows.LARGE_INTEGER = undefined;
            var freq: std.os.windows.LARGE_INTEGER = undefined;
            if (!std.os.windows.ntdll.RtlQueryPerformanceCounter(&counter).toBool()) return 0;
            if (!std.os.windows.ntdll.RtlQueryPerformanceFrequency(&freq).toBool()) return 0;
            if (counter < 0 or freq <= 0) return 0;
            const ns128 = @divTrunc(@as(u128, @intCast(counter)) * std.time.ns_per_s, @as(u128, @intCast(freq)));
            return @intCast(ns128);
        },
        // Degenerate elsewhere: stage deltas collapse to 0 ms instead of
        // breaking the build. Platforms get a real port when they need one.
        else => return 0,
    }
}

/// Peak resident set (high-water mark) in bytes; 0 when unavailable.
/// Comptime stub (0) when instrumentation is compiled out.
pub fn peakRssBytes() usize {
    if (!instrumentation) return 0;
    switch (builtin.os.tag) {
        .linux => {
            var buf: [2048]u8 = undefined;
            const text = linuxReadSmallFile("/proc/self/status", &buf) orelse return 0;
            const needle = "VmHWM:";
            const idx = std.mem.indexOf(u8, text, needle) orelse return 0;
            var it = std.mem.tokenizeAny(u8, text[idx + needle.len ..], " \t\r\n");
            const kib = std.fmt.parseInt(usize, it.next() orelse return 0, 10) catch return 0;
            return kib * 1024;
        },
        .windows => {
            const pmc = windowsMemoryCounters() orelse return 0;
            return pmc.PeakWorkingSetSize;
        },
        else => return 0,
    }
}

/// Current resident set in bytes; 0 when unavailable.
/// Comptime stub (0) when instrumentation is compiled out.
pub fn rssBytes() usize {
    if (!instrumentation) return 0;
    switch (builtin.os.tag) {
        .linux => {
            // statm: size resident shared ... — resident is field 2, pages.
            var buf: [128]u8 = undefined;
            const text = linuxReadSmallFile("/proc/self/statm", &buf) orelse return 0;
            var it = std.mem.tokenizeScalar(u8, text, ' ');
            _ = it.next();
            const pages = std.fmt.parseInt(usize, it.next() orelse return 0, 10) catch return 0;
            return pages * std.heap.pageSize();
        },
        .windows => {
            const pmc = windowsMemoryCounters() orelse return 0;
            return pmc.WorkingSetSize;
        },
        else => return 0,
    }
}

/// Log channel for the `[mem]` reports. On Linux the lines go to
/// /tmp/zjxl-mem.log, kept open across reports: the CLI front-end and
/// `std.debug` share fd 2 with independent buffering, which interleaves
/// destructively, and the file keeps every line intact (and free of the
/// fill-trace spam). Elsewhere they print through `std.debug` — the same
/// channel the other `[timing]` lines use.
var log_fd: ?std.posix.fd_t = null;

pub fn logLine(line: []const u8) void {
    if (!instrumentation) return;
    switch (builtin.os.tag) {
        .linux => {
            if (log_fd == null) {
                log_fd = std.posix.openat(std.posix.AT.FDCWD, "/tmp/zjxl-mem.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644) catch null;
            }
            const fd = log_fd orelse return;
            _ = std.os.linux.write(fd, line.ptr, line.len);
        },
        // Windows has no /tmp, and no cheap way to open an NT-path file
        // without the threaded Io API; the lines go to stderr through
        // std.debug — the same channel the other [timing] lines use (the
        // CLI/std.debug interleave the Linux file avoids is tolerable
        // there because every [timing] line already shares that channel).
        .windows => std.debug.print("{s}", .{line}),
        else => std.debug.print("{s}", .{line}),
    }
}

/// Reads a small whole file (a /proc entry) via raw syscalls; null on
/// any failure. Open-per-probe: the probes run once per stage, so the
/// fd churn is noise, and there is no global fd state to keep
/// thread-safe (the fill lanes can reach `logLine`/probes in parallel).
fn linuxReadSmallFile(path: [:0]const u8, buf: []u8) ?[]u8 {
    const fd = std.os.linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (fd < 0) return null;
    defer _ = std.os.linux.close(@intCast(fd));
    const n = std.os.linux.read(@intCast(fd), buf.ptr, buf.len);
    if (n <= 0) return null;
    return buf[0..@intCast(n)];
}

// ---------------------------------------------------------------------
// Windows memory counters (psapi)
// ---------------------------------------------------------------------

// kernel32 exports the psapi entry points with a K32 prefix since
// Windows 7 (psapi.dll only forwards them); kernel32 is on every link
// line while psapi is not, so the K32 form needs no extra build wiring.
const PROCESS_MEMORY_COUNTERS = extern struct {
    cb: std.os.windows.DWORD,
    PageFaultCount: std.os.windows.DWORD,
    PeakWorkingSetSize: std.os.windows.SIZE_T,
    WorkingSetSize: std.os.windows.SIZE_T,
    QuotaPeakPagedPoolUsage: std.os.windows.SIZE_T,
    QuotaPagedPoolUsage: std.os.windows.SIZE_T,
    QuotaPeakNonPagedPoolUsage: std.os.windows.SIZE_T,
    QuotaNonPagedPoolUsage: std.os.windows.SIZE_T,
    PagefileUsage: std.os.windows.SIZE_T,
    PeakPagefileUsage: std.os.windows.SIZE_T,
};

extern "kernel32" fn K32GetProcessMemoryInfo(
    process: std.os.windows.HANDLE,
    counters: *PROCESS_MEMORY_COUNTERS,
    cb: std.os.windows.DWORD,
) callconv(.winapi) std.os.windows.BOOL;

fn windowsMemoryCounters() ?PROCESS_MEMORY_COUNTERS {
    var pmc: PROCESS_MEMORY_COUNTERS = undefined;
    pmc.cb = @sizeOf(PROCESS_MEMORY_COUNTERS);
    if (!K32GetProcessMemoryInfo(std.os.windows.GetCurrentProcess(), &pmc, @sizeOf(PROCESS_MEMORY_COUNTERS)).toBool()) return null;
    return pmc;
}

test {
    // Force analysis of the platform prongs on whatever OS runs the tests
    // (file-scope decls are otherwise lazy and would hide prong errors).
    _ = monotonicNs;
    _ = peakRssBytes;
    _ = rssBytes;
    _ = logLine;
}
