#!/bin/bash
# The main slice-loss matrix on the synthetic corpus.
set -euo pipefail
source "$(dirname "$0")/env.sh"
source "$(dirname "$0")/lib.sh"

mkdir -p "$OUT"; need_disk "$OUT" 8192
FRAME_BYTES=$((SYN_W * SYN_H * 3 / 2))
[ -f "$CORPUS/h264_s4_aud.h264" ] || die "no corpus — run ./scripts/10-make-corpus.sh first"

# Slice indices are 0-based within the access unit, counting VCL NALs only.
# --start 10 --every 10 damages AU 10,20,...,80 of a 90-frame clip.

echo "########## H.264 — one complete access unit per packet (split_parse=0) #########"
gen h264_base      h264_s4_aud.h264 h264 --mode copy                                     ; run h264_base      h264 au
gen h264_drop_s1   h264_s4_aud.h264 h264 --mode drop   --slice 1 --start 10 --every 10   ; run h264_drop_s1   h264 au
gen h264_drop_s0   h264_s4_aud.h264 h264 --mode drop   --slice 0 --start 10 --every 10   ; run h264_drop_s0   h264 au
gen h264_drop_s3   h264_s4_aud.h264 h264 --mode drop   --slice 3 --start 10 --every 10   ; run h264_drop_s3   h264 au
gen h264_trunc_s1  h264_s4_aud.h264 h264 --mode trunc  --slice 1 --start 10 --every 10 --frac 0.5 ; run h264_trunc_s1 h264 au
gen h264_repair_s1 h264_s4_aud.h264 h264 --mode repair --slice 1 --start 10 --every 10   ; run h264_repair_s1 h264 au
gen h264_dropau    h264_s4_aud.h264 h264 --mode dropau --start 10 --every 10             ; run h264_dropau    h264 au

echo
echo "########## H.264 — raw byte stream, MPP finds the boundaries (split_parse=1) ####"
genraw h264_sp_base    h264_s4_aud.h264 h264 --mode copy                                  ; run h264_sp_base    h264 split
genraw h264_sp_drop_s1 h264_s4_aud.h264 h264 --mode drop --slice 1 --start 10 --every 10  ; run h264_sp_drop_s1 h264 split
genraw h264_sp_drop_s0 h264_s4_aud.h264 h264 --mode drop --slice 0 --start 10 --every 10  ; run h264_sp_drop_s0 h264 split

echo
echo "########## H.265 — one complete access unit per packet ##########################"
gen h265_base      h265_s4_aud.h265 h265 --mode copy                                     ; run h265_base      h265 au
gen h265_drop_s1   h265_s4_aud.h265 h265 --mode drop   --slice 1 --start 10 --every 10   ; run h265_drop_s1   h265 au
gen h265_drop_s0   h265_s4_aud.h265 h265 --mode drop   --slice 0 --start 10 --every 10   ; run h265_drop_s0   h265 au
gen h265_drop_s3   h265_s4_aud.h265 h265 --mode drop   --slice 3 --start 10 --every 10   ; run h265_drop_s3   h265 au
gen h265_repair_s1 h265_s4_aud.h265 h265 --mode repair --slice 1 --start 10 --every 10   ; run h265_repair_s1 h265 au

echo
echo "########## picture quality vs the clean decode #################################"
for t in h264_drop_s1 h264_repair_s1 h264_trunc_s1 h264_drop_s3; do
    echo "---- $t"
    python3 "$CMPYUV" "$OUT/h264_base.yuv" "$OUT/$t.yuv" -w "$SYN_W" -H "$SYN_H" | sed -n '2,6p'
done
for t in h265_drop_s1 h265_repair_s1; do
    echo "---- $t"
    python3 "$CMPYUV" "$OUT/h265_base.yuv" "$OUT/$t.yuv" -w "$SYN_W" -H "$SYN_H" | sed -n '2,6p'
done

echo
echo "OK. Next: ./scripts/30-latch-race.sh"
