#!/bin/bash
# Demonstrate the nondeterministic freeze latch, its trigger, and the fix.
#
# This is the core result. Everything here uses ONE input file and ONE binary;
# the only thing that changes between columns is decoder config and how hard
# the consumer works.
set -euo pipefail
source "$(dirname "$0")/env.sh"
source "$(dirname "$0")/lib.sh"

mkdir -p "$OUT"; need_disk "$OUT" 8192
FRAME_BYTES=$((SYN_W * SYN_H * 3 / 2))
N="${N:-10}"
[ -f "$CORPUS/h264_ir300.h264" ] || die "no corpus — run ./scripts/10-make-corpus.sh first"

# Intra-refresh with a 300-frame refresh period: no IDR ever arrives inside the
# 90-frame clip, so nothing can clear MPP's sticky dpb_err_flag. One slice is
# lost, once, at AU 20.
gen ir300_drop   h264_ir300.h264 h264 --mode drop   --slice 1 --start 20 --every 200
gen ir300_repair h264_ir300.h264 h264 --mode repair --slice 1 --start 20 --every 200

hdr() { printf '%-34s' "$1"; }

echo "One slice lost once at AU20, intra-refresh, no IDR. $N runs each."
echo "Numbers are 'how many of the 90 output frames carried an errinfo flag'."
echo "A stable 1 means only the damaged frame was flagged. Anything large means"
echo "MPP latched and stopped submitting to hardware until the end of the clip."
echo

hdr "idle consumer:";            for _ in $(seq $N); do printf '%s ' "$(runq      ir300_drop h264 au)"; done; echo
hdr "consumer touches every frm:"; for _ in $(seq $N); do printf '%s ' "$(runq_load ir300_drop h264 au)"; done; echo
hdr "  + base:disable_error=1:";  for _ in $(seq $N); do printf '%s ' "$(runq_load ir300_drop h264 au --disable-error)"; done; echo
hdr "  + all threads on 1 CPU:";  for _ in $(seq $N); do printf '%s ' "$(taskset -c 0 "$PROBE" -i "$OUT/ir300_drop.fr" -c h264 -m au -o "$OUT/.load.yuv" 2>/dev/null | grep -c 'err [^0]' || true)"; done; echo
hdr "repaired slice instead:";    for _ in $(seq $N); do printf '%s ' "$(runq_load ir300_repair h264 au)"; done; echo

echo
echo "== catching a latched run and proving the decoder stopped decoding"
# Keep re-running until one run latches, then keep that YUV. The latch is a
# race, so this may take a few tries — or not happen at all on a fast host.
CATCH="${CATCH:-15}"
caught=""
for i in $(seq "$CATCH"); do
    timeout 300 "$PROBE" -i "$OUT/ir300_drop.fr" -c h264 -m au -o "$OUT/latched.yuv" \
        > "$OUT/latched.log" 2>&1 || true
    n=$(grep -c 'err [^0]' "$OUT/latched.log" || true)
    if [ "$n" -gt 5 ]; then caught=$n; echo "   run $i latched: $n flagged frames"; break; fi
done

if [ -n "$caught" ]; then
    python3 "$TOOLS/freeze_check.py" "$OUT/latched.yuv" -w "$SYN_W" -H "$SYN_H" --from 21 --to 70
    echo
    echo "   control — the same clip with the slice REPAIRED instead of dropped:"
    timeout 300 "$PROBE" -i "$OUT/ir300_repair.fr" -c h264 -m au -o "$OUT/repaired.yuv" >/dev/null 2>&1 || true
    python3 "$TOOLS/freeze_check.py" "$OUT/repaired.yuv" -w "$SYN_W" -H "$SYN_H" --from 21 --to 70 | sed -n '2p'
else
    echo "   no latch in $CATCH tries — this host wins the race every time."
    echo "   Try again with more load, or CATCH=50. See docs/FINDINGS.md §4.3:"
    echo "   the rate is content- and load-dependent, not a constant."
fi

echo
echo "Expected shape of the result (see docs/FINDINGS.md §4):"
echo "  idle consumer            -> stable, small"
echo "  consumer touches frames  -> erratic; some runs latch to a large number."
echo "                              Observed 2/8 here and 5/6 on camera content —"
echo "                              the rate is content- and load-dependent, so"
echo "                              raise N if you get an all-clean column."
echo "  + disable_error=1        -> stable, small; never latched in any sample"
echo "  + single CPU             -> latches much more rarely, but NOT never"
echo "  repaired slice           -> 0 every run"
echo "  freeze_check on a latched run -> bit-identical frames at a fixed period,"
echo "                              i.e. MPP recycling stale buffers instead of decoding"
