#!/bin/bash
# 70-mpp-fix.sh — does fixing MPP's error policy beat repairing the bitstream?
#
# The Rockchip counterpart to the fix section of 60-vaapi-matrix.sh. Runs on the
# decoder board. Three treatments of the same slice loss, compared on the two
# things that matter: does the decoder keep decoding, and how good is the
# picture.
#
#   default            — stock config; the freeze latch can fire
#   base:disable_error — the one-line fix; ref_err no longer gates submission
#   repaired bitstream — the lost slice replaced by the previous frame's
#
# Uses the real camera stream if present, else the synthetic corpus.
set -euo pipefail
source "$(dirname "$0")/env.sh"
source "$(dirname "$0")/lib.sh"

mkdir -p "$OUT"; need_disk "$OUT" 24576
N="${N:-6}"

if [ -f "$CORPUS/sstar_slice.h264" ]; then
    STREAM=sstar_slice.h264 ; SLICE=${SLICE:-3} ; START=${START:-25} ; EVERY=${EVERY:-40}
else
    STREAM=h264_s4_aud.h264 ; SLICE=${SLICE:-1} ; START=${START:-10} ; EVERY=${EVERY:-10}
    echo "== no camera stream, falling back to $STREAM"
fi
[ -f "$CORPUS/$STREAM" ] || die "no corpus — run 10-make-corpus.sh (and/or 40-camera-slices.sh)"

IFS=, read -r W H < <(ffprobe -v error -select_streams v:0 \
                      -show_entries stream=width,height -of csv=p=0 "$CORPUS/$STREAM")
FRAME_BYTES=$((W * H * 3 / 2))
echo "== $STREAM, ${W}x${H}, losing slice $SLICE from AU $START every $EVERY"

gen fix_clean  "$STREAM" h264 --mode copy
gen fix_drop   "$STREAM" h264 --mode drop   --slice "$SLICE" --start "$START" --every "$EVERY"
gen fix_repair "$STREAM" h264 --mode repair --slice "$SLICE" --start "$START" --every "$EVERY"

echo
echo "########## does the decoder keep decoding? $N runs, consumer reads every frame ####"
echo "  (errinfo-flagged frames per run: small and stable is healthy,"
echo "   a large number means the freeze latch fired)"
printf '  %-34s' "default:"
for _ in $(seq "$N"); do printf '%s ' "$(runq_load fix_drop h264 au)"; done; echo
printf '  %-34s' "base:disable_error=1:"
for _ in $(seq "$N"); do printf '%s ' "$(runq_load fix_drop h264 au --disable-error)"; done; echo
printf '  %-34s' "repaired bitstream:"
for _ in $(seq "$N"); do printf '%s ' "$(runq_load fix_repair h264 au)"; done; echo
rm -f "$OUT/.load.yuv"

echo
echo "########## picture quality — clean reference, then each treatment ##########"
cp -f "$OUT/fix_drop.fr" "$OUT/fix_drop_de.fr"   # same input, different decoder config
run fix_clean   h264 au
run fix_drop    h264 au
run fix_drop_de h264 au --disable-error
run fix_repair  h264 au

echo
for t in fix_drop fix_drop_de fix_repair; do
    label=$t
    case $t in
        fix_drop)    label="dropped, default" ;;
        fix_drop_de) label="dropped, disable_error=1" ;;
        fix_repair)  label="repaired bitstream" ;;
    esac
    echo "---- $label"
    python3 "$CMPYUV" "$OUT/fix_clean.yuv" "$OUT/$t.yuv" -w "$W" -H "$H" | sed -n '2,5p' | sed 's/^/    /'
    # Scan the WHOLE sequence, not just after the first loss: the latch is a
    # race, so any one of the loss events may or may not trigger it.
    echo -n "    freeze check (whole stream): "
    python3 "$TOOLS/freeze_check.py" "$OUT/$t.yuv" -w "$W" -H "$H" \
        --from 1 --to 160 2>/dev/null | sed -n '2p' | sed 's/^ *//'
done

echo
echo "########## head to head inside a window where the latch fired ##########"
echo "  (watch the dirty-rows column, not the dB: a frozen frame is numerically"
echo "   close everywhere and wrong everywhere, which flatters its PSNR)"
LO="${LO:-64}"; HI="${HI:-72}"
for t in fix_drop fix_drop_de fix_repair; do
    case $t in
        fix_drop)    echo "---- dropped, default" ;;
        fix_drop_de) echo "---- dropped, disable_error=1" ;;
        fix_repair)  echo "---- repaired bitstream" ;;
    esac
    python3 "$CMPYUV" "$OUT/fix_clean.yuv" "$OUT/$t.yuv" -w "$W" -H "$H" 2>/dev/null \
        | awk -v lo="$LO" -v hi="$HI" 'NR>3 && $1>=lo && $1<=hi' | sed 's/^/    /'
done

echo
echo "Read it as: a large errinfo count with a 'FREEZE LATCH' line means the"
echo "decoder stopped and the picture is stale. disable_error should show a small"
echo "stable count, no latch, and damage confined to the lost slice's rows."
