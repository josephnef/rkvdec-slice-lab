#!/bin/bash
# Generate the synthetic multi-slice corpus. Needs ffmpeg with libx264+libx265.
# Fully deterministic — no camera, no hardware. Run on the decoder board.
set -euo pipefail
source "$(dirname "$0")/env.sh"

command -v ffmpeg >/dev/null || die "ffmpeg missing: apt install ffmpeg"
mkdir -p "$CORPUS"
need_disk "$CORPUS" 2048

SRC="$CORPUS/src.yuv"
if [ ! -f "$SRC" ]; then
    echo "== source: ${SYN_W}x${SYN_H} testsrc2, ${SYN_SECS}s @ ${SYN_FPS}fps"
    ffmpeg -y -hide_banner -loglevel error \
        -f lavfi -i "testsrc2=size=${SYN_W}x${SYN_H}:rate=${SYN_FPS}:duration=${SYN_SECS}" \
        -pix_fmt yuv420p "$SRC"
fi

enc264() {  # enc264 <out> <extra x264 params>
    ffmpeg -y -hide_banner -loglevel error -s "${SYN_W}x${SYN_H}" -pix_fmt yuv420p \
        -r "$SYN_FPS" -i "$SRC" -c:v libx264 -preset veryfast -profile:v main \
        -x264-params "slices=${SYN_SLICES}:scenecut=0:bframes=0:ref=1:$2" \
        -f h264 "$CORPUS/$1"
}

echo "== H.264, ${SYN_SLICES} slices, closed GOP, AUD present"
enc264 h264_s4_aud.h264   "keyint=30:min-keyint=30:aud=1"
echo "== H.264, ${SYN_SLICES} slices, closed GOP, no AUD"
enc264 h264_s4_noaud.h264 "keyint=30:min-keyint=30:aud=0"
echo "== H.264, ${SYN_SLICES} slices, intra-refresh, 30-frame refresh period"
enc264 h264_ir30.h264     "intra-refresh=1:keyint=30:min-keyint=30:aud=1"
echo "== H.264, ${SYN_SLICES} slices, intra-refresh, 300-frame refresh period"
enc264 h264_ir300.h264    "intra-refresh=1:keyint=300:min-keyint=300:aud=1"

# x265 needs pools=1 on some ARM boards or it segfaults on thread affinity.
echo "== H.265, ${SYN_SLICES} slices"
ffmpeg -y -hide_banner -loglevel error -s "${SYN_W}x${SYN_H}" -pix_fmt yuv420p \
    -r "$SYN_FPS" -i "$SRC" -c:v libx265 -preset veryfast \
    -x265-params "slices=${SYN_SLICES}:pools=1:keyint=30:min-keyint=30:scenecut=0:bframes=0:aud=1:log-level=error" \
    -f hevc "$CORPUS/h265_s4_aud.h265"

echo
echo "== slice geometry check (expect ${SYN_SLICES} VCL NALs per AU)"
python3 "$NALCUT" "$CORPUS/h264_s4_aud.h264" --codec h264 --mode list | head -2
python3 "$NALCUT" "$CORPUS/h265_s4_aud.h265" --codec h265 --mode list | head -2
echo
echo "OK. Next: ./scripts/20-synthetic-matrix.sh"
