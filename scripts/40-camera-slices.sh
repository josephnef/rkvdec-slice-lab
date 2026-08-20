#!/bin/bash
# Turn on multi-slice encoding on an OpenIPC / majestic SigmaStar camera and
# capture elementary streams. Run this on a HOST with ffmpeg that can reach the
# camera — not necessarily on the decoder board.
#
#   CAMERA=192.168.1.10 CAMERA_PASS=secret ./scripts/40-camera-slices.sh
#
# majestic already implements slicing; no firmware change is needed. The knob is
# video0.sliceUnits and it means MACROBLOCK ROWS PER SLICE, not slice count.
# It is clamped to 0..16, and it changes a channel-create attribute
# (bByFrame), so majestic must be RESTARTED, not just reloaded.
set -euo pipefail
source "$(dirname "$0")/env.sh"

command -v ffmpeg >/dev/null || die "ffmpeg missing"
mkdir -p "$CORPUS"
API="http://$CAMERA_USER:$CAMERA_PASS@$CAMERA/api/v1/set"
RTSP="rtsp://$CAMERA_USER:$CAMERA_PASS@$CAMERA:554/$CAMERA_STREAM"

set_and_restart() {   # set_and_restart <key=value>...
    for kv in "$@"; do
        curl -fsS -m 20 "$API?$kv" >/dev/null || die "config set failed: $kv"
    done
    # majestic re-reads channel attributes only on a full restart.
    ssh -o BatchMode=yes -o StrictHostKeyChecking=no "$CAMERA_USER@$CAMERA" \
        'killall -q majestic; sleep 3;
         /etc/init.d/S95majestic restart >/dev/null 2>&1 || (majestic >/dev/null 2>&1 &);
         sleep 6; grep -E "codec|sliceUnits" /etc/majestic.yaml | head -3' \
        || die "restart over ssh failed (need key auth to the camera)"
    sleep 3
}

capture() {   # capture <out> <bsf> <fmt>
    ffmpeg -y -hide_banner -loglevel error -rtsp_transport tcp -i "$RTSP" \
        -t "$CAMERA_SECS" -map 0:v -c copy -bsf:v "$2" -f "$3" "$CORPUS/$1"
    echo "   $(stat -c %s "$CORPUS/$1") bytes -> $CORPUS/$1"
}

echo "== camera geometry"
ffprobe -hide_banner -rtsp_transport tcp -i "$RTSP" 2>&1 | grep -E 'Stream #0:0' || true

echo "== H.264 WITHOUT slices (control)"
set_and_restart "video0.codec=h264" "video0.sliceUnits=0"
capture sstar_noslice.h264 h264_mp4toannexb h264

echo "== H.264 WITH slices (sliceUnits=$CAMERA_SLICE_UNITS MB rows per slice)"
set_and_restart "video0.sliceUnits=$CAMERA_SLICE_UNITS"
capture sstar_slice.h264 h264_mp4toannexb h264

echo "== H.265 WITHOUT slices (control)"
set_and_restart "video0.codec=h265" "video0.sliceUnits=0"
capture sstar_noslice.h265 hevc_mp4toannexb hevc

echo "== H.265 WITH slices"
set_and_restart "video0.sliceUnits=$CAMERA_SLICE_UNITS"
capture sstar_slice.h265 hevc_mp4toannexb hevc

echo
echo "== slice geometry actually produced by SigmaStar VENC"
python3 "$NALCUT" "$CORPUS/sstar_slice.h264" --codec h264 --mode list | head -2
python3 "$NALCUT" "$CORPUS/sstar_slice.h265" --codec h265 --mode list | head -2
echo
echo "Copy \$CORPUS to the decoder board, then: ./scripts/50-camera-matrix.sh"
