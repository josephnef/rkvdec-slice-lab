#!/bin/bash
# Build Rockchip MPP and the slice_probe harness on the decoder board.
# Run this ON the RK3588 (or any board with /dev/mpp_service).
set -euo pipefail
source "$(dirname "$0")/env.sh"

command -v cmake >/dev/null || die "cmake missing: apt install cmake build-essential git"
[ -c /dev/mpp_service ] || die "/dev/mpp_service missing — not a vendor-kernel Rockchip board?"

mkdir -p "$LAB"
need_disk "$LAB" 4096

if [ ! -d "$MPP_DIR" ]; then
    echo "== cloning MPP ($MPP_BRANCH)"
    git clone --depth 1 -b "$MPP_BRANCH" https://github.com/rockchip-linux/mpp.git "$MPP_DIR"
fi

echo "== MPP at $(git -C "$MPP_DIR" log --oneline -1)"
mkdir -p "$MPP_DIR/build/linux/aarch64"
cd "$MPP_DIR/build/linux/aarch64"
cmake ../../.. -DCMAKE_BUILD_TYPE=Release -DRKPLATFORM=ON -DHAVE_DRM=ON >/dev/null
make -j"$(nproc)" >/dev/null
echo "== MPP built"

echo "== building slice_probe"
make -C "$TOOLS" MPP_DIR="$MPP_DIR"

# The MPP device node is root-only on stock Armbian. Without this every run
# fails at mpp_init with a permission error.
if [ ! -w /dev/mpp_service ]; then
    echo "== /dev/mpp_service is not writable; run:  sudo chmod 666 /dev/mpp_service"
fi

echo
echo "decoder hardware reported by the kernel:"
sed -n '/SUPPORT DEVICES/,$p' /proc/mpp_service/supports-device 2>/dev/null || true
echo
echo "OK. Next: ./scripts/10-make-corpus.sh"
