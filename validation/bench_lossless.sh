#!/bin/bash
# Lossless compression benchmark against reference cjxl (libjxl).
#
# Encodes every PNG of a sample directory with both jxltool and cjxl at
# the requested efforts, then verifies every output decodes back to the
# source pixels. Prints a per-image size table.
#
# Usage: bench_lossless.sh <data-dir> <work-dir> [efforts...]
#   data-dir: directory of source .png files
#   work-dir: where outputs and RESULTS files are written
#   efforts:  list of cjxl -e values (default: 7 9 10)
#
# Requirements: libjxl v0.12 cjxl/djxl on PATH (or set CJXL/DJXL),
# python3 with Pillow for the pixel-exactness check.
set -u
DATA=${1:?usage: bench_lossless.sh <data-dir> <work-dir> [efforts...]}
WORK=${2:?usage: bench_lossless.sh <data-dir> <work-dir> [efforts...]}
shift 2
EFFORTS=${@:-7 9 10}
CJXL=${CJXL:-cjxl}
DJXL=${DJXL:-djxl}
TOOL=${TOOL:-"$(dirname "$0")/../zig-out/bin/jxltool"}

mkdir -p "$WORK"
for e in $EFFORTS; do
  echo "== jxltool -e $e =="
  for f in "$DATA"/*.png; do
    base=$(basename "$f" .png)
    $TOOL encode "$f" "$WORK/ours_e${e}_$base.jxl" -e "$e" 2>/dev/null
    sz=$(stat -c%s "$WORK/ours_e${e}_$base.jxl" 2>/dev/null || echo 0)
    echo "$base jxl=$sz"
  done
  echo "== cjxl -d 0 -e $e =="
  for f in "$DATA"/*.png; do
    base=$(basename "$f" .png)
    $CJXL "$f" "$WORK/cjxl_e${e}_$base.jxl" -d 0 -e "$e" 2>/dev/null
    sz=$(stat -c%s "$WORK/cjxl_e${e}_$base.jxl" 2>/dev/null || echo 0)
    echo "$base jxl=$sz"
  done
done

echo "== losslessness check (decode back, compare pixels) =="
python3 "$(dirname "$0")/verify_lossless.py" "$DATA" "$WORK"
