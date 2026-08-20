#!/usr/bin/env python3
"""
nalcut.py — Annex-B H.264/H.265 slice surgery for hardware-decoder loss experiments.

Parses an Annex-B elementary stream into NAL units, groups them into access
units, and can:
  * list   — print the AU/NAL/slice structure
  * drop   — remove the Nth slice of every Kth frame (simulates a lost RTP packet)
  * repair — replace the Nth slice of every Kth frame with the corresponding
             slice from the previous frame (Joakim's proposed NAL-repair)
  * trunc  — truncate the Nth slice of every Kth frame to a fraction of its bytes

Slice indices are 0-based within the access unit, counting only VCL NALs.
"""

import argparse
import sys

# ---------------------------------------------------------------- bit reading


class RBSP:
    """Bit reader over an RBSP (emulation-prevention bytes removed)."""

    def __init__(self, data: bytes):
        out = bytearray()
        zeros = 0
        for b in data:
            if zeros == 2 and b == 0x03:
                zeros = 0
                continue
            out.append(b)
            zeros = zeros + 1 if b == 0 else 0
        self.buf = bytes(out)
        self.pos = 0

    def u(self, n: int) -> int:
        v = 0
        for _ in range(n):
            byte = self.buf[self.pos >> 3]
            bit = (byte >> (7 - (self.pos & 7))) & 1
            v = (v << 1) | bit
            self.pos += 1
        return v

    def ue(self) -> int:
        lead = 0
        while self.u(1) == 0:
            lead += 1
            if lead > 32:
                raise ValueError("runaway ue(v)")
        return (1 << lead) - 1 + (self.u(lead) if lead else 0)


# ------------------------------------------------------------------ NAL split


def split_annexb(data: bytes):
    """Yield (start, end, payload_start) for each NAL; start is at the 00 00 01."""
    n = len(data)
    starts = []
    i = 0
    while i + 2 < n:
        if data[i] == 0 and data[i + 1] == 0 and data[i + 2] == 1:
            sc = 3
            if i > 0 and data[i - 1] == 0:
                pass  # 4-byte start code; we keep the 3-byte anchor
            starts.append((i, sc))
            i += 3
        else:
            i += 1
    nals = []
    for idx, (s, sc) in enumerate(starts):
        end = starts[idx + 1][0] if idx + 1 < len(starts) else n
        # trailing zero bytes belong to the next start code
        while end > s + sc and data[end - 1] == 0:
            end -= 1
        # include the leading zero byte of a 4-byte start code in this NAL's span
        span_start = s
        if s > 0 and data[s - 1] == 0:
            span_start = s - 1
        nals.append({"span_start": span_start, "sc_start": s, "payload": s + sc, "end": end})
    return nals


# ------------------------------------------------------------------ H.264/265

H264_VCL = set(range(1, 6))  # 1..5
H264_AUD = 9


def parse_h264(data, nal):
    hdr = data[nal["payload"]]
    ntype = hdr & 0x1F
    nal["type"] = ntype
    nal["vcl"] = ntype in H264_VCL
    nal["aud"] = ntype == H264_AUD
    nal["name"] = {1: "SLICE", 5: "IDR", 6: "SEI", 7: "SPS", 8: "PPS", 9: "AUD"}.get(ntype, f"T{ntype}")
    if nal["vcl"]:
        r = RBSP(data[nal["payload"] + 1: nal["payload"] + 32])
        nal["first_mb"] = r.ue()
        nal["slice_type"] = r.ue()
        nal["first_in_au"] = nal["first_mb"] == 0
    return nal


def parse_h265(data, nal):
    hdr0 = data[nal["payload"]]
    ntype = (hdr0 >> 1) & 0x3F
    nal["type"] = ntype
    nal["vcl"] = ntype <= 31
    nal["aud"] = ntype == 35
    names = {32: "VPS", 33: "SPS", 34: "PPS", 35: "AUD", 39: "SEI", 40: "SEI_SUF",
             19: "IDR_W_RADL", 20: "IDR_N_LP", 21: "CRA", 1: "TRAIL_R", 0: "TRAIL_N"}
    nal["name"] = names.get(ntype, f"T{ntype}")
    if nal["vcl"]:
        r = RBSP(data[nal["payload"] + 2: nal["payload"] + 32])
        nal["first_in_au"] = r.u(1) == 1
        nal["first_mb"] = 0 if nal["first_in_au"] else -1  # address needs PPS; not decoded here
    return nal


def build_aus(data, codec):
    nals = split_annexb(data)
    parse = parse_h264 if codec == "h264" else parse_h265
    for nl in nals:
        parse(data, nl)
    aus = []
    cur = []
    for nl in nals:
        if cur and (nl.get("aud") or (nl["vcl"] and nl.get("first_in_au"))):
            # AUD or first slice of a new picture starts a new AU
            if nl.get("aud") or any(x["vcl"] for x in cur):
                aus.append(cur)
                cur = []
        cur.append(nl)
    if cur:
        aus.append(cur)
    return nals, aus


# --------------------------------------------------------------------- output


def au_bytes(data, au):
    out = bytearray()
    for nl in au:
        if nl.get("_replace") is not None:
            out += b"\x00\x00\x00\x01" + nl["_replace"]
        else:
            out += data[nl["span_start"]: nl["end"]]
    return bytes(out)


def emit(data, aus, out_path, framed=False):
    with open(out_path, "wb") as f:
        for au in aus:
            b = au_bytes(data, au)
            if framed:
                f.write(len(b).to_bytes(4, "little"))
            f.write(b)


def vcl_of(au):
    return [n for n in au if n["vcl"]]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("input")
    ap.add_argument("--codec", choices=["h264", "h265"], required=True)
    ap.add_argument("--mode",
                    choices=["list", "copy", "drop", "repair", "trunc", "dropau",
                             "stripaud", "addaud"],
                    default="list")
    ap.add_argument("--slice", type=int, default=1, help="0-based slice index within the AU")
    ap.add_argument("--every", type=int, default=10, help="apply to every Nth frame")
    ap.add_argument("--start", type=int, default=10, help="first frame index to touch")
    ap.add_argument("--frac", type=float, default=0.5, help="trunc: keep this fraction of bytes")
    ap.add_argument("--framed", action="store_true",
                    help="write length-prefixed access units instead of raw Annex-B")
    ap.add_argument("-o", "--output")
    args = ap.parse_args()

    data = open(args.input, "rb").read()
    nals, aus = build_aus(data, args.codec)

    if args.mode == "list":
        for i, au in enumerate(aus):
            parts = []
            for n in au:
                tag = n["name"]
                if n["vcl"]:
                    tag += f"(fmb={n.get('first_mb')},{n['end'] - n['payload']}B)"
                parts.append(tag)
            print(f"AU {i:4d}: " + " ".join(parts))
        print(f"\ntotal AUs={len(aus)} nals={len(nals)}")
        return

    if args.mode == "copy":
        emit(data, aus, args.output, args.framed)
        print(f"copied {len(aus)} AUs to {args.output}")
        return

    if args.mode == "stripaud":
        n = 0
        for au in aus:
            for nl in [x for x in au if x.get("aud")]:
                au.remove(nl)
                n += 1
        emit(data, aus, args.output, args.framed)
        print(f"stripped {n} AUD NALs, wrote {args.output}")
        return

    if args.mode == "addaud":
        # H.264 AUD: type 9, primary_pic_type=0 -> 0x09 0x10
        # H.265 AUD: type 35, pic_type=2      -> 0x46 0x01 0x50
        aud = b"\x09\x10" if args.codec == "h264" else b"\x46\x01\x50"
        n = 0
        for au in aus:
            if any(x.get("aud") for x in au):
                continue
            au.insert(0, {"_replace": aud, "vcl": False, "name": "AUD"})
            n += 1
        emit(data, aus, args.output, args.framed)
        print(f"inserted {n} AUD NALs, wrote {args.output}")
        return

    if args.mode == "dropau":
        keep, touched = [], []
        for i, au in enumerate(aus):
            if i >= args.start and (i - args.start) % args.every == 0 and vcl_of(au):
                touched.append(i)
            else:
                keep.append(au)
        emit(data, keep, args.output, args.framed)
        print(f"dropped {len(touched)} whole AUs: {touched[:20]}")
        print(f"wrote {args.output}")
        return

    touched = []
    prev_slice_bytes = {}
    for i, au in enumerate(aus):
        v = vcl_of(au)
        if args.slice < len(v):
            prev_key = args.slice
            if i >= args.start and (i - args.start) % args.every == 0:
                tgt = v[args.slice]
                if args.mode == "drop":
                    au.remove(tgt)
                elif args.mode == "trunc":
                    body = data[tgt["payload"]: tgt["end"]]
                    keep = max(2, int(len(body) * args.frac))
                    tgt["_replace"] = body[:keep]
                elif args.mode == "repair":
                    if prev_key in prev_slice_bytes:
                        tgt["_replace"] = prev_slice_bytes[prev_key]
                    else:
                        au.remove(tgt)
                touched.append(i)
            else:
                prev_slice_bytes[prev_key] = data[v[args.slice]["payload"]: v[args.slice]["end"]]

    emit(data, aus, args.output, args.framed)
    print(f"mode={args.mode} slice={args.slice} touched {len(touched)} AUs: {touched[:20]}"
          f"{' ...' if len(touched) > 20 else ''}")
    print(f"wrote {args.output}")


if __name__ == "__main__":
    main()
