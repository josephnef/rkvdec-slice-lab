#!/bin/bash
# Decode real SigmaStar camera streams on RKVDEC and repeat the loss tests.
# Run on the decoder board, after 40-camera-slices.sh has put streams in $CORPUS
# (or after copying the repo's samples/ there).
set -euo pipefail
source "$(dirname "$0")/env.sh"
source "$(dirname "$0")/lib.sh"

mkdir -p "$OUT"; need_disk "$OUT" 16384
[ -f "$CORPUS/sstar_slice.h264" ] || die "no camera corpus in $CORPUS — run 40-camera-slices.sh"

# Derive geometry from the stream instead of assuming it.
IFS=, read -r CW CH < <(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
                  -of csv=p=0 "$CORPUS/sstar_slice.h264")
FRAME_BYTES=$((CW * CH * 3 / 2))
echo "== camera stream is ${CW}x${CH}, ${FRAME_BYTES} bytes/frame"

echo
echo "########## does RKVDEC decode SigmaStar output at all ##########"
gen ss264_noslice sstar_noslice.h264 h264 --mode copy ; run ss264_noslice h264 au
gen ss264_slice   sstar_slice.h264   h264 --mode copy ; run ss264_slice   h264 au
gen ss265_noslice sstar_noslice.h265 h265 --mode copy ; run ss265_noslice h265 au
gen ss265_slice   sstar_slice.h265   h265 --mode copy ; run ss265_slice   h265 au

echo
echo "########## is the hardware decode CORRECT, not just uncomplaining ##########"
echo "(software reference decode, then exact comparison — expect IDENTICAL)"
ffmpeg -y -hide_banner -loglevel error -i "$CORPUS/sstar_slice.h264" \
    -pix_fmt yuv420p -f rawvideo "$OUT/sw264.yuv"
ffmpeg -y -hide_banner -loglevel error -i "$CORPUS/sstar_slice.h265" \
    -pix_fmt yuv420p -f rawvideo "$OUT/sw265.yuv"
echo "---- H.264 multi-slice: RKVDEC vs libavcodec"
python3 "$CMPYUV" "$OUT/sw264.yuv" "$OUT/ss264_slice.yuv" -w "$CW" -H "$CH" | head -3
echo "---- H.265 multi-slice: RKVDEC vs libavcodec"
python3 "$CMPYUV" "$OUT/sw265.yuv" "$OUT/ss265_slice.yuv" -w "$CW" -H "$CH" | head -3

echo
echo "########## slice loss on the real stream ##########"
gen ss264_drop   sstar_slice.h264 h264 --mode drop   --slice 3 --start 25 --every 40 ; run ss264_drop   h264 au
gen ss264_repair sstar_slice.h264 h264 --mode repair --slice 3 --start 25 --every 40 ; run ss264_repair h264 au
gen ss264_dropau sstar_slice.h264 h264 --mode dropau --start 25 --every 40           ; run ss264_dropau h264 au
gen ss265_drop   sstar_slice.h265 h265 --mode drop   --slice 2 --start 25 --every 40 ; run ss265_drop   h265 au
gen ss265_repair sstar_slice.h265 h265 --mode repair --slice 2 --start 25 --every 40 ; run ss265_repair h265 au

echo
echo "########## damage localisation vs the clean decode ##########"
for t in ss264_drop ss264_repair ss265_drop ss265_repair; do
    base=ss264_slice; case $t in ss265*) base=ss265_slice;; esac
    echo "---- $t (errinfo-flagged frames: $(grep -c 'err [^0]' "$OUT/$t.log" || true))"
    python3 "$CMPYUV" "$OUT/$base.yuv" "$OUT/$t.yuv" -w "$CW" -H "$CH" | sed -n '2,5p'
done

echo
echo "########## the latch, on real camera output, under consumer load ##########"
printf '%-26s' "default:";         for _ in $(seq 6); do printf '%s ' "$(runq_load ss264_drop h264 au)"; done; echo
printf '%-26s' "disable_error=1:"; for _ in $(seq 6); do printf '%s ' "$(runq_load ss264_drop h264 au --disable-error)"; done; echo
printf '%-26s' "repaired slice:";  for _ in $(seq 6); do printf '%s ' "$(runq_load ss264_repair h264 au)"; done; echo
rm -f "$OUT/.load.yuv"
