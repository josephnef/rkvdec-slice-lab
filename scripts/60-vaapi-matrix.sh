#!/bin/bash
# 60-vaapi-matrix.sh — the same slice-loss corpus through a real VAAPI decoder.
#
# Run on an Intel/AMD box with VA-API. Tested on a Radxa X4 (Intel N100,
# Alder Lake-N UHD Graphics, iHD 25.2.3, VA-API 1.22, Debian 13, ffmpeg 7.1.5).
#
# This exists to test the *other* half of the original claim — "rk3566 **or**
# VAAPI hw decoders do not accept partial/missing/corrupt slices".
#
# ARCHITECTURE, because it drives the whole result. With `-hwaccel vaapi`,
# libavcodec parses the bitstream itself and hands the GPU a
# VASliceParameterBuffer plus payload per slice; the GPU has no parser. That is
# the opposite split from Rockchip MPP, where MPP owns the parser and the
# hardware sees a whole frame. Consequences measured here:
#   * libavcodec gets a veto over what reaches the GPU, and it uses it.
#   * the failure, when it happens, is in surface READBACK, not in decoding.
# So the probes below deliberately separate three things that are easy to
# conflate: does the GPU decode, is the resulting surface good, and can the CPU
# read it back.
set -euo pipefail
source "$(dirname "$0")/env.sh"

command -v ffmpeg >/dev/null || die "ffmpeg missing"
DRI="${DRI:-/dev/dri/renderD128}"
[ -e "$DRI" ] || die "$DRI missing — no VA-API render node"
mkdir -p "$OUT"; need_disk "$OUT" 16384

STREAM="${STREAM:-sstar_slice16.h264}"
CODEC="${CODEC:-h264}"
SLICE="${SLICE:-3}"          # 0-based VCL index within the access unit
START="${START:-25}"
EVERY="${EVERY:-40}"
RUNS="${RUNS:-5}"

[ -f "$CORPUS/$STREAM" ] || die "no $CORPUS/$STREAM"
# ffprobe 7.x rejects `csv=p=0:s= `, so take the default comma and split here.
IFS=, read -r W H < <(ffprobe -v error -select_streams v:0 \
                      -show_entries stream=width,height -of csv=p=0 "$CORPUS/$STREAM")
FRAME_BYTES=$((W * H * 3 / 2))
echo "== $STREAM, ${W}x${H}, $CODEC"
vainfo --display drm --device "$DRI" 2>/dev/null | grep 'Driver version' | sed 's/^/== /'

mk() {   # mk <tag> <nalcut args...>
    local tag=$1; shift
    python3 "$NALCUT" "$CORPUS/$STREAM" --codec "$CODEC" -o "$OUT/va_$tag.$CODEC" "$@" \
        > "$OUT/va_$tag.cut" 2>&1
    assert_not_truncated "$OUT/va_$tag.$CODEC" "$CORPUS/$STREAM"
}

frames_of() { echo $(( $(stat -c %s "$1" 2>/dev/null || echo 0) / FRAME_BYTES )); }

# --- the three probes ------------------------------------------------------

# 1. can the CPU read the decoded frames back? this is what every normal
#    pipeline does, and it is where things die.
probe_readback() {
    # NB: two statements. `local a=$1 b="$a"` expands $a before the assignment.
    local tag=$1
    local out="$OUT/va_${tag}_rb.yuv"
    ffmpeg -y -hide_banner -loglevel error \
        -hwaccel vaapi -hwaccel_device "$DRI" -hwaccel_output_format vaapi \
        -i "$OUT/va_$tag.$CODEC" -vf 'hwdownload,format=nv12' -pix_fmt yuv420p \
        -f rawvideo "$out" 2> "$OUT/va_${tag}_rb.err" || true
    frames_of "$out"
}

# 2. does the GPU decode at all, with no readback in the way?
probe_decode_only() {
    local tag=$1
    ffmpeg -y -hide_banner -loglevel error \
        -hwaccel vaapi -hwaccel_device "$DRI" -hwaccel_output_format vaapi \
        -i "$OUT/va_$tag.$CODEC" -f null - > /dev/null 2> "$OUT/va_${tag}_dec.err" \
        && echo OK || echo FAIL
}

# 3. is the surface content actually good? re-encode it on the GPU (never
#    touches the CPU) and count what comes out.
probe_ongpu() {
    local tag=$1
    ffmpeg -y -hide_banner -loglevel error \
        -hwaccel vaapi -hwaccel_device "$DRI" -hwaccel_output_format vaapi \
        -i "$OUT/va_$tag.$CODEC" -c:v h264_vaapi -qp 10 "$OUT/va_${tag}_re.mp4" \
        2> "$OUT/va_${tag}_re.err" || true
    ffprobe -v error -count_frames -select_streams v:0 \
        -show_entries stream=nb_read_frames -of csv=p=0 "$OUT/va_${tag}_re.mp4" 2>/dev/null || echo 0
}

row() {  # row <tag> <label>
    printf '  %-22s readback=%-6s gpu_decode=%-6s on_gpu_frames=%s\n' \
        "$2" "$(probe_readback "$1")" "$(probe_decode_only "$1")" "$(probe_ongpu "$1")"
}

echo
echo "########## clean / damaged / repaired ##########"
echo "  (readback = frames the CPU got; on_gpu_frames = frames the GPU produced)"
mk clean  --mode copy
mk drop   --mode drop   --slice "$SLICE" --start "$START" --every "$EVERY"
mk repair --mode repair --slice "$SLICE" --start "$START" --every "$EVERY"
row clean  "clean"
row drop   "slice dropped"
row repair "slice replayed"

echo
echo "########## is the readback failure deterministic? $RUNS runs ##########"
printf '  slice dropped: '
for _ in $(seq "$RUNS"); do printf '%s ' "$(probe_readback drop)"; done
echo "  (frames before it stops; $(frames_of "$OUT/va_clean_rb.yuv") = survived)"

echo
echo "########## what the GPU actually produced ##########"
echo "  (compare the on-GPU re-encodes: both sides carry identical re-encode"
echo "   distortion, so it cancels and only the slice loss shows)"
unpack() {   # on-GPU re-encode -> raw, for comparison
    local t=$1
    [ -f "$OUT/va_${t}_re.mp4" ] || return 1
    [ -f "$OUT/va_${t}_re.yuv" ] && return 0
    ffmpeg -y -hide_banner -loglevel error -i "$OUT/va_${t}_re.mp4" \
        -pix_fmt yuv420p -f rawvideo "$OUT/va_${t}_re.yuv" || return 1
}

if unpack clean; then
    for t in drop repair; do
        echo "---- $t"
        if unpack "$t"; then
            python3 "$CMPYUV" "$OUT/va_clean_re.yuv" "$OUT/va_${t}_re.yuv" \
                -w "$W" -H "$H" | sed -n '2,4p'
        else
            echo "    (no on-GPU re-encode to compare)"
        fi
        rm -f "$OUT/va_${t}_re.yuv"      # 1.2 GB each, don't hoard them
    done
    rm -f "$OUT/va_clean_re.yuv"
else
    echo "  (clean re-encode missing — skipping)"
fi

echo
echo "########## can stock ffmpeg be told to tolerate it? ##########"
echo "  (all of these are codec-layer options; the failure is below that layer)"
try_flag() {
    local desc=$1; shift
    ffmpeg -y -hide_banner -loglevel error "$@" \
        -hwaccel vaapi -hwaccel_device "$DRI" -hwaccel_output_format vaapi \
        -i "$OUT/va_drop.$CODEC" -vf 'hwdownload,format=nv12' -pix_fmt yuv420p \
        -f rawvideo "$OUT/va_try.yuv" 2>/dev/null || true
    printf '  %-38s frames=%s\n' "$desc" "$(frames_of "$OUT/va_try.yuv")"
}
try_flag "(nothing)"
try_flag "-fflags +output_corrupt"       -fflags +output_corrupt
try_flag "-flags2 +ignore_err"           -flags2 +ignore_err
try_flag "-err_detect ignore_err"        -err_detect ignore_err
try_flag "-hwaccel_flags +ignore_err"    -hwaccel_flags +ignore_err
try_flag "-hwaccel_flags +unsafe_output" -hwaccel_flags +unsafe_output
rm -f "$OUT/va_try.yuv"

echo
echo "########## the software fix: tolerate only VA_STATUS_ERROR_DECODING_ERROR ##"
SHIM="$TOOLS/vasync_shim.so"
if cc -shared -fPIC -O2 -o "$SHIM" "$TOOLS/vasync_shim.c" -ldl 2>/dev/null; then
    LD_PRELOAD="$SHIM" ffmpeg -y -hide_banner -loglevel error \
        -hwaccel vaapi -hwaccel_device "$DRI" -hwaccel_output_format vaapi \
        -i "$OUT/va_drop.$CODEC" -vf 'hwdownload,format=nv12' -pix_fmt yuv420p \
        -f rawvideo "$OUT/va_fixed.yuv" 2>&1 | grep vasync_shim | sed 's/^/  /' || true
    printf '  %-38s frames=%s\n' "with vasync_shim" "$(frames_of "$OUT/va_fixed.yuv")"
    echo "  recovered picture vs a clean VAAPI decode:"
    if [ "$(probe_readback clean)" -gt 0 ]; then
        python3 "$CMPYUV" "$OUT/va_clean_rb.yuv" "$OUT/va_fixed.yuv" \
            -w "$W" -H "$H" | sed -n '2,5p' | sed 's/^/  /'
    fi
    echo "  (diagnostic only — the real fix is patches/ffmpeg-vaapi-*.patch)"
else
    echo "  (could not build the shim; needs a C compiler)"
fi

echo
echo "########## exact failure, and what libavcodec says ##########"
grep -m1 -iE 'sync surface|transfer data' "$OUT/va_drop_rb.err" 2>/dev/null | sed 's/^/  drop:   /' || true
ffmpeg -hide_banner -loglevel error -i "$OUT/va_repair.$CODEC" -frames:v 40 -f null - 2>&1 \
    | sort | uniq -c | sort -rn | head -3 | sed 's/^/  repair: /'
