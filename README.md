# rkvdec-slice-lab

**Can a Rockchip hardware decoder handle H.264/H.265 video with missing slices?**

Short answer: **yes, the hardware handles it fine.** It decodes the surviving
slices and conceals the hole from a reference frame. What breaks is the software
above it — Rockchip MPP has a nondeterministic bug that makes the decoder stop
decoding and freeze on the last good frame, and it fires *more often the harder
your application works*. That's why it looks like flaky silicon.

This repo contains the testbench, the measurements, and step-by-step
reproduction. Everything here was measured, not inferred.

---

## The claim under test

> "rk3566/VAAPI hw decoders does not accept partial/missing/corrupt slices"

Three separate claims are tangled together there. They land differently:

| Claim | Verdict | Evidence |
|---|---|---|
| Rockchip can't decode **sliced** video | **False** | 8-slice H.264 and 4-slice H.265 from a real SigmaStar camera decode on RKVDEC **bit-identical to libavcodec**, 161/161 frames, zero differing pixels |
| Rockchip can't decode video with a **missing slice** | **False** | RKVDEC decodes the survivors and conceals the gap. Damage stayed inside the lost slice ±1 deblocking row; 2.81% of pixels wrong; PSNR 38 dB |
| ...and so the stream dies | **True, and it's a real bug** | but it lives in MPP's error bookkeeping, not in the decoder |

**Important scope limit:** this was measured on **RK3588 with the vendor kernel
and the vendor MPP userspace**. The "VAAPI" path on RK356x is
`libva-v4l2-request` or GStreamer `v4l2codecs` over the *stateless* rkvdec
kernel driver — a completely different implementation that was **not** tested
here. If your observation came from that path, these results do not transfer.
See [docs/FINDINGS.md §7](docs/FINDINGS.md).

---

## The three real defects

1. **A nondeterministic freeze latch (H.264).** A race between MPP's parser
   thread and its hardware-done callback. When the parser loses, MPP marks the
   frame `ref_err`, **skips hardware submission entirely**, and returns stale
   buffers — forever, until the next IDR. Proven by the output repeating
   bit-for-bit with the buffer-pool period.

   **It is triggered by consumer back-pressure.** Same file, same binary:

   ```
   consumer idle                     : 4  4  4  4  4  4
   consumer touches every frame      : 4 39 41 18 32 46     <- realistic
   consumer + base:disable_error=1   : 5  5  5  5  5  5     <- fixed
   ```

2. **Silent corruption (H.265).** Drop a slice segment and `errinfo` stays `0`
   on every frame while ~13% of the picture is wrong and the damage smears well
   past the lost slice. MPP's HEVC parser never checks `slice_segment_address`
   continuity.

3. **`errinfo` is not trustworthy.** On a real camera stream, 32 frames were
   flagged while 60 were actually damaged — and two of four *identical* loss
   events latched while two didn't. Do not use `mpp_frame_get_errinfo()` to
   decide whether a frame is usable.

---

## If you are building a NAL-repair loop

Substituting a lost slice with the previous frame's slice at the same position
works, and beats every alternative measured:

| first damaged frame, H.264 | PSNR |
|---|---|
| **replay previous frame's slice** | **36.7 dB** (synthetic) / **64.1 dB** (real camera) |
| ideal temporal copy of the region (computed ceiling) | 31.6 dB |
| slice simply dropped | 29.4 dB |
| slice truncated to 50% and forwarded | 28.5 dB — *and it corrupts the following slices* |

Because replay beats an ideal frame-copy, **don't** build a synthesised
`mb_skip_run` concealment slice; it would be strictly worse and, with CABAC,
much harder.

Five rules that fall out of the measurements:

1. **Never substitute slice 0.** It carries the picture-level parameters
   (`frame_num`, POC, `dec_ref_pic_marking`). Replaying the previous frame's
   slice 0 makes MPP build the *previous* picture's parameters: quality
   collapses to 25 dB from the very next frame. Drop the whole access unit
   instead, or rewrite those header fields.
2. **Feed one complete access unit per packet** with `base:split_parse=0`.
3. **Set `base:disable_error=1`** (`MPP_DEC_SET_DISABLE_ERROR`). It alone
   removes the freeze latch. FFmpeg's `rkmppdec.c` does not set it and treats
   any flagged frame as fatal `AVERROR_UNKNOWN`.
4. **Drop truncated slices, never forward them.** A corrupt slice is worse than
   an absent one and spreads damage into the *following* slices of the picture.
5. **Your intra-refresh period is your worst-case recovery time.** Measured:
   30-frame refresh period → pixel-exact recovery 24 frames after the loss;
   300-frame period → no visible recovery within 70 frames.

---

## Quickstart

Two machines: a **decoder board** (RK3588, vendor kernel, `/dev/mpp_service`)
and optionally a **SigmaStar camera** running OpenIPC/majestic.

```bash
git clone <this-repo> ~/rkvdec-slice-lab && cd ~/rkvdec-slice-lab

# on the decoder board
./scripts/00-build-mpp.sh          # clone + build MPP, build slice_probe
./scripts/10-make-corpus.sh        # synthetic multi-slice corpus via ffmpeg
./scripts/20-synthetic-matrix.sh   # the slice-loss matrix
./scripts/30-latch-race.sh         # the freeze latch, its trigger, and the fix

# optional: real camera end-to-end
CAMERA=192.168.1.10 CAMERA_PASS=secret ./scripts/40-camera-slices.sh
./scripts/50-camera-matrix.sh
```

No camera? `samples/` has 2 s of real SigmaStar output, 8-slice H.264 and
4-slice H.265 at 2560x1920 — copy them into `$CORPUS` as `sstar_slice.h264` /
`sstar_slice.h265`.

Full environment details, versions, and the traps: **[docs/REPRODUCE.md](docs/REPRODUCE.md)**.

---

## Layout

```
CLAUDE.md           orientation for coding agents: rules, dead ends, conventions
docs/REPRODUCE.md   step-by-step environment setup, versions, known traps
docs/FINDINGS.md    every measurement, with the exact numbers
docs/MECHANISM.md   source-level analysis of MPP, with file:line citations
tools/nalcut.py     Annex-B slice surgery: list/drop/repair/trunc/dropau/aud
tools/slice_probe.c MPP decode harness that reports errinfo and dumps every frame
tools/compare_yuv.py per-frame PSNR + damage localised to macroblock rows
tools/freeze_check.py detects the freeze latch via bit-exact buffer periodicity
scripts/           numbered, run in order
results/           raw logs from the runs the docs quote
samples/           2 s of real SigmaStar multi-slice output
```

## Enabling slices on an OpenIPC SigmaStar camera

No firmware change needed — majestic already implements it
(`src/sstar/sdk.c` → `MI_VENC_SetH264SliceSplit` / `MI_VENC_SetH265SliceSplit`):

```bash
curl "http://root:PASS@CAM/api/v1/set?video0.sliceUnits=16"   # then restart majestic
```

Two gotchas: `sliceUnits` is **macroblock rows per slice, not slice count**, and
it is clamped to `0..16`. It changes a channel-create attribute, so majestic must
be **restarted**, not reloaded. At 2560x1920 with `sliceUnits=16` you get 8
slices for H.264 and 4 slice segments for H.265.

## Status / caveats

- Measured 2026-08-20 against MPP `develop` @ `c08762eb`, RK3588 vendor kernel
  6.1.115, RKVDEC `HW_ID 0x53813f05` (`HWID_VDPU38X`, served by the `vdpu34x` HAL).
- The mainline V4L2-stateless rkvdec path is **untested**.
- Not upstreamed to Rockchip. The `disable_error=1` workaround is userspace-only
  and needs no patch.
- The scripts were run from a clean checkout on a wiped board to confirm they
  reproduce the documented numbers — transcript in
  [results/verification-run.md](results/verification-run.md).

MIT licensed — see [LICENSE](LICENSE).
