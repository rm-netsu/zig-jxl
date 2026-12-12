#!/usr/bin/env python3
"""Per-command peak RSS via os.wait4 (exact rusage per child), wall time.

Usage: bench_one.py <base|new>  — runs the lossless-path phases on the
benchmark corpus and prints TSV rows: variant, phase, seconds, peak RSS."""

import os
import sys
import time

NEW = os.environ.get("JXLTOOL",
    os.path.join(os.path.dirname(__file__), "..", "zig-out", "bin", "jxltool"))
BASE = os.environ.get("JXLTOOL_BASE", NEW)
WORK = "/tmp/pngbench"


def measure(label, cmd):
    t0 = time.monotonic()
    pid = os.fork()
    if pid == 0:
        # child: redirect stdout/stderr to files to keep the harness quiet
        devnull = os.open(os.devnull, os.O_WRONLY)
        os.dup2(devnull, 1)
        os.dup2(devnull, 2)
        os.execv(cmd[0], cmd)
        os._exit(127)
    _, status, ru = os.wait4(pid, 0)
    dt = time.monotonic() - t0
    if not (os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0):
        raise RuntimeError(f"{label} failed with {status}")
    print(f"{label}\t{dt:.2f}\t{ru.ru_maxrss / 1024:.0f}", flush=True)


def main():
    which = sys.argv[1]
    tool = BASE if which == "base" else NEW

    inp = os.path.join(WORK, "bench_rgb8.pnm")
    jxl = os.path.join(WORK, f"bench8_{which}.jxl")
    outp = os.path.join(WORK, f"bench8_{which}_out.pnm")
    measure(f"{which}\tpnm8-encode", [tool, "encode", inp, jxl])
    measure(f"{which}\tpnm8-decode", [tool, "decode", jxl, outp])

    inp16 = os.path.join(WORK, "bench_rgb16.pnm")
    jxl16 = os.path.join(WORK, f"bench16_{which}.jxl")
    outp16 = os.path.join(WORK, f"bench16_{which}_out.png")
    measure(f"{which}\tpnm16-encode", [tool, "encode", inp16, jxl16])
    if which == "base":
        measure(f"{which}\tpnm16-decode-pnm", [tool, "decode", jxl16, outp16 + ".pnm"])
    else:
        measure(f"{which}\tpnm16-decode-png", [tool, "decode", jxl16, outp16])

    if which == "new":
        inp_png = os.path.join(WORK, "bench_rgb8.png")
        jxl_png = os.path.join(WORK, "bench8_new_png.jxl")
        outp_png = os.path.join(WORK, "bench8_new_png_out.png")
        measure(f"{which}\tpng8-encode", [tool, "encode", inp_png, jxl_png])
        measure(f"{which}\tpng8-decode", [tool, "decode", jxl_png, outp_png])

    for name in (jxl, jxl16):
        print(f"{which}\tsize\t{name}\t{os.path.getsize(name)}", flush=True)


if __name__ == "__main__":
    main()
