# Findings

All numbers measured 2026-08-20. Rig and versions: [REPRODUCE.md §1](REPRODUCE.md).
Raw logs for the runs quoted here are in `results/`.

Two corpora:

- **synthetic** — 1280x720, 90 frames of `testsrc2`, x264/x265 with 4 slices per
  picture. Slices cover macroblock rows 0-10, 11-22, 23-33, 34-44.
- **camera** — real OpenIPC SigmaStar SSC30KQ output, 2560x1920, 161 frames,
  8-slice H.264 and 4-slice H.265, IDR every 20 frames.

---

## 1. The hardware does error concealment, and it is decent

MPP unconditionally programs concealment registers at decoder init
(`hal_h264d_vdpu34x.c:461-466`) and points `reg132_error_ref_base` at the most
recent **error-free** reference frame (`:417-424`) — a temporal concealment
source. See [MECHANISM.md §1](MECHANISM.md).

Synthetic H.264, drop slice 1 of 4 (rows 11-22):

```
frm    psnr   pix% maxdiff  dirty MB-rows
 10   29.41   2.81     130  10-23
 11   29.40   2.83     130  10-24
 12   29.40   2.84     130  10-24
```

Only **2.81%** of luma pixels differ from a clean decode, although the lost
slice is 27% of the picture. Damage is confined to the lost slice plus one
macroblock row either side — that extra row is the deblocking filter running
across the slice boundary, which is the only cross-slice dependency H.264
permits. It then spreads slowly via motion compensation until the next IDR.

RK3588 is also *more* CABAC-error-tolerant than its siblings: MPP disables the
CABAC error check on this SoC only (`hal_h264d_vdpu34x.c:468-476`, commit
`60986ca3` "fix[vdpu_34x]: disable cabac err check for rk3588").

## 2. Ranking of damage — a corrupt slice is worse than an absent one

Synthetic H.264, first damaged frame:

| treatment | PSNR | damage extent |
|---|---|---|
| replay previous frame's slice | **36.7 dB** | rows 10-23 (the slice) |
| ideal temporal copy of the region (computed ceiling) | 31.6 dB | — |
| slice dropped | 29.4 dB | rows 10-23 |
| slice truncated to 50% and forwarded | 28.5 dB | **rows 15-40** |

Two things matter here.

**Replay beats an ideal frame-copy.** The computed ceiling is what a perfect
"copy the co-located region from the previous frame" concealment would achieve.
Replaying the old slice does better because it replays real motion vectors and
residual, which tracks consistent motion. So a synthesised `mb_skip_run`
concealment slice would be *worse* than the simple approach — don't build one.

**Truncation spreads.** A half-truncated slice damages macroblock rows 15-40,
i.e. it corrupts the *following* slices of the same picture, which a missing
slice does not. If a NAL arrives short, drop it.

## 3. H.265 corrupts silently

Synthetic H.265, drop slice segment 1 of 4 — `errinfo` is **0 on every frame**,
deterministically, 8/8 runs:

```
frm    psnr   pix% maxdiff  dirty MB-rows
 10   28.81   8.27     135  11-24,27-40
 12   29.17   8.32     152  11-40
```

8.3% of the picture is wrong and the damage immediately spans far beyond the
lost slice, but the application is told the frame is perfect. MPP's HEVC parser
never checks `slice_segment_address` continuity
([MECHANISM.md §3](MECHANISM.md)).

Confirmed on the real camera stream (drop slice 2 of 4): `errinfo` 0 on all 161
frames, damage across MB-rows 63-111 and 115-119, PSNR 38.9 dB.

Dropping the *last* slice segment behaves oppositely — 80/90 frames flagged,
deterministically — and `base:disable_error=1` does **not** suppress it
(80 either way, value `0x1`). The H.265 `disable_error` knob has a coverage gap.

## 4. The freeze latch — the main result

### 4.1 It is nondeterministic

Synthetic H.264 intra-refresh, **one** slice lost **once** at AU 20, no IDR in
the clip. Ten consecutive runs of the same file with the same binary; the number
is how many of the 90 output frames carried an errinfo flag:

```
1 70 2 1 1 1 1 1 1 30
```

And with 8 losses in a closed-GOP stream:

```
8 44 26 71 17 44 71 44 8 35
```

### 4.2 When it latches, the decoder stops decoding

`errinfo` goes `0x100` (hardware error) on the damaged frame, then `0x010`
(`MPP_FRAME_ERR_DEC_INVALID` — "the pixel data is all invalid") on **every**
frame after it, forever.

The output is frozen. Nearest-neighbour search against the clean decode: frames
25, 40 and 60 of the damaged sequence all match clean frame **20** — the
damaged one — with identical MSE 85.8.

On the real camera stream the proof is sharper. Inside a latched region the
output repeats **bit for bit** with the buffer-pool period:

```
frame 66 vs 72: maxdiff 0   IDENTICAL
frame 67 vs 73: maxdiff 0   IDENTICAL
frame 68 vs 74: maxdiff 0   IDENTICAL
frame 69 vs 75: maxdiff 0   IDENTICAL
```

versus a non-latched region of the same file:

```
frame 26 vs 32: maxdiff 135
frame 27 vs 33: maxdiff 135
```

MPP is recycling stale pool buffers because it stopped submitting work to the
hardware ([MECHANISM.md §2](MECHANISM.md)).

### 4.3 It is a thread race, and consumer load is the trigger

The real camera stream, same input, same binary, varying only how hard the
consumer works:

```
consumer idle                     : 4  4  4  4  4  4
consumer reads+writes every frame : 4 39 41 18 32 46
consumer + base:disable_error=1   : 5  5  5  5  5  5
```

This is the practically important part: **the bug gets worse under realistic
back-pressure**. A throughput benchmark that discards frames sits in the good
regime; an application that actually uses them sits in the bad one. That is why
it presents as random flakiness that nobody can reproduce on demand.

The latch *rate* is content- and load-dependent, so do not read too much into a
single column. On the camera stream under load it fired in 5 of 6 runs; on the
synthetic intra-refresh clip under load, 2 of 8:

```
synthetic, consumer touches every frame : 1 1 30 1 2 22 1 1
```

Pinning every MPP thread to one CPU **reduces the rate sharply but does not
eliminate it** — an early 8-run sample came out clean, which we initially read
as proof, but a later 8-run sample latched once:

```
taskset -c 0, run A:  1 1 1 1 1 1 1 1
taskset -c 0, run B:  1 1 70 1 1 1 1 1
```

That is still consistent with a timing race — serialising the threads makes the
bad interleaving rare — but "single CPU fixes it" would be too strong a claim.
`base:disable_error=1` is the only intervention measured that never latched.

A falsified alternative, for the record: we suspected the stale IRQ-status
mirror (`hal_h264d_vdpu34x.c:942` zeroes only `reg224`, leaving `reg225/226/227`
holding the previous decode's error bits). Patching it to clear the whole struct
did **not** help — `70 1 1 70 1 1 70 1 70 70`. Not the cause.

### 4.4 `base:disable_error=1` fixes it

`MPP_DEC_SET_DISABLE_ERROR` / `mpp_dec_cfg_set_u32(cfg, "base:disable_error", 1)`
stops `ref_err` from gating hardware submission
(`hal_h264d_vdpu34x.c:729`). Synthetic, 10 runs: `1 1 2 1 1 1 1 2 1 1`. Camera
under load, 6 runs: `5 5 5 5 5 5`. The picture keeps updating; no freeze.

FFmpeg's `rkmppdec.c` does not set it, and treats any flagged frame as fatal
`AVERROR_UNKNOWN`.

## 5. `errinfo` under-reports damage

Real camera stream, H.264, four identical loss events at AU 25/65/105/145:

```
25 0x100                                    <- flagged 1 frame
65 0x100, 66..79 0x010                      <- latched to the next IDR
105 0x100, 106..119 0x010                   <- latched
145 0x100                                   <- flagged 1 frame
```

32 frames flagged; 60 frames actually damaged. Two of four identical events
latched. You cannot use `mpp_frame_get_errinfo()` to decide whether a frame is
usable — it both over-reports (flagging fully usable concealed frames) and
under-reports (missing genuinely damaged ones, and everything in H.265).

## 6. Losing the first slice loses the picture

H.264 access-unit detection triggers only on `first_mb_in_slice == 0`, or on a
standalone SEI/SPS/PPS/AUD NAL (`h264d_parse.c:536-605`). With
`split_parse=1` and slice 0 lost, the survivors are glued onto the previous
picture: 8 losses → **82 frames out instead of 90**, 72 flagged.

Feeding one complete access unit per packet (`split_parse=0`) avoids it — same
damage, but all 90 frames come out and only 8 are flagged.

H.265 refuses outright: the parser needs a first slice segment to create the
picture (`h265d_flow.c:1118`, "slice: missing first slice"), and loses the frame
even when fed whole access units.

**Do not repair slice 0 by substitution.** It carries the picture-level
parameters, so replaying the previous frame's slice 0 makes MPP build the
previous picture's parameters:

| | errinfo frames | quality |
|---|---|---|
| H.264 slice 0 dropped | 8 / 90 | — |
| H.264 slice 0 replayed | 79 / 90 | collapses to 25.3 dB from the next frame |
| H.265 slice 0 dropped | 72 / 90, and 8 frames lost | — |
| H.265 slice 0 replayed | 79 / 90, frame count restored | 27 dB |

For HEVC, replaying slice 0 *does* recover the frame count. If you need that,
rewrite `frame_num` / POC / `dec_ref_pic_marking` in the substituted header
first.

## 7. Intra-refresh recovery is bounded by the refresh period

x264 `intra-refresh=1`, one slice lost at AU 20:

| refresh period | outcome |
|---|---|
| `keyint=30` | pixel-exact recovery by frame 44 — 24 frames after the loss |
| `keyint=300` | no visible recovery within 70 frames; PSNR stuck at ~25 dB |

Whatever refresh period you configure is your worst-case recovery time. MPP
additionally needs a periodic recovery point / I-slice to clear its sticky
`dpb_err_flag`, which is only reset on an I-slice (`h264d_slice.c:250-253`).

## 8. End-to-end: SigmaStar VENC → Rockchip RKVDEC is bit-exact

Real camera streams, decoded on RKVDEC, compared frame by frame against a
libavcodec software decode of the same file:

```
H.264, 8 slices/picture : 161 frames — IDENTICAL
H.265, 4 slices/picture : 161 frames — IDENTICAL
```

Zero differing pixels. Inserting AUDs (SigmaStar emits none) changes nothing.
There is no encoder-side or decoder-side incompatibility at the happy path.

## 9. The VAAPI half of the claim — Intel N100, and it fails differently

The original claim was "rk3566 **or** VAAPI", so the VAAPI path was tested too:
Radxa X4 (Intel N100, Alder Lake-N UHD Graphics), iHD 25.2.3, VA-API 1.22,
Debian 13, ffmpeg 7.1.5 — fed the **byte-identical** SigmaStar streams.
Raw output: `results/vaapi/vaapi-run.md`. Reproduce with `scripts/60-vaapi-matrix.sh`.

Architecturally this is the *opposite* split from Rockchip. With `-hwaccel vaapi`
libavcodec parses the bitstream and hands the GPU a `VASliceParameterBuffer`
plus payload per slice; the GPU has no parser. So libavcodec gets a veto over
what reaches the hardware, and the hardware never sees a "frame".

### 9.1 H.264: the GPU decodes fine, the CPU cannot read the result

```
                       readback   gpu_decode   on_gpu_frames
clean                  161        OK           161
slice dropped           25        OK           161
slice replayed          25        OK           161
```

Three separate probes, deliberately separated because they are easy to conflate:

- **readback** — decode and `hwdownload` to CPU, i.e. what every normal pipeline
  does. Dies at frame 25, which is exactly the first damaged picture.
  Deterministic: `25 25 25 25 25` over five runs (contrast Rockchip's race).
- **gpu_decode** — same decode with `-f null`, no readback. Completes, rc=0.
- **on_gpu_frames** — re-encode the decoded surfaces with `h264_vaapi`, never
  touching the CPU. All **161 frames** come out.

So the hardware decoded the whole damaged stream. The exact failure is:

```
[AVHWFramesContext] Failed to sync surface 0xa: 23 (internal decoding error).
[h264] Failed to transfer data to output frame: -5.
... Conversion failed!
```

`vaSyncSurface()` returns `VA_STATUS_ERROR_DECODING_ERROR` (23) for the affected
surface; libavutil turns that into `AVERROR(EIO)` and ffmpeg makes it fatal.
ffmpeg's own counter in the same run says **"25 frames decoded; 0 decode
errors"** — the decoder never complained, only the surface sync did.

And the surface was fine. Comparing the on-GPU re-encodes of clean vs damaged
(identical re-encode distortion on both sides, so it cancels):

```
frm    psnr   pix% maxdiff  dirty MB-rows
 25   69.27   0.35      33  47-64
```

69 dB, 0.35% of pixels, confined to the lost slice (rows 48-63) plus one
deblocking row. The Intel GPU concealed it better than RKVDEC did (38 dB).

**Same shape of conclusion as Rockchip: the silicon is fine, a software error
policy kills the stream.** Different layer — there it was MPP skipping hardware
submission, here it is ffmpeg refusing a surface the driver flagged.

### 9.2 Slice replay does not port — and on HEVC it actively hurts

This is the most important cross-platform result.

**H.264:** libavcodec *rejects* the replayed slice outright:

```
[h264] Frame num change from 5 to 4
[h264] decode_slice_header error
```

The substituted slice carries the previous picture's `frame_num`, and
libavcodec validates that. The slice is discarded, so the repair is a **no-op** —
`drop` and `repair` produce byte-identical damage (69.27 dB, 0.35%, rows 47-64
on both). MPP tolerates the same stream only because its frame-boundary
detection keys solely on `first_mb_in_slice == 0` and never checks `frame_num`.

**H.265:** libavcodec accepts the replayed segment, and the result is *worse
than doing nothing*:

| | drop | replay |
|---|---|---|
| VAAPI / libavcodec | **62.97 dB** | 42.95 dB |
| Rockchip MPP | 28.81 dB | **40.01 dB** |

The repair inverts sign between the two stacks. On Rockchip it is the best
option measured; on VAAPI it costs 20 dB.

**Consequence for a NAL-repair loop:** replaying a raw slice is tuned to MPP's
leniency and is not portable. To work on both, the substituted slice header must
be **rewritten** to carry the current picture's `frame_num`, `pic_order_cnt_lsb`
and reference-marking fields — not just copied. Without that rewrite, ship it
only if you control the decoder.

### 9.3 HEVC on VAAPI just works

Unlike H.264, the HEVC path survives the loss completely — readback returns all
161 frames, five runs out of five, no sync error. Damage is confined to the lost
slice segment (MB rows 63-99) at 63 dB.

So the two stacks fail in mirror-image ways:

| | Rockchip MPP | Intel VAAPI |
|---|---|---|
| H.264 slice loss | nondeterministic freeze latch | deterministic fatal at readback; GPU picture perfect |
| H.265 slice loss | silent corruption, smears past the slice, `errinfo` 0 | clean, contained, no error |
| slice replay repair | helps a lot | no-op (H.264) or harmful (H.265) |

## 10. Scope limits

- **Three stacks were measured; a fourth was not.** Covered: Rockchip vendor MPP
  on RK3588, Intel VAAPI (iHD) on N100, and libavcodec software as the control.
  **Not** covered: the mainline **V4L2-stateless `rkvdec`** driver, which is what
  `libva-v4l2-request` / GStreamer `v4l2codecs` use on RK356x. That is a third
  implementation again, and §9 shows how far two stacks can diverge on the same
  bytes — do not assume it behaves like either.
- Only RK3588 (`HW_ID 0x53813f05` → `vdpu34x` HAL) was measured on the Rockchip
  side. Other Rockchip parts route to different HAL files.
- The VAAPI results are one driver on one GPU generation (iHD 25.2.3,
  Alder Lake-N). The `vaSyncSurface` error-reporting behaviour in §9.1 is a
  driver policy choice and may differ on other Intel generations, on AMD's
  Mesa VAAPI, or on the older i965 driver.
- Concealment quality is content-dependent. The synthetic clip has moderate
  motion; the camera scene is nearly static, which is why replay scores 64 dB
  there and 37 dB on the synthetic clip. Treat the *ordering* of the treatments
  as the result, not the absolute dB.
- Error concealment is **non-normative** in H.264/HEVC — the standards specify
  no decoding process for erroneous bitstreams. A decoder that conceals nothing
  is still conformant. The comparison against software decoders is a comparison
  against a courtesy, not a requirement.
