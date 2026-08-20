# CLAUDE.md

Orientation for an agent working in this repo. The findings themselves live in
`docs/` — read those before re-deriving anything.

## What this is

A testbench that answers **"can a Rockchip hardware decoder handle H.264/H.265
with missing slices?"** by actually losing slices and measuring the output. It
is a measurement repo, not a library. Nothing here ships into a product.

The answer is in `README.md`. Short version: the hardware copes; MPP's error
bookkeeping does not. Don't restate that conclusion from memory — cite
`docs/FINDINGS.md`, which carries the numbers, and `docs/MECHANISM.md`, which
carries the `file:line` citations into MPP.

## Scope limit — state it whenever you report a result

Everything measured here is **RK3588 + vendor kernel 6.1.115 + vendor MPP
userspace** over `/dev/mpp_service`. The mainline **V4L2 stateless `rkvdec`**
path — which is what "VAAPI on RK356x" actually means (`libva-v4l2-request`,
GStreamer `v4l2codecs`) — is a different implementation and was **not** tested.
Do not let a finding silently generalise from one to the other. If asked about
the stateless path, say it is untested and offer to measure it; the corpus and
`nalcut.py`/`compare_yuv.py` carry over, only `slice_probe.c` needs a V4L2 sibling.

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
   `tools/freeze_check.py`. Bit-identical frames at a fixed period mean MPP
   stopped decoding and is recycling pool buffers — a completely different
   failure from propagating corruption, and it needs a different fix.

6. **Frame-count shifts break index-wise PSNR.** When whole access units are
   dropped, frame *i* of the damaged sequence is a different source frame from
   frame *i* of the clean one. `compare_yuv.py` compares by index and does not
   realign. Treat `dropau` PSNR as indicative only, and say so.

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
