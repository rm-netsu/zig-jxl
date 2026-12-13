#!/usr/bin/env python3
"""Verify lossless roundtrips of a benchmark work directory.

Two modes:
  verify_lossless.py <data-dir> <work-dir>  # every .jxl in work-dir
  verify_lossless.py <work-dir>             # single jxltool bench dir
                                            # (sources from data-dir arg)

Every .jxl is decoded with jxltool (and, if djxl is available, also with
djxl) back to PNG and compared byte-for-byte with the source pixels via
Pillow. Exit status is non-zero if any file fails."""
import os
import subprocess
import sys
from pathlib import Path

from PIL import Image

TOOL = os.environ.get(
    "TOOL", str(Path(__file__).resolve().parents[1] / "zig-out/bin/jxltool")
)
DJXL = os.environ.get("DJXL", "djxl")


def pixels_equal(a_path: Path, b_path: Path) -> tuple[bool, str]:
    a = Image.open(a_path)
    b = Image.open(b_path)
    if a.size != b.size:
        return False, f"size {a.size} != {b.size}"
    if a.mode != b.mode:
        b = b.convert(a.mode)
    return a.tobytes() == b.tobytes(), f"({a.mode} {a.size[0]}x{a.size[1]})"


def main() -> int:
    if len(sys.argv) == 3:
        data, work = Path(sys.argv[1]), Path(sys.argv[2])
    elif len(sys.argv) == 2:
        work = Path(sys.argv[1])
        data = Path("/home/z/my-project/upload/test-data")
    else:
        print(__doc__)
        return 2

    ok = True
    files = sorted(work.glob("*.jxl"))
    for jxl in files:
        base = jxl.stem
        # strip the ours_e7_ / cjxl_e9_ prefixes of the bench naming
        for prefix in ("ours_e7_", "ours_e8_", "ours_e9_", "ours_e10_",
                       "cjxl_e7_", "cjxl_e8_", "cjxl_e9_", "cjxl_e10_"):
            if base.startswith(prefix):
                base = base[len(prefix):]
                break
        src = data / (base + ".png")
        if not src.exists():
            print(f"SKIP {jxl.name}: no source {src}")
            continue
        # our decoder
        out = work / (jxl.name + ".ours.png")
        r = subprocess.run([TOOL, "decode", str(jxl), str(out)],
                           capture_output=True, text=True)
        if r.returncode != 0:
            print(f"FAIL decode(ours) {jxl.name}: {r.stderr.strip()[:120]}")
            ok = False
            continue
        same, info = pixels_equal(src, out)
        tag = "OK  " if same else "FAIL"
        print(f"{tag} {jxl.name}: ours {info}")
        ok = ok and same
        # reference decoder
        if DJXL and subprocess.run(["which", DJXL], capture_output=True).returncode == 0:
            out2 = work / (jxl.name + ".djxl.png")
            r = subprocess.run([DJXL, str(jxl), str(out2), "--quiet"],
                               capture_output=True, text=True)
            if r.returncode != 0:
                print(f"FAIL decode(djxl) {jxl.name}")
                ok = False
                continue
            same2, info2 = pixels_equal(src, out2)
            tag = "OK  " if same2 else "FAIL"
            print(f"{tag} {jxl.name}: djxl {info2}")
            ok = ok and same2
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
