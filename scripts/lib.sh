#!/bin/bash
# Shared run helpers for the experiment scripts.

# gen <tag> <stream-basename> <codec> <nalcut args...>
# Produces $OUT/<tag>.fr (length-prefixed access units) and refuses to continue
# if the result looks truncated.
gen() {
    local tag=$1 stream=$2 codec=$3; shift 3
    python3 "$NALCUT" "$CORPUS/$stream" --codec "$codec" --framed \
        -o "$OUT/$tag.fr" "$@" > "$OUT/$tag.cut" 2>&1
    assert_not_truncated "$OUT/$tag.fr" "$CORPUS/$stream"
}

# genraw <tag> <stream-basename> <codec> <nalcut args...>  -> raw Annex-B
genraw() {
    local tag=$1 stream=$2 codec=$3; shift 3
    python3 "$NALCUT" "$CORPUS/$stream" --codec "$codec" \
        -o "$OUT/$tag.raw" "$@" > "$OUT/$tag.cut" 2>&1
    assert_not_truncated "$OUT/$tag.raw" "$CORPUS/$stream"
}

# run <tag> <codec> <feedmode: au|split> [extra slice_probe args...]
# feedmode au    -> one complete access unit per MppPacket, split_parse=0
# feedmode split -> raw byte stream, MPP finds frame boundaries itself
run() {
    local tag=$1 codec=$2 feed=$3; shift 3
    local input="$OUT/$tag.fr"
    [ "$feed" = split ] && input="$OUT/$tag.raw"
    timeout 300 "$PROBE" -i "$input" -c "$codec" -m "$feed" -o "$OUT/$tag.yuv" "$@" \
        > "$OUT/$tag.log" 2>&1 || true
    local n e sz
    n=$(grep -c '^frame' "$OUT/$tag.log" || true)
    e=$(grep -c 'err [^0]' "$OUT/$tag.log" || true)
    sz=$(stat -c %s "$OUT/$tag.yuv" 2>/dev/null || echo 0)
    printf '%-26s frames=%-5s errflag=%-5s yuv_frames=%s\n' \
        "$tag" "$n" "$e" "$((sz / FRAME_BYTES))"
}

# runq <tag> <codec> <feedmode> [extra] -> print only the errinfo count,
# without dumping YUV. Used for the repeat-run latch statistics.
runq() {
    local tag=$1 codec=$2 feed=$3; shift 3
    local input="$OUT/$tag.fr"
    [ "$feed" = split ] && input="$OUT/$tag.raw"
    timeout 300 "$PROBE" -i "$input" -c "$codec" -m "$feed" "$@" 2>/dev/null \
        | grep -c 'err [^0]' || true
}

# runq_load: same but with a YUV dump, i.e. the consumer actually touches every
# frame. This is the realistic case and it changes the result — see FINDINGS §4.
runq_load() {
    local tag=$1 codec=$2 feed=$3; shift 3
    local input="$OUT/$tag.fr"
    [ "$feed" = split ] && input="$OUT/$tag.raw"
    timeout 300 "$PROBE" -i "$input" -c "$codec" -m "$feed" -o "$OUT/.load.yuv" "$@" 2>/dev/null \
        | grep -c 'err [^0]' || true
}
