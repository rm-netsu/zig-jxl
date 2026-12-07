#!/bin/bash
# Round 13 — varblocks (all AC strategies, the "DCT-8 only" restriction
# lifted): default cjxl lossy files decode, cross-validated against
# libjxl v0.12.0.
#
#  A. cjxl -d D (default effort, varblocks + adaptive quant + EPF on)
#     on 7 images (incl. multi-group 800x600, odd 99x77, 16-bit, gray)
#     -> port decode == djxl decode (linear PFM, float noise)
#  B. cjxl -d D -e 1..10 effort ladder -> port == djxl
#  C. cjxl -d D --epf 0..3 with varblocks -> port == djxl
#  D. cjxl -d D --resampling 2/4 + --photon_noise_iso (varblocks combine)
#     -> port == djxl
#  E. cjxl -d D --patches=1 (lossy patches + varblocks) -> port == djxl
#  G. streaming-API files (multi AC histogram sets, buffering=2; built
#     with make_streaming.c when a local libjxl build is present)
#     -> port == djxl
#  F. regression: the port's own -d D output still decodes via djxl
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
PORT="$ROOT/zig-out/bin/jxltool"
CJXL=${CJXL:-cjxl}
DJXL=${DJXL:-djxl}
PY=${PYTHON:-python3}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "FAIL - $1"; }

compare_pfm() { # <a.pfm> <b.pfm> <label>
  "$PY" - "$1" "$2" "$3" <<'EOF'
import struct, sys
def read_pfm(path):
    with open(path, 'rb') as f:
        data = f.read()
    parts = data.split(b'\n', 3)
    w, h = map(int, parts[1].split())
    vals = struct.unpack('>' + 'f' * (w*h*3), parts[3])
    rows = [vals[y*w*3:(y+1)*w*3] for y in range(h)]
    rows.reverse()
    return w, h, [v for row in rows for v in row]
wa, ha, a = read_pfm(sys.argv[1])
wb, hb, b = read_pfm(sys.argv[2])
assert (wa, ha) == (wb, hb), "size mismatch"
maxd = max(abs(va-vb) for va, vb in zip(a, b))
if maxd < 1e-4:
    print(f"ok   - {sys.argv[3]} (max diff {maxd:.2e})")
    sys.exit(0)
else:
    print(f"FAIL - {sys.argv[3]} (max diff {maxd:.2e})")
    sys.exit(1)
EOF
}

check() { # <jxl> <label>
  local jxl="$1" label="$2"
  if ! "$DJXL" "$jxl" "$TMP/ref.pfm" --color_space=RGB_D65_SRG_Rel_Lin > /dev/null 2>&1; then
    bad "$label (djxl failed)"; return
  fi
  if ! "$PORT" decode "$jxl" "$TMP/port.pfm" --linear > /dev/null 2>&1; then
    bad "$label (port decode failed)"; return
  fi
  if compare_pfm "$TMP/ref.pfm" "$TMP/port.pfm" "$label" > "$TMP/cmp.log" 2>&1; then
    ok; echo "$(tail -1 "$TMP/cmp.log")"
  else
    FAIL=$((FAIL+1)); echo "$(tail -1 "$TMP/cmp.log")"
  fi
}

# --- corpus ---
"$PY" - "$TMP" <<'EOF'
import math, random, sys
random.seed(42)
def w8(v): return max(0, min(255, int(v)))
# photo-like, multi-group
w, h = 800, 600
with open(f'{sys.argv[1]}/photo.ppm', 'wb') as f:
    f.write(f'P6\n{w} {h}\n255\n'.encode())
    for y in range(h):
        row = bytearray()
        for x in range(w):
            v = 120 + 60*math.sin(x/25) + 40*math.cos(y/17) + 20*math.sin((x+y)/13) + random.randint(-8, 8)
            row += bytes([w8(v), w8(90 + 70*math.sin(y/31) + 30*math.cos(x/9)), w8(200 - 50*math.sin((x+y)/40))])
        f.write(row)
# sharp edges + flat areas (drives AFV / 2x2 / 4x4 / large DCTs)
w, h = 512, 512
with open(f'{sys.argv[1]}/edges.ppm', 'wb') as f:
    f.write(f'P6\n{w} {h}\n255\n'.encode())
    for y in range(h):
        row = bytearray()
        for x in range(w):
            if (x // 64 + y // 64) % 2 == 0:
                row += b'\x40\x50\x60'
            else:
                row += bytes([min(255, 200 + (x % 17)), min(255, 190 + (y % 23)), 180])
        f.write(row)
# text-like (patches + varblocks)
w, h = 256, 256
with open(f'{sys.argv[1]}/text.ppm', 'wb') as f:
    f.write(f'P6\n{w} {h}\n255\n'.encode())
    for y in range(h):
        row = bytearray()
        for x in range(w):
            on = ((x % 32) < 16 and (y % 32) < 12) or ((x % 64) in range(28, 36) and (y % 96) in range(20, 70))
            row += (b'\x10\x20\x30' if on else b'\xe0\xe8\xf0')
        f.write(row)
# odd size
w, h = 99, 77
with open(f'{sys.argv[1]}/odd.ppm', 'wb') as f:
    f.write(f'P6\n{w} {h}\n255\n'.encode())
    for y in range(h):
        row = bytearray()
        for x in range(w):
            row += bytes([w8(x*2.6 + y), w8(y*3.3), w8((x*x + y) % 256)])
        f.write(row)
# gray
w, h = 300, 200
with open(f'{sys.argv[1]}/gray.pgm', 'wb') as f:
    f.write(f'P5\n{w} {h}\n255\n'.encode())
    for y in range(h):
        row = bytearray()
        for x in range(w):
            row.append(w8(128 + 60*math.sin(x/19) + 40*math.cos(y/11)))
        f.write(row)
# 16-bit
import struct
w, h = 256, 256
with open(f'{sys.argv[1]}/deep.ppm', 'wb') as f:
    f.write(f'P6\n{w} {h}\n65535\n'.encode())
    for y in range(h):
        row = bytearray()
        for x in range(w):
            row += struct.pack('>HHH', (x*257 + y) % 65536, (y*257), ((x*x) % 65536))
        f.write(row)
# big smooth gradient (large varblocks)
w, h = 640, 480
with open(f'{sys.argv[1]}/smooth.ppm', 'wb') as f:
    f.write(f'P6\n{w} {h}\n255\n'.encode())
    for y in range(h):
        row = bytearray()
        for x in range(w):
            row += bytes([w8(x*0.4), w8(y*0.53), w8(128 + 60*math.sin((x+y)/60))])
        f.write(row)
print("corpus ready")
EOF

IMAGES="photo edges text odd gray deep smooth"
CORPUS=""
for img in $IMAGES; do
  case $img in gray) CORPUS="$CORPUS $TMP/gray.pgm";; *) CORPUS="$CORPUS $TMP/$img.ppm";; esac
done

echo "== A: default-effort varblock decodes (distances x corpus) =="
for d in 0.5 1 2 5; do
  for img in $CORPUS; do
    base=$(basename "$img" | cut -d. -f1)
    "$CJXL" "$img" "$TMP/a.jxl" -d "$d" > /dev/null 2>&1 || { bad "A: cjxl -d $d $base"; continue; }
    check "$TMP/a.jxl" "A: -d $d $base"
  done
done

echo "== B: effort ladder with varblocks =="
for e in 1 2 3 5 7 9 10; do
  for img in "$TMP/photo.ppm" "$TMP/edges.ppm"; do
    base=$(basename "$img" | cut -d. -f1)
    "$CJXL" "$img" "$TMP/b.jxl" -d 1 -e "$e" > /dev/null 2>&1 || { bad "B: cjxl -e $e $base"; continue; }
    check "$TMP/b.jxl" "B: -d 1 -e $e $base"
  done
done

echo "== C: EPF levels with varblocks =="
for epf in 0 1 2 3; do
  "$CJXL" "$TMP/photo.ppm" "$TMP/c.jxl" -d 1 --epf "$epf" > /dev/null 2>&1
  check "$TMP/c.jxl" "C: --epf $epf photo"
done

echo "== D: resampling + noise + varblocks =="
for opt in "--resampling 2" "--resampling 4 --epf 2" "--photon_noise_iso 3200" "--resampling 2 --photon_noise_iso 400 --epf 3"; do
  "$CJXL" "$TMP/photo.ppm" "$TMP/d.jxl" -d 1 $opt > /dev/null 2>&1
  check "$TMP/d.jxl" "D: $opt"
done
"$CJXL" "$TMP/odd.ppm" "$TMP/d2.jxl" -d 1 --resampling 2 > /dev/null 2>&1
check "$TMP/d2.jxl" "D: --resampling 2 odd"

echo "== E: lossy patches + varblocks =="
"$CJXL" "$TMP/text.ppm" "$TMP/e.jxl" -d 1 --patches=1 > /dev/null 2>&1
check "$TMP/e.jxl" "E: --patches=1 text"

echo "== G: streaming API (multi AC histogram sets, buffering=2) =="
if command -v g++ > /dev/null 2>&1; then
  if [ -f /tmp/libjxl-clone/build/lib/libjxl.so ]; then
    if g++ -O2 -o "$TMP/make_streaming" "$ROOT/validation/make_streaming.c" \
        -I/tmp/libjxl-clone/lib/include -I/tmp/libjxl-clone/build/lib/include \
        -L/tmp/libjxl-clone/build/lib -ljxl \
        -Wl,-rpath,/tmp/libjxl-clone/build/lib 2>/dev/null; then
      "$TMP/make_streaming" "$TMP/streaming.jxl" 2 7 > /dev/null 2>&1
      check "$TMP/streaming.jxl" "G: streaming multi-histogram (buffering=2)"
      "$TMP/make_streaming" "$TMP/streaming2.jxl" 2 9 > /dev/null 2>&1
      check "$TMP/streaming2.jxl" "G: streaming multi-histogram e9"
    fi
  fi
fi

echo "== F: port's own -d output still djxl-valid (regression) =="
"$PORT" encode "$TMP/photo.ppm" "$TMP/f.jxl" -d 1 > /dev/null 2>&1
if "$DJXL" "$TMP/f.jxl" "$TMP/f_ref.pfm" --color_space=RGB_D65_SRG_Rel_Lin > /dev/null 2>&1; then
  ok; echo "ok   - F: port -d 1 -> djxl decodes"
else
  bad "F: port -d 1 -> djxl rejects"
fi
"$PORT" decode "$TMP/f.jxl" "$TMP/f_port.pfm" --linear > /dev/null 2>&1
if compare_pfm "$TMP/f_ref.pfm" "$TMP/f_port.pfm" "F: port -d 1 self roundtrip" > "$TMP/cmp.log" 2>&1; then
  ok; echo "$(tail -1 "$TMP/cmp.log")"
else
  FAIL=$((FAIL+1)); echo "$(tail -1 "$TMP/cmp.log")"
fi

echo
echo "== summary: $PASS pass, $FAIL fail =="
[ "$FAIL" -eq 0 ]
