# Reproducing this, step by step

Everything below was run on 2026-08-20. Exact versions are given so you can tell
whether a difference you see is yours or ours.

---

## 1. What you need

### Decoder board (required)

| | what we used |
|---|---|
| Board | Orange Pi 5 Plus (RK3588) |
| OS | Armbian 25.11.1 noble (Ubuntu 24.04 userspace) |
| Kernel | `6.1.115-vendor-rk35xx` — **vendor kernel, not mainline** |
| Decoder | `/dev/mpp_service` present; RKVDEC `HW_ID 0x53813f05` |
| Packages | `cmake build-essential git ffmpeg python3-numpy` |

The vendor kernel matters. This testbench drives the **vendor MPP userspace
stack** through `/dev/mpp_service`. On a mainline kernel you get the V4L2
stateless `rkvdec` driver instead, which is a different implementation and is
**not** what was measured here.

Confirm your decoder generation before comparing numbers:

```bash
cat /proc/mpp_service/supports-device
# DEVICE[ 9]:RKVDEC   HW_ID:0x53813f05
```

`0x53813f05` is `HWID_VDPU38X` in `mpp/hal/inc/hal_hw_id.h`, and MPP routes it
to the **vdpu34x** HAL (`hal_h265d_vdpu34x.c:114`:
`is_v34x = (hw_id == HWID_VDPU34X || hw_id == HWID_VDPU38X)`). A different
`HW_ID` means a different HAL file and possibly different behaviour.

### SigmaStar camera (optional — only for the end-to-end test)

| | what we used |
|---|---|
| Camera | OpenIPC SSC30KQ (Infinity6B0), kernel 4.9.84 |
| Streamer | majestic `master+c5bf196` |
| Stream | 2560x1920 H.264/H.265, 20 fps, `gopSize: 1` (IDR every 20 frames) |

You need SSH key auth to the camera (the scripts restart majestic over SSH) and
the HTTP API reachable.

If you have no camera, `samples/` holds 2 s of real SigmaStar multi-slice output
for both codecs.

### VA-API box (optional — for `scripts/60-vaapi-matrix.sh`)

| | what we used |
|---|---|
| Board | Radxa X4 (Intel N100, Alder Lake-N) |
| OS | Debian 13 trixie, kernel 6.12 |
| GPU | `8086:46d1` UHD Graphics, `/dev/dri/renderD128` |
| Driver | Intel iHD 25.2.3, VA-API 1.22 (`libva 2.22`) |
| ffmpeg | 7.1.5 with `-hwaccel vaapi` |
| Packages | `ffmpeg vainfo intel-media-va-driver python3-numpy` |

Confirm the profiles exist before comparing anything:

```bash
vainfo 2>/dev/null | grep -E 'H264|HEVC' | grep VLD
```

This is a completely different machine from the Rockchip board, and a
completely different software architecture — see `60-vaapi-matrix.sh`'s header
comment. Feed it the **same bytes**: copy the streams from `$CORPUS` on the
Rockchip box, or use `samples/`. Regenerating the corpus separately on each host
risks encoder-version differences and makes the comparison meaningless.

---

## 2. Build

```bash
git clone <this-repo> ~/rkvdec-slice-lab && cd ~/rkvdec-slice-lab
./scripts/00-build-mpp.sh
```

This clones `rockchip-linux/mpp` (`develop`, we pinned `c08762eb`), builds it
with `-DRKPLATFORM=ON -DHAVE_DRM=ON`, and builds `tools/slice_probe` against it.

The MPP device node is root-only on stock Armbian:

```bash
sudo chmod 666 /dev/mpp_service
```

### Why a custom harness and not `mpi_dec_test`

`mpi_dec_test` **refuses to write frames that carry an errinfo flag**:

```c
if (data->fp_output && !err_info)
    dump_mpp_frame_to_file(frame, data->fp_output);
```

That is exactly the population we need to look at. `slice_probe` always dumps,
reports `errinfo`/`discard` per frame, and can feed either one complete access
unit per `MppPacket` (`-m au`, `split_parse=0`) or a raw byte stream
(`-m split`, `split_parse=1`).

---

## 3. Synthetic corpus

```bash
./scripts/10-make-corpus.sh
```

Produces, from `testsrc2` at 1280x720x90 frames:

| file | what |
|---|---|
| `h264_s4_aud.h264` | 4 slices/frame, closed GOP (keyint 30), AUD present |
| `h264_s4_noaud.h264` | same without AUD |
| `h264_ir30.h264` | intra-refresh, 30-frame refresh period |
| `h264_ir300.h264` | intra-refresh, 300-frame refresh period (no IDR in the clip) |
| `h265_s4_aud.h265` | 4 slice segments/picture |

Slice boundaries land at `first_mb_in_slice` = 0 / 880 / 1840 / 2720, i.e.
macroblock rows 0-10, 11-22, 23-33, 34-44 (80 MB per row at 1280 wide).

**x265 trap:** `-x265-params slices=4` segfaults on some ARM boards over thread
affinity. `pools=1` fixes it; the script already passes it.

---

## 4. The experiments

```bash
./scripts/20-synthetic-matrix.sh   # slice loss matrix, both codecs, both feed modes
./scripts/30-latch-race.sh         # the freeze latch, its trigger, and the fix
```

`nalcut.py` is the slice surgeon. Slice indices are 0-based within the access
unit, counting VCL NALs only:

```bash
python3 tools/nalcut.py in.h264 --codec h264 --mode list          # structure
python3 tools/nalcut.py in.h264 --codec h264 --mode drop   --slice 1 --start 10 --every 10 -o out.h264
python3 tools/nalcut.py in.h264 --codec h264 --mode repair --slice 1 --start 10 --every 10 -o out.h264
python3 tools/nalcut.py in.h264 --codec h264 --mode trunc  --slice 1 --frac 0.5 -o out.h264
python3 tools/nalcut.py in.h264 --codec h264 --mode dropau --start 10 --every 10 -o out.h264
python3 tools/nalcut.py in.h264 --codec h264 --mode addaud -o out.h264   # / stripaud
```

Add `--framed` to write length-prefixed access units for `slice_probe -m au`.

`--mode repair` is the thing under evaluation: it replaces the target slice with
the **same-position slice from the previous frame**, which is the userspace
NAL-repair idea.

---

## 5. Camera end-to-end

On a host that can reach the camera:

```bash
CAMERA=192.168.1.10 CAMERA_PASS=secret ./scripts/40-camera-slices.sh
```

This flips `video0.sliceUnits`, restarts majestic, and captures four elementary
streams (H.264/H.265 × sliced/unsliced). Copy `$CORPUS` to the decoder board,
then:

```bash
./scripts/50-camera-matrix.sh
```

which decodes them, **compares RKVDEC output against a libavcodec software
decode frame by frame** (this is the "is it actually correct" test, and the
answer was `IDENTICAL`), then repeats the loss experiments.

### The `sliceUnits` knob

majestic already implements SigmaStar slicing — `src/sstar/sdk.c`:

```c
u32 slice = limit_value(config_get_int(config, "sliceUnits"), 0, 16);
...
attr.stVeAttr.stAttrH264e.bByFrame = slice ? false : true;
...
split.bSplitEnable = true;
split.u32SliceRowCount = slice;
MI_VENC_SetH264SliceSplit(SDEV chn, &split);
```

Three things to know:

- `u32SliceRowCount` is **macroblock rows per slice, not the number of slices**.
- It is registered and clamped to `0..16`, so on a tall picture you cannot get
  fewer than `ceil(rows/16)` slices.
- It flips `bByFrame`, a **channel-create** attribute — majestic must be
  restarted, not reloaded. `/api/v1/set` alone will not take effect.

Measured at 2560x1920, `sliceUnits=16`:

- H.264 → 8 slices, `first_mb_in_slice` = 0, 2560, 5120, 7680, 10240, 12800,
  15360, 17920 (160 MB per row, 16 rows per slice, last slice 8 rows).
- H.265 → 4 slice segments, `slice_segment_address` = 0, 320, 640, 960
  (CTB 64, 40 CTB per row, 8 CTB rows per slice).

SigmaStar emits **no AUD** in either codec, and its HEVC PPS sets
`dependent_slice_segments_enabled_flag=1` (x265 sets 0) although every segment
is independent. Neither affects decoding — verified by inserting AUDs with
`--mode addaud` and re-running.

---

## 6. Reading the output

`slice_probe` prints one line per frame:

```
frame   25 err 100 discard 0
```

`err` is `mpp_frame_get_errinfo()` in hex — values from `inc/mpp_frame.h`:

| value | meaning |
|---|---|
| `0x001` | `MPP_FRAME_ERR_UNKNOW` |
| `0x010` | `MPP_FRAME_ERR_DEC_INVALID` — "cannot parse a valid frame for hardware, the pixel data is all invalid" |
| `0x100` | `MPP_FRAME_ERR_DEC_HW_ERR` — hardware reported a decode error |
| `0x200` | `MPP_FRAME_ERR_DEC_MISS_REF` |

The signature of the freeze latch is `0x100` on the damaged frame followed by
`0x010` on **every** frame after it. Confirm it is a real freeze rather than
propagating damage:

```bash
python3 tools/freeze_check.py $OUT/ir300_drop.yuv -w 1280 -H 720 --from 21 --to 60
```

Bit-identical frames at a fixed period = MPP stopped decoding and is recycling
stale pool buffers. Real decoded output never repeats exactly.

Damage localisation:

```bash
python3 tools/compare_yuv.py clean.yuv damaged.yuv -w 1280 -H 720
# frm    psnr   pix% maxdiff  dirty MB-rows
#  10   29.41   2.81     130  10-23
```

---

## 7. Traps that will waste your afternoon

**A full `/tmp` fakes a decoder failure.** This one cost us a wrong conclusion.
`/tmp` on the Pi is a 7.8 GB tmpfs. Writing 2560x1920 YUV dumps (1.2 GB each)
fills it, and the *next* generated input file is silently left at 0 bytes — so
the decoder gets an empty stream and reports "0 frames decoded", which looks
exactly like "the decoder cannot handle this stream". We briefly believed
sliced HEVC did not decode at all on RKVDEC. It does, bit-exactly.

Mitigations already in the scripts: `LAB` defaults to `$HOME`, `need_disk`
checks free space before each stage, and `assert_not_truncated` compares every
generated input against its source and aborts. If you rearrange paths, keep
those.

**Benchmark-shaped runs hide the bug.** If your harness discards frames without
touching them, the latch mostly does not fire. It needs the consumer to do real
work. Always measure with the frames actually being read.

**Frame-count shifts break PSNR comparisons.** When whole access units are
dropped the decoder emits fewer frames, so frame *i* of the damaged sequence is
a different source frame from frame *i* of the clean one. `compare_yuv.py`
compares by index and does not realign — treat `dropau` PSNR as indicative only.

**Nondeterminism is real; run things more than once.** Any single run of the
H.264 loss cases tells you almost nothing. `30-latch-race.sh` defaults to
`N=10`; raise it with `N=30 ./scripts/30-latch-race.sh`. (The VAAPI failure, by
contrast, is perfectly deterministic — 5/5 identical. Don't assume either way.)

**On VA-API, "the decoder failed" usually means "the readback failed".** Three
different things get conflated. Separate them, as `60-vaapi-matrix.sh` does:

```bash
# 1. readback — what a normal pipeline does; this is what dies
ffmpeg -hwaccel vaapi -hwaccel_output_format vaapi -i in.h264 \
       -vf 'hwdownload,format=nv12' -pix_fmt yuv420p -f rawvideo out.yuv
# 2. decode only — no CPU transfer
ffmpeg -hwaccel vaapi -hwaccel_output_format vaapi -i in.h264 -f null -
# 3. is the surface actually good? re-encode on-GPU, never touching the CPU
ffmpeg -hwaccel vaapi -hwaccel_output_format vaapi -i in.h264 -c:v h264_vaapi -qp 10 out.mp4
```

If 1 fails while 2 and 3 succeed, the hardware is fine and you are looking at
ffmpeg's error propagation. Run with `-loglevel debug | grep -i 'sync surface'`
to see the driver's actual verdict.

**`local a=$1 b="$a"` is a bash trap.** Bash expands the whole command line
before performing the assignments, so `$a` is empty (or, under `set -u`,
aborts). Split it into two statements — this bit us in `60-vaapi-matrix.sh`.

---

## 8. Turning MPP's own tracing on

```bash
h264d_debug=0x4d000 ./tools/slice_probe -i in.fr -c h264 -m au    # DPB_REF_ERR|SEI|CALLBACK|DISCONTINUOUS
h265d_debug=0xffff  ./tools/slice_probe -i in.fr -c h265 -m au
mpp_debug=0xffff    ./tools/slice_probe -i in.fr -c h264 -m au
```

Bit values are in `mpp/codec/dec/h264/h264d_global.h` and
`mpp/codec/dec/h265/h265d_debug.h`. The useful H.264 line is:

```
[CALLBACK] g_no 22, out_idx 1, dpberr 0, harderr 1, ref_flag 1, errinfo 100, discard 0 poc 40
```

`harderr` is the hardware's own verdict; `errinfo` is what the application will
see.
