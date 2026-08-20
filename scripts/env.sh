#!/bin/bash
# Shared settings. Source this, or override any of it from the environment.
#
#   export CAMERA=192.168.1.10 CAMERA_PASS=secret
#   ./scripts/40-capture-camera.sh
#
# Everything below has a default that works on a stock setup.

# --- where work happens on the DECODER board -------------------------------
# NOTE: must be real disk, NOT tmpfs. A full /tmp silently truncates the
# generated inputs and fakes a "decoder failure" — see docs/REPRODUCE.md §7.
LAB="${LAB:-$HOME/slicelab}"
CORPUS="${CORPUS:-$LAB/corpus}"
OUT="${OUT:-$LAB/out}"

# --- MPP checkout on the decoder board -------------------------------------
MPP_DIR="${MPP_DIR:-$LAB/mpp}"
MPP_BRANCH="${MPP_BRANCH:-develop}"
MPP_LIB="$MPP_DIR/build/linux/aarch64/mpp"

# --- synthetic corpus geometry ---------------------------------------------
SYN_W="${SYN_W:-1280}"
SYN_H="${SYN_H:-720}"
SYN_FPS="${SYN_FPS:-30}"
SYN_SECS="${SYN_SECS:-3}"
SYN_SLICES="${SYN_SLICES:-4}"

# --- SigmaStar camera (only needed for the camera scripts) -----------------
CAMERA="${CAMERA:-192.168.1.10}"
CAMERA_USER="${CAMERA_USER:-root}"
CAMERA_PASS="${CAMERA_PASS:-123456}"
CAMERA_STREAM="${CAMERA_STREAM:-stream=0}"
# macroblock ROWS PER SLICE, not slice count. majestic clamps this to 0..16.
CAMERA_SLICE_UNITS="${CAMERA_SLICE_UNITS:-16}"
CAMERA_SECS="${CAMERA_SECS:-8}"

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLS="$REPO/tools"
PROBE="$TOOLS/slice_probe"
NALCUT="$TOOLS/nalcut.py"
CMPYUV="$TOOLS/compare_yuv.py"

die() { echo "!! $*" >&2; exit 1; }

# Guard against the tmpfs trap: assert a generated input is plausibly complete.
# $1 = generated file, $2 = source file it was derived from.
assert_not_truncated() {
    local got src
    got=$(stat -c %s "$1" 2>/dev/null || echo 0)
    src=$(stat -c %s "$2" 2>/dev/null || echo 0)
    [ "$got" -ge $((src / 2)) ] || die "$1 is $got bytes vs source $src — out of disk? Refusing to run."
}

need_disk() {   # need_disk <path> <MiB>
    local avail
    avail=$(df -Pm "$1" | awk 'NR==2{print $4}')
    [ "${avail:-0}" -ge "$2" ] || die "$1 has only ${avail}MiB free, need $2MiB. Point LAB= at real disk."
}
