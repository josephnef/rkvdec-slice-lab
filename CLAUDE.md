# CLAUDE.md

Orientation for an agent working in this repo. The findings themselves live in
`docs/` — read those before re-deriving anything.

## What this is

A testbench that answers **"can a hardware decoder handle H.264/H.265 with
missing slices?"** by actually losing slices and measuring the output, on two
unrelated stacks. It is a measurement repo, not a library. Nothing here ships
into a product.

The answer is in `README.md`. Short version: both hardware decoders cope; the
software above them does not, in two unrelated ways — and **both are fixable in
software**, which is the point of `docs/FIXES.md` and `patches/`. Do not present
bitstream repair as the remedy without mentioning that the error policy can just
be fixed; on VAAPI the repair is a no-op or harmful, while a small libavutil
patch recovers the whole stream at 69.9 dB. Don't restate that
conclusion from memory — cite `docs/FINDINGS.md`, which carries the numbers, and
`docs/MECHANISM.md`, which carries the `file:line` citations into MPP.

## Scope — three stacks measured, one not. Say which, every time.

Measured:
- **Rockchip RK3588**, vendor kernel 6.1.115, vendor MPP over `/dev/mpp_service`
  (`scripts/00`-`50`).
- **Intel N100**, VA-API 1.22 / iHD 25.2.3, ffmpeg 7.1.5 (`scripts/60`).
- **libavcodec software**, as the control on both boxes.

NOT measured: the mainline **V4L2 stateless `rkvdec`** driver, which is what
`libva-v4l2-request` / GStreamer `v4l2codecs` use on RK356x. If asked about it,
say it is untested and offer to measure it; the corpus, `nalcut.py` and
`compare_yuv.py` carry over, only `slice_probe.c` needs a V4L2 sibling.

Never let a finding generalise silently between stacks. `docs/FINDINGS.md §9`
exists because the two measured stacks behave in mirror-image ways on identical
bytes — H.264 fails on one and works on the other, H.265 the reverse, and the
slice-replay repair helps on one while hurting on the other. "Hardware decoders
do X" is almost always the wrong sentence; name the stack.

## Running things

Scripts are numbered and run in order, on the decoder board:

```bash
./scripts/00-build-mpp.sh        # clone+build MPP, build slice_probe
./scripts/10-make-corpus.sh      # synthetic corpus via ffmpeg, deterministic
./scripts/20-synthetic-matrix.sh # the slice-loss matrix
./scripts/30-latch-race.sh       # the freeze latch, its trigger, and the fix
# optional, needs a SigmaStar camera (or use samples/):
CAMERA=… CAMERA_PASS=… ./scripts/40-camera-slices.sh
./scripts/50-camera-matrix.sh
./scripts/70-mpp-fix.sh          # fix vs bitstream repair, head to head
```

`scripts/60-vaapi-matrix.sh` runs on a **different machine** — an Intel/AMD box
with VA-API — and needs the same stream bytes copied over, not regenerated:

```bash
./scripts/60-vaapi-matrix.sh                                   # H.264
STREAM=sstar_slice.h265 CODEC=h265 SLICE=2 ./scripts/60-vaapi-matrix.sh
```

Everything is parameterised in `scripts/env.sh`; override from the environment,
don't edit the script. Shared run helpers are in `scripts/lib.sh` (`gen`,
`genraw`, `run`, `runq`, `runq_load`).

`sudo chmod 666 /dev/mpp_service` is required and is not done for you.

## Rules that this repo exists to enforce

These are not style preferences. Each one corresponds to a wrong conclusion that
was actually reached and then caught.

1. **Never conclude from a single run.** The H.264 loss behaviour is a thread
   race. The same file through the same binary gives anywhere from 1 to 70
   flagged frames. Any claim about error counts needs N≥8 runs and the whole
   distribution reported, not a mean.

2. **Never write artefacts to tmpfs.** `/tmp` on these boards is RAM. A 2560x1920
   YUV dump is 1.2 GB; filling it leaves the *next* generated input at 0 bytes,
   and an empty stream looks exactly like "the decoder cannot handle this".
   That produced a false "sliced HEVC does not decode on RKVDEC" result.
   `need_disk` and `assert_not_truncated` in `env.sh` guard this — keep calling
   them if you add a stage.

3. **Distinguish "the hardware" from "MPP".** Most of what looks like a decoder
   limitation is the software layer refusing to submit work. Before attributing
   anything to silicon, check whether MPP even sent the job — the `ref_err` /
   `parse_err` early-returns at `hal_h264d_vdpu34x.c:728` and `:914`.

4. **Don't trust `mpp_frame_get_errinfo()` as ground truth.** It over-reports
   (flagging usable concealed frames) and under-reports (32 flagged vs 60
   damaged on real content; zero flags for a whole class of H.265 corruption).
   Verify damage with `compare_yuv.py` against a clean decode, not with the flag.

5. **A frozen decoder is not a damaged decoder.** If output stops changing, run
   `tools/freeze_check.py`, and scan the WHOLE stream — the latch is a race, so
   the first loss event may not be the one that fires (this bit us: scanning
   only after loss #1 reported "no latch" while loss #2 had frozen 6 frames).
   Read `compare_yuv.py`'s dirty-MB-rows column, not the dB: a frozen frame in a
   static scene scores 52 dB while 18% of its pixels are wrong, because it is
   uniformly slightly wrong rather than locally very wrong.

6. **Frame-count shifts break index-wise PSNR.** When whole access units are
   dropped, frame *i* of the damaged sequence is a different source frame from
   frame *i* of the clean one. `compare_yuv.py` compares by index and does not
   realign. Treat `dropau` PSNR as indicative only, and say so. The same trap
   fires when a decoder stops early: comparing a 25-frame output against a
   161-frame reference silently compares only the first 25 and reports
   "IDENTICAL", which means nothing.

7. **On VA-API, separate decode from readback before concluding anything.**
   "ffmpeg failed" usually means the CPU transfer failed, not the GPU. Probe all
   three: readback (`hwdownload`), decode-only (`-f null`), and on-GPU re-encode
   (`-c:v h264_vaapi`). `scripts/60-vaapi-matrix.sh` does this; copy the pattern.

## Dead ends — already tried, do not redo

- **Stale IRQ-status mirror.** `vdpu34x_h264d_wait` clears only `reg224`
  (`hal_h264d_vdpu34x.c:942`), leaving `reg225/226/227` holding the previous
  decode's error bits. Plausible sticky-error source. Patched to clear the whole
  struct: latch unchanged (`70 1 1 70 1 1 70 1 70 70`). **Not the cause.**
- **Missing AUD.** SigmaStar emits no access unit delimiters, and inserting them
  (`nalcut.py --mode addaud`) changes nothing — verified on both codecs. The
  apparent AUD correlation was an artefact of the tmpfs bug above.
- **`taskset -c 0` as a fix.** It makes the race rare, not absent — one 8-run
  sample was clean, a second latched once. Reported as evidence for the race
  hypothesis, never as a remedy. `base:disable_error=1` is the only intervention
  that never latched.
- **Synthesised skip-slice concealment.** Not worth building: replaying the
  previous frame's slice already beats the computed ideal-frame-copy ceiling
  (36.7 dB vs 31.6 dB), so a correct `mb_skip_run` slice would score *worse*.
- **Raw slice replay as a portable repair.** It works on MPP only because MPP's
  boundary detection ignores `frame_num`. libavcodec validates it and rejects
  the slice (`Frame num change from 5 to 4` / `decode_slice_header error`), so
  the repair is a no-op on the VAAPI H.264 path and 20 dB *worse* than dropping
  on the VAAPI HEVC path. Any portable version must rewrite the substituted
  slice header (`frame_num`, `pic_order_cnt_lsb`, `dec_ref_pic_marking`), not
  copy it. Don't re-propose plain replay as cross-decoder advice.

## Extending

- **New damage mode** → add a `--mode` branch in `tools/nalcut.py` and register
  it in the `choices=` list. Modes operate on the parsed access-unit list and
  either mutate `nl["_replace"]` or remove NALs; `emit()` handles framing.
- **New experiment** → new numbered script sourcing `env.sh` and `lib.sh`. Use
  `gen`/`run` so the truncation guard applies. Print a one-line-per-case table.
- **Changed conclusions** → update `docs/FINDINGS.md` *and* the summary table in
  `README.md`; they are the two places a reader looks. If you overturn something,
  say so explicitly in the doc rather than quietly editing the number —
  `FINDINGS.md §4.3` shows the pattern (both samples recorded, correction noted).
- **Regenerating `results/`** → those logs back specific claims in the docs. If
  you replace them, re-check that the quoted numbers still match.
- **Proposing a fix** → prove it before writing it down. `tools/vasync_shim.c`
  is the pattern: an `LD_PRELOAD` that changes exactly one thing, so the claim
  "this surface was always usable" is demonstrated rather than argued. Patches
  in `patches/` are written against upstream and are NOT build-tested here —
  say so if you cite them.

## MPP source

`docs/MECHANISM.md` cites `rockchip-linux/mpp` `develop` @ `c08762eb`. The
checkout lands at `$LAB/mpp` (default `~/slicelab/mpp`) after
`00-build-mpp.sh`. If you pull a newer MPP, re-verify the line numbers before
citing them — that file is the reason this repo is credible.

Useful tracing:

```bash
h264d_debug=0x4d000 ./tools/slice_probe -i in.fr -c h264 -m au   # DPB_REF_ERR|SEI|CALLBACK|DISCONTINUOUS
h265d_debug=0xffff  ./tools/slice_probe -i in.fr -c h265 -m au
```
