#!/bin/bash
# External cross-validation of the progressive-lossy round (libjxl v0.12.0):
#   - kDCFrame / kUseDcFrame (cjxl --progressive_dc 1|2, implied by -p)
#   - multi-pass AC (cjxl -p = progressive_ac 3-pass, --qprogressive_ac 2-pass)
# Both directions:
#   A. cjxl progressive-lossy files -> port decode == djxl decode (linear PFM)
#   B. port-encoded progressive files -> djxl decode == port decode
#   C. regressions: plain lossy (single pass, no DC frame) both ways
#
# Environment: CJXL/DJXL/PORT/PYTHON overrides; writes to a temp dir.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
PORT=${PORT:-$ROOT/zig-out/bin/jxltool}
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

# decode-direction check: <jxl> <label>
check_decode() {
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

# encode-direction check: <ppm> <port-args...> -- <label>
check_encode() {
  local img="$1"; shift
  local label="$1"; shift
  if ! "$PORT" encode "$img" "$TMP/enc.jxl" "$@" > /dev/null 2>&1; then
    bad "$label (port encode failed)"; return
  fi
  if ! "$DJXL" "$TMP/enc.jxl" "$TMP/ref.pfm" --color_space=RGB_D65_SRG_Rel_Lin > /dev/null 2>&1; then
    bad "$label (djxl rejected the port's file)"; return
  fi
  if ! "$PORT" decode "$TMP/enc.jxl" "$TMP/port.pfm" --linear > /dev/null 2>&1; then
    bad "$label (port self-decode failed)"; return
  fi
  if compare_pfm "$TMP/ref.pfm" "$TMP/port.pfm" "$label" > "$TMP/cmp.log" 2>&1; then
    ok; echo "$(tail -1 "$TMP/cmp.log") ($(stat -c%s "$TMP/enc.jxl") B)"
  else
    FAIL=$((FAIL+1)); echo "$(tail -1 "$TMP/cmp.log")"
  fi
}

# --- corpus ---
"$PY" - "$TMP" <<'EOF'
import math, random, sys
random.seed(42)
def w8(v): return max(0, min(255, int(v)))
out = sys.argv[1]
# photo-like, multi-group
w, h = 800, 600
with open(f'{out}/photo.ppm', 'wb') as f:
    f.write(f'P6\n{w} {h}\n255\n'.encode())
    for y in range(h):
        row = bytearray()
        for x in range(w):
            row += bytes((w8(60+40*math.sin(x*0.05)+20*math.sin(y*0.03)),
                          w8(90+30*math.cos(x*0.03+y*0.02)),
                          w8(50+35*math.sin((x+y)*0.01))))
        f.write(row)
# edges / text-like
w, h = 512, 384
with open(f'{out}/edges.ppm', 'wb') as f:
    f.write(f'P6\n{w} {h}\n255\n'.encode())
    for y in range(h):
        row = bytearray()
        for x in range(w):
            v = 255 if ((x // 16 + y // 16) % 2 == 0) else 0
            row += bytes((v, v, v))
        f.write(row)
# small odd
w, h = 77, 50
with open(f'{out}/odd.ppm', 'wb') as f:
    f.write(f'P6\n{w} {h}\n255\n'.encode())
    for y in range(h):
        row = bytearray()
        for x in range(w):
            row += bytes((random.randrange(256), random.randrange(256), random.randrange(256)))
        f.write(row)
# 16-bit
w, h = 200, 150
with open(f'{out}/rgb16.ppm', 'wb') as f:
    f.write(f'P6\n{w} {h}\n65535\n'.encode())
    for y in range(h):
        row = bytearray()
        for x in range(w):
            for c in range(3):
                v = (x * 321 + y * 197 + c * 55) % 65536
                row += v.to_bytes(2, 'big')
        f.write(row)
print("corpus done")
EOF

echo "--- A. cjxl progressive-lossy -> port == djxl ---"
for img in photo edges odd; do
  for opts in "-d 1 -p" "-d 1 --progressive_dc 1" "-d 1 --progressive_dc 2" \
              "-d 1 --qprogressive_ac" "-d 1 --progressive_ac" \
              "-d 0.5 -p" "-d 3 -p" "-d 1 -p --epf 2" "-d 1 -p -e 1" "-d 1 -p -e 10"; do
    lbl=$(echo "$img $opts" | tr -d "'")
    if "$CJXL" "$TMP/$img.ppm" "$TMP/c.jxl" $opts > /dev/null 2>&1; then
      check_decode "$TMP/c.jxl" "cjxl $img $opts"
    else
      bad "cjxl $img $opts (cjxl failed)"
    fi
  done
done
# multi-DC-group geometry (2200 px wide -> 2x2 DC groups of the main frame,
# 2 groups in the DC frame itself)
"$PY" - "$TMP" <<'EOF2'
import math, sys
out = sys.argv[1]
w, h = 2200, 1600
with open(f'{out}/big.ppm', 'wb') as f:
    f.write(f'P6\n{w} {h}\n255\n'.encode())
    for y in range(h):
        row = bytearray()
        for x in range(w):
            row += bytes((int(120+80*math.sin(x*0.01)),
                          int(100+60*math.cos(y*0.013)),
                          int(90+70*math.sin((x+y)*0.007))))
        f.write(row)
print("big done")
EOF2
for opts in "-d 1 -p" "-d 1 --progressive_dc 2"; do
  lbl=$(echo "big $opts" | tr -d "'")
  if "$CJXL" "$TMP/big.ppm" "$TMP/c.jxl" $opts > /dev/null 2>&1; then
    check_decode "$TMP/c.jxl" "cjxl $lbl"
  else
    bad "cjxl $lbl (cjxl failed)"
  fi
done
# (level-2 DC frames are decode-only in the port's encoder)
check_encode "$TMP/big.ppm" "port big -d 1 -p" "-d" "1" "-p"
# extreme distances on the port side
for d in 0.3 15; do
  check_encode "$TMP/big.ppm" "port big -d $d -p" "-d" "$d" "-p"
done
# patches + progressive (a combination cjxl -p avoids by disabling
# patches, but a valid codestream shape)
check_encode "$TMP/big.ppm" "port big -d 1 -p --patches 1" "-d" "1" "-p" "--patches" "1"

# 16-bit + combos on one geometry
for opts in "-d 1 -p" "-d 1 --progressive_dc 2" "-d 1 -p --resampling 2" "-d 1 -p --photon_noise_iso 100" "-d 1 -p --patches=1"; do
  lbl=$(echo "rgb16 $opts" | tr -d "'")
  if "$CJXL" "$TMP/rgb16.ppm" "$TMP/c.jxl" $opts > /dev/null 2>&1; then
    check_decode "$TMP/c.jxl" "cjxl $lbl"
  else
    bad "cjxl $lbl (cjxl failed)"
  fi
done

echo "--- B. port encode -> djxl == port ---"
for img in photo edges odd rgb16; do
  for opts in "-d 1 --progressive-dc 1" "-d 1 -p" "-d 1 --qprogressive-ac" \
              "-d 1 --progressive-ac" "-d 1 -p --epf 2" "-d 1 -p --photon-noise 100" \
              "-d 1 -p --group-order 1" "-d 2 -p"; do
    lbl=$(echo "$img $opts" | tr -d "'")
    check_encode "$TMP/$img.ppm" "port $lbl" $opts
  done
done

echo "--- C. regressions ---"
for img in photo odd; do
  for opts in "-d 1" "-d 1 --epf 3" "-d 1 --resampling 2"; do
    lbl=$(echo "$img $opts" | tr -d "'")
    if "$CJXL" "$TMP/$img.ppm" "$TMP/c.jxl" $opts > /dev/null 2>&1; then
      check_decode "$TMP/c.jxl" "regress cjxl $lbl"
    else
      bad "regress cjxl $lbl (cjxl failed)"
    fi
    check_encode "$TMP/$img.ppm" "regress port $lbl" $opts
  done
done

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
