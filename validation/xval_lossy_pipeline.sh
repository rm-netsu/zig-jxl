#!/bin/bash
# Round 12 — the VarDCT render-pipeline completion: EPF, VarDCT
# upsampling (--resampling) and noise synthesis (--photon_noise /
# kNoise), cross-validated against libjxl v0.12.0 in both directions.
#
#  A. cjxl -d D -e 1 --epf 1|2|3 (4 images incl. odd size)
#       -> port decode == djxl decode (linear PFM, float-noise level)
#  B. cjxl -d D -e 1 --resampling 2|4 [--epf 2] (incl. 99x77 odd size)
#       -> port decode == djxl decode
#  C. cjxl -d D -e 1 --photon_noise_iso 100|3200 [--epf 2]
#       -> port decode == djxl decode (the noise RNG stream parity:
#       xorshift128+ per 256x256 output-space tile)
#  D. port -d D --epf 0|1|2|3 -> port decode == djxl decode;
#     djxl output differs between epf levels (the filter is applied)
#  E. port -d D --resampling 2|4 [--epf] (incl. 16-bit, odd size)
#       -> port decode == djxl decode
#  F. port -d D --photon-noise ISO [--epf]
#       -> port decode == djxl decode
#  G. combined: port and cjxl -d D --epf 3 --resampling 2
#     --photon_noise_iso 400 on 512x384 multi-group
#       -> port decode == djxl decode
#  H. patches + EPF combo both directions
#  I. regression: plain -d D (no epf/noise/resampling) unchanged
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
ok()   { PASS=$((PASS+1)); echo "ok   - $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL - $1"; }

compare_pfm() { # <a.pfm> <b.pfm> <label>
  local _a="$1" _b="$2" _label="$3"
  "$PY" - "$_a" "$_b" "$_label" <<'EOF'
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
if (wa, ha) != (wb, hb):
    print("FAIL (size)"); sys.exit(1)
tol = 2e-5
mx = max(abs(x-y) for x, y in zip(a, b)) if a else 0.0
if mx <= tol:
    print("ok"); sys.exit(0)
rel = mx / (max(abs(v) for v in a) + 1e-30) if a else 0.0
if rel <= 3e-6:
    print("ok"); sys.exit(0)
print(f"maxdiff {mx:.3e} rel {rel:.1e}"); sys.exit(1)
EOF
  if [ $? -eq 0 ]; then ok "$_label"; else bad "$_label (maxdiff)"; fi
}

gen_images() {
  "$PY" - "$TMP" <<'EOF'
import sys, math, struct, random
tmp = sys.argv[1]
def ppm(path, w, h, fn, maxval=255):
    with open(path, 'wb') as f:
        f.write(f"P6\n{w} {h}\n{maxval}\n".encode())
        for y in range(h):
            for x in range(w):
                r, g, b = fn(x, y)
                if maxval == 255:
                    f.write(bytes([r, g, b]))
                else:
                    f.write(struct.pack('>HHH', r, g, b))
ppm(f"{tmp}/grad.ppm", 256, 256,
    lambda x, y: (int(120+100*math.sin(x/9.)), int(120+100*math.cos(y/7.)), (x*7+y*3) % 256))
def textlike(x, y):
    r = 255 if (x//8+y//5) % 3 == 0 else 40
    g = 255 if (y//9) % 2 == 0 else 60
    b = 200 if (x//11) % 2 == 0 else 30
    return (min(r, 255), min(g, 255), min(b, 255))
ppm(f"{tmp}/text.ppm", 256, 192, textlike)
random.seed(42)
ppm(f"{tmp}/photo.ppm", 320, 240,
    lambda x, y: (min(255, max(0, int(120+40*math.sin((x+y)/13.)))),
                  min(255, max(0, int(100+30*math.cos(x/6.)))),
                  min(255, max(0, int(150+50*math.sin(y/8.))))))
ppm(f"{tmp}/odd.ppm", 99, 77,
    lambda x, y: (int(120+100*math.sin(x/9.)), int(120+100*math.cos(y/7.)), (x*7+y*3) % 256))
ppm(f"{tmp}/big.ppm", 512, 384,
    lambda x, y: (min(255, max(0, int(120+60*math.sin(x/33.)+40*math.cos(y/21.)))),
                  min(255, max(0, int(120+40*math.cos((x+y)/17.)))),
                  min(255, max(0, int(150+50*math.sin((x*2-y)/40.))))))
with open(f"{tmp}/big16.ppm", 'wb') as f:
    f.write(f"P6\n512 384\n65535\n".encode())
    for y in range(384):
        for x in range(512):
            f.write(struct.pack('>HHH',
                int(20000+20000*math.sin(x/23.)),
                int(30000+15000*math.cos(y/17.)),
                (x*97+y*31) % 65536))
EOF
}

echo "== images =="
gen_images || { echo "image generation failed"; exit 1; }
IMAGES="grad text photo odd"

djxl_pfm() { # <in.jxl> <out.pfm>
  "$DJXL" "$1" "$2" --color_space=RGB_D65_SRG_Rel_Lin > /dev/null 2>&1
}

echo "== A: cjxl EPF 1..3 -> port == djxl =="
for img in $IMAGES; do
  for epf in 1 2 3; do
    f="$TMP/cj_${img}_e${epf}.jxl"
    "$CJXL" "$TMP/${img}.ppm" "$f" -d 1 -e 1 --epf $epf > /dev/null 2>&1
    djxl_pfm "$f" "$TMP/dj_${img}_e${epf}.pfm"
    "$PORT" decode "$f" "$TMP/port_${img}_e${epf}.pfm" --linear > /dev/null 2>&1
    compare_pfm "$TMP/dj_${img}_e${epf}.pfm" "$TMP/port_${img}_e${epf}.pfm" \
      "cj_epf${epf}_${img}"
  done
done

echo "== B: cjxl --resampling 2|4 (+epf) -> port == djxl =="
for img in grad text odd; do
  for rs in 2 4; do
    for epf in 0 2; do
      f="$TMP/cj_${img}_rs${rs}_e${epf}.jxl"
      "$CJXL" "$TMP/${img}.ppm" "$f" -d 1 -e 1 --epf $epf --resampling $rs > /dev/null 2>&1
      djxl_pfm "$f" "$TMP/dj_${img}_rs${rs}_e${epf}.pfm"
      "$PORT" decode "$f" "$TMP/port_${img}_rs${rs}_e${epf}.pfm" --linear > /dev/null 2>&1
      compare_pfm "$TMP/dj_${img}_rs${rs}_e${epf}.pfm" "$TMP/port_${img}_rs${rs}_e${epf}.pfm" \
        "cj_rs${rs}_epf${epf}_${img}"
    done
  done
done

echo "== C: cjxl --photon_noise_iso -> port == djxl =="
for img in grad photo odd; do
  for iso in 100 3200; do
    f="$TMP/cj_${img}_n${iso}.jxl"
    "$CJXL" "$TMP/${img}.ppm" "$f" -d 1 -e 1 --epf 2 --photon_noise_iso $iso > /dev/null 2>&1
    djxl_pfm "$f" "$TMP/dj_${img}_n${iso}.pfm"
    "$PORT" decode "$f" "$TMP/port_${img}_n${iso}.pfm" --linear > /dev/null 2>&1
    compare_pfm "$TMP/dj_${img}_n${iso}.pfm" "$TMP/port_${img}_n${iso}.pfm" \
      "cj_noise${iso}_${img}"
  done
done

echo "== D: port --epf 0..3 -> port == djxl; djxl applies EPF =="
for epf in 0 1 2 3; do
  f="$TMP/pe_e${epf}.jxl"
  "$PORT" encode "$TMP/grad.ppm" "$f" -d 1 --epf $epf > /dev/null 2>&1
  djxl_pfm "$f" "$TMP/dj_pe_e${epf}.pfm"
  "$PORT" decode "$f" "$TMP/port_pe_e${epf}.pfm" --linear > /dev/null 2>&1
  compare_pfm "$TMP/dj_pe_e${epf}.pfm" "$TMP/port_pe_e${epf}.pfm" "port_epf${epf}_grad"
done
"$PY" - "$TMP" <<'EOF' && ok "djxl epf0 vs epf1/3 outputs differ (EPF applied)" || bad "djxl epf levels identical"
import struct, sys
def read_pfm(path):
    with open(path, 'rb') as f:
        data = f.read()
    parts = data.split(b'\n', 3)
    w, h = map(int, parts[1].split())
    vals = struct.unpack('>' + 'f' * (w*h*3), parts[3])
    return vals
tmp = sys.argv[1]
a = read_pfm(f"{tmp}/dj_pe_e0.pfm")
b = read_pfm(f"{tmp}/dj_pe_e1.pfm")
c = read_pfm(f"{tmp}/dj_pe_e3.pfm")
sys.exit(0 if max(abs(x-y) for x, y in zip(a, b)) > 1e-3 and
            max(abs(x-y) for x, y in zip(a, c)) > 1e-3 else 1)
EOF

echo "== E: port --resampling 2|4 (+epf, 16-bit, odd) -> port == djxl =="
for spec in "grad:8" "odd:8" "big16:16"; do
  img="${spec%%:*}"; bits="${spec##*:}"
  for rs in 2 4; do
    f="$TMP/pe_${img}_rs${rs}.jxl"
    "$PORT" encode "$TMP/${img}.ppm" "$f" -d 1 --resampling $rs --epf 2 > /dev/null 2>&1
    djxl_pfm "$f" "$TMP/dj_pe_${img}_rs${rs}.pfm"
    "$PORT" decode "$f" "$TMP/port_pe_${img}_rs${rs}.pfm" --linear > /dev/null 2>&1
    compare_pfm "$TMP/dj_pe_${img}_rs${rs}.pfm" "$TMP/port_pe_${img}_rs${rs}.pfm" \
      "port_rs${rs}_${img}b${bits}_epf"
  done
done

echo "== F: port --photon-noise -> port == djxl =="
for iso in 100 6400; do
  f="$TMP/pe_n${iso}.jxl"
  "$PORT" encode "$TMP/photo.ppm" "$f" -d 1 --photon-noise $iso --epf 2 > /dev/null 2>&1
  djxl_pfm "$f" "$TMP/dj_pe_n${iso}.pfm"
  "$PORT" decode "$f" "$TMP/port_pe_n${iso}.pfm" --linear > /dev/null 2>&1
  compare_pfm "$TMP/dj_pe_n${iso}.pfm" "$TMP/port_pe_n${iso}.pfm" "port_noise${iso}_photo"
done

echo "== G: combined epf3 + rs2 + noise, 512x384 multi-group =="
f="$TMP/pe_combo.jxl"
"$PORT" encode "$TMP/big.ppm" "$f" -d 1.5 --epf 3 --resampling 2 --photon-noise 400 > /dev/null 2>&1
djxl_pfm "$f" "$TMP/dj_pe_combo.pfm"
"$PORT" decode "$f" "$TMP/port_pe_combo.pfm" --linear > /dev/null 2>&1
compare_pfm "$TMP/dj_pe_combo.pfm" "$TMP/port_pe_combo.pfm" "port_combo_512x384"
f="$TMP/cj_combo.jxl"
"$CJXL" "$TMP/big.ppm" "$f" -d 1 -e 1 --epf 3 --resampling 2 --photon_noise_iso 400 > /dev/null 2>&1
djxl_pfm "$f" "$TMP/dj_cj_combo.pfm"
"$PORT" decode "$f" "$TMP/port_cj_combo.pfm" --linear > /dev/null 2>&1
compare_pfm "$TMP/dj_cj_combo.pfm" "$TMP/port_cj_combo.pfm" "cj_combo_512x384"

echo "== H: patches + EPF, both directions =="
f="$TMP/pe_pat.jxl"
"$PORT" encode "$TMP/text.ppm" "$f" -d 1 --patches=1 --epf 2 > /dev/null 2>&1
djxl_pfm "$f" "$TMP/dj_pe_pat.pfm"
"$PORT" decode "$f" "$TMP/port_pe_pat.pfm" --linear > /dev/null 2>&1
compare_pfm "$TMP/dj_pe_pat.pfm" "$TMP/port_pe_pat.pfm" "port_patches+epf_text"
f="$TMP/cj_pat.jxl"
"$CJXL" "$TMP/text.ppm" "$f" -d 1 -e 1 --patches=1 --epf 2 > /dev/null 2>&1
djxl_pfm "$f" "$TMP/dj_cj_pat.pfm"
"$PORT" decode "$f" "$TMP/port_cj_pat.pfm" --linear > /dev/null 2>&1
compare_pfm "$TMP/dj_cj_pat.pfm" "$TMP/port_cj_pat.pfm" "cj_patches+epf_text"

echo "== I: regression: plain -d D unchanged =="
f="$TMP/pe_plain.jxl"
"$PORT" encode "$TMP/grad.ppm" "$f" -d 1 > /dev/null 2>&1
djxl_pfm "$f" "$TMP/dj_pe_plain.pfm"
"$PORT" decode "$f" "$TMP/port_pe_plain.pfm" --linear > /dev/null 2>&1
compare_pfm "$TMP/dj_pe_plain.pfm" "$TMP/port_pe_plain.pfm" "port_plain_d1_regression"

echo
echo "passed $PASS / $((PASS+FAIL))"
[ "$FAIL" -eq 0 ]
