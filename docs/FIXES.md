# Fixing the software instead of working around it

The measured conclusion in [FINDINGS.md](FINDINGS.md) is that on both stacks the
**hardware decodes a picture with a missing slice perfectly well**, and a
software policy above it throws the result away. That raises the obvious
question: can the software just be fixed, so no bitstream repair is needed?

**Yes, on both stacks, and the changes are small.** One of them needs no patch
at all. This page is what to change and what it measurably buys.

---

## Rockchip MPP — one config line, no patch

```c
MppDecCfg cfg;
mpp_dec_cfg_init(&cfg);
mpi->control(ctx, MPP_DEC_GET_CFG, cfg);
mpp_dec_cfg_set_u32(cfg, "base:disable_error", 1);   /* <- this */
mpi->control(ctx, MPP_DEC_SET_CFG, cfg);
```

(or the older `MPP_DEC_SET_DISABLE_ERROR` control).

**What it does.** MPP gates hardware submission on an error flag:

```c
/* hal_h264d_vdpu34x.c, in both gen_regs() and wait() */
if (task->dec.flags.parse_err ||
    (task->dec.flags.ref_err && !cfg->cfg->base.disable_error)) {
    goto __RETURN;      /* frame never reaches the hardware */
}
```

`ref_err` is set when the parser observes a non-zero `errinfo` on a reference
frame — a value the hardware-done thread writes without synchronisation. Losing
that race means the frame is never submitted, a stale buffer is returned, its
own errinfo gets set, and the next frame sees an errored reference too. The
picture freezes until the next IDR. Setting `disable_error` takes `ref_err` out
of the condition and the latch cannot form.

**Measured.** Real camera stream, one slice lost four times, consumer reading
every frame (the realistic case), six runs each — count of errinfo-flagged
frames:

```
default          : 4 39 41 18 32 46      <- latches, output freezes
disable_error=1  : 5  5  5  5  5  5      <- stable, picture keeps updating
```

**Caveats.** It suppresses the flag as well as the gating, so you lose MPP's
(already unreliable — see [FINDINGS.md §5](FINDINGS.md)) damage signal. And it
does not cover everything: on the H.265 path a `mpp_frame_set_errinfo()` call at
`h265d_dpb.c:128` is not gated by it, so some HEVC flags survive.

**Proper upstream fix**, if anyone wants to do it: the race is
`check_ref_dbp_err()` (`h264d_init.c:1488`) reading `mpp_frame_get_errinfo(ref)`
from the parser thread while `h264d_callback()` (`h264d_api.c:750`) writes it
from the hardware-done thread. Either synchronise that, or — better — stop
letting a *reference's* error status prevent the *current* frame from being
decoded at all. Skipping hardware is a wildly disproportionate response to
"the previous picture had a glitch".

### If you go through FFmpeg

`libavcodec/rkmppdec.c` neither sets the knob nor tolerates the flag:

```c
else if (mpp_frame_get_errinfo(mppframe)) {
    av_log(avctx, AV_LOG_ERROR, "Received a errinfo frame.\n");
    ret = AVERROR_UNKNOWN;      /* stream dies here */
    goto fail;
}
```

See `patches/ffmpeg-rkmpp-dont-discard-errinfo-frames.patch`.

---

## VAAPI — needs a patch; no existing flag works

The Intel GPU decodes the damaged stream completely. The failure is in
`libavutil/hwcontext_vaapi.c`, in `vaapi_map_frame()`:

```c
vas = vaSyncSurface(hwctx->display, surface_id);
if (vas != VA_STATUS_SUCCESS) {
    av_log(hwfc, AV_LOG_ERROR, "Failed to sync surface "
           "%#x: %d (%s).\n", surface_id, vas, vaErrorStr(vas));
    err = AVERROR(EIO);
    goto fail;
}
```

The driver returns `VA_STATUS_ERROR_DECODING_ERROR` (23) — "some macroblocks
came from a slice I never received". ffmpeg treats that as a transport failure
and aborts: `Conversion failed!` at the first damaged picture.

**No existing knob helps.** All of these still abort at frame 25 of 161:

```
(nothing)                       frames=25
-fflags +output_corrupt         frames=25
-flags2 +ignore_err             frames=25
-err_detect ignore_err          frames=25
-hwaccel_flags +ignore_err      frames=25
-hwaccel_flags +unsafe_output   frames=25
all of the above                frames=25
```

They are all codec-layer options, and this failure is below the codec layer.

**Proof the surface is fine.** `tools/vasync_shim.c` is an `LD_PRELOAD` that
downgrades *only* status 23 to success and leaves every other error alone:

```bash
gcc -shared -fPIC -O2 -o vasync_shim.so vasync_shim.c -ldl
LD_PRELOAD=$PWD/vasync_shim.so ffmpeg -hwaccel vaapi ... -vf hwdownload ...
```

```
stock ffmpeg :  25 frames, then "Conversion failed!"
with shim    : 161 frames   [vasync_shim] downgraded 4 VA_STATUS_ERROR_DECODING_ERROR
```

Four downgrades — one per loss event — and the whole stream comes through. The
recovered picture, compared raw against a clean VAAPI decode:

```
frm    psnr   pix% maxdiff  dirty MB-rows
 25   69.88   0.24      35  47-64
 26   69.91   0.25      35  47-64
```

**69.9 dB**, 0.24% of pixels differ, damage confined to the lost slice's
macroblock rows plus one deblocking row. Nothing was wrong with the surface.

The shim is a diagnostic, not a fix. The fix is
`patches/ffmpeg-vaapi-tolerate-decoding-error.patch`: keep the surface, log a
warning, set `AV_FRAME_FLAG_CORRUPT`, and let the application decide. That is
what the flag exists for.

---

## So do you still need the bitstream repair?

| situation | what to do |
|---|---|
| You control the decoder app (call MPP directly) | Set `base:disable_error=1`. Done. No bitstream surgery. |
| You use FFmpeg-rkmpp | One-line config + tolerate errinfo — `patches/ffmpeg-rkmpp-*.patch` |
| You use FFmpeg-VAAPI | `patches/ffmpeg-vaapi-*.patch` (or the shim to confirm before patching) |
| You cannot patch or configure the decoder at all | Then repair the bitstream — but see below |

**The repair is the weaker option**, and on VAAPI it is worse than useless:

| | Rockchip MPP | Intel VAAPI |
|---|---|---|
| fix the software | latch gone, picture keeps updating | 161/161 frames at **69.9 dB** |
| replay the lost slice instead | helps (36.7 → 64.1 dB depending on content) | **no-op** on H.264 (libavcodec rejects the slice on `frame_num`), **−20 dB** on H.265 |

Slice replay is also decoder-specific by construction — it only works at all on
MPP because MPP's frame-boundary detection ignores `frame_num`
([FINDINGS.md §9.2](FINDINGS.md)). Fixing the error policy is portable, smaller,
and gives a better picture.

The honest case for a repair layer is narrower than "hardware decoders can't do
slices": it is *"I ship a binary decoder stack I cannot change"*. If that is the
situation, repair away — and rewrite the substituted slice header rather than
copying it, or it will not survive contact with a second decoder.
