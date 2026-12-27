# Windows port of the --timing instrumentation

*Round date: 2026-12-27. Follow-up to the same-day instrumentation rounds
(`devlog/2026-12-27-precise-training-reservations-instrumentation.md`):
the probes those rounds added were Linux-only, and a Windows build of the
CLI failed on them.*

## Goal

`zig build` on Windows must succeed, and the `--timing` profile it gates
should work there too, without changing anything observable on Linux.

## What actually broke (two classes, one visible)

The visible errors were the `fd_t = -1` sentinels (`memtrace.zig`,
`encoder.zig`): on Windows `std.posix.fd_t` is `HANDLE = *anyopaque`, so a
`comptime_int` initializer is a type error, and every decl referencing the
failed var goes quiet behind it. The invisible class was worse: the four
`clock_gettime`/`getrusage` copies (codec layer, modular stream, MA-tree
training, entropy histograms) *do* sema on a Windows target —
`std.os.linux` is importable everywhere — but their `syscall` instructions
are illegal there, so `--timing` would have trapped at runtime even where
the build survived. And under the fd fixes, the next tier would have been
`@compileError` on `std.posix.openat`/`read` (Windows is explicitly
unsupported there).

## What was done (two commits)

1. **`refactor(timing)`: hoist the OS probes into jxl-bits `sys`.** One new
   leaf module — `monotonicNs` / `peakRssBytes` / `rssBytes` / `logLine` —
   replacing four private copies with per-platform prongs; the /proc
   readers keep the raw-syscall shape (the 0.16 `std.Io` file API needs a
   threaded `Io` context that is not threaded down to these depths), and
   the open-per-probe form drops the cached global fd (thread-safety for
   free; probes are once-per-stage). jxl-bits is the one package every
   timing-bearing module already imports. Non-Linux platforms degenerate
   (0 / stderr) instead of failing the build.
2. **`feat(timing)`: the Windows prongs.** Clock via
   `ntdll.RtlQueryPerformanceCounter`/`-Frequency` (the pair kernel32's
   QueryPerformance* forward to; the same std uses internally); peak and
   current RSS via `kernel32!K32GetProcessMemoryInfo` — the K32-prefixed
   psapi export that lives in kernel32 since Windows 7, so no psapi link
   wiring; the memtrace `[mem]` lines go to stderr through `std.debug`,
   the channel every other `[timing]` line already uses.

## Verification

- Linux native: `zig build test` **205/205**; corpus outputs at effort 7
  **byte-identical, 7/7 images** (cmp against the previous round's
  artifacts); the `--timing` profile and `/tmp/zjxl-mem.log` lines intact.
- Cross `x86_64-windows-gnu`: full build+link, PE32+ produced, import
  table carries `K32GetProcessMemoryInfo`, `RtlQueryPerformanceCounter`,
  `RtlQueryPerformanceFrequency`.
- Cross `x86_64-windows-msvc`: full build+link as well (0.16 links the
  flavor without an MSVC installation).
- Runtime behavior of the Windows prongs is verified statically (imports,
  ABI via `callconv(.winapi)`) but not executed — no Windows host in the
  round's environment; first `jxltool --timing` run on Windows owns that
  confirmation.

## Research notes (measured and rejected this round)

- **A file for the Windows `[mem]` log** (NT-path `NtCreateFile`, matching
  the Linux /tmp file that keeps CLI/`std.debug` stderr interleaving out of
  the profile): needs OBJECT_ATTRIBUTES + UNICODE_STRING + a WTF-8→NT
  prefix conversion and an open handle kept thread-safe — real machinery
  for a debug-only channel. stderr shares the interleaving with the other
  `[timing]` lines anyway; rejected.
- **`GetProcessMemoryInfo` from psapi.dll**: same function, but psapi is
  not on zig's default link line while kernel32 is; the K32 export makes
  the extern zero-wiring.
- **Caching the QPC frequency**: it is constant for the process lifetime,
  but it is an ~ns global read through ntdll — caching safely (the fill
  lanes reach probes in parallel) costs more than re-reading; rejected.
