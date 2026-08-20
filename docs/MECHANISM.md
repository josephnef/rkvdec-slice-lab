# Mechanism — what the MPP source actually does

Line references are against `rockchip-linux/mpp` `develop` @ `c08762eb`
(2026-08-11). On RK3588, `RKVDEC HW_ID 0x53813f05` = `HWID_VDPU38X`
(`mpp/hal/inc/hal_hw_id.h`), and MPP routes that to the **vdpu34x** HAL:

```c
/* mpp/hal/rkdec/h265d/hal_h265d_vdpu34x.c:114 */
reg_ctx->is_v34x = (hw_id == HWID_VDPU34X || hw_id == HWID_VDPU38X);
```

So `hal_h264d_vdpu34x.c` / `hal_h265d_vdpu34x.c` are the files that matter here,
not the `vdpu383` / `vdpu384x` variants.

---

## 1. The hardware has error concealment and MPP turns it on

`init_common_regs()`, `mpp/hal/rkdec/h264d/hal_h264d_vdpu34x.c:454-486`:

```c
comm_gen->reg011.buf_empty_en = 1;
comm_gen->reg011.dec_timeout_e = 1;
comm_gen->reg017.slice_num = 0x3fff;      /* decode as many slices as you find */

comm_gen->reg012.wait_reset_en = 1;
comm_gen->reg013.h26x_error_mode = 1;
comm_gen->reg013.colmv_error_mode = 1;
comm_gen->reg013.h26x_streamd_error_mode = 1;
comm_gen->reg021.error_deb_en = 1;        /* error de-blocking */
comm_gen->reg021.inter_error_prc_mode = 0;
comm_gen->reg021.error_intra_mode = 1;    /* fill errored intra blocks from a reference */

if (mpp_get_soc_type() == ROCKCHIP_SOC_RK3588) {
    comm_gen->reg024.cabac_err_en_lowbits = 0;      /* RK3588: CABAC error check OFF */
    comm_gen->reg025.cabac_err_en_highbits = 0;
    comm_gen->reg026.swreg_block_gating_e = 0xfffef;
} else {
    comm_gen->reg024.cabac_err_en_lowbits = 0xffffffff;
    comm_gen->reg025.cabac_err_en_highbits = 0x3ff3ffff;
    comm_gen->reg026.swreg_block_gating_e = 0xfffff;
}
```

The RK3588 special case comes from commit `60986ca3`,
*"fix[vdpu_34x]: disable cabac err check for rk3588"*. RK3588 is therefore
**more** tolerant of CABAC errors than other Rockchip parts, not less.

The concealment source is chosen per frame — the most recent reference that is
itself error-free (`:417-424`):

```c
if (pp->FrameNumList[i] < pp->frame_num &&
    pp->FrameNumList[i] > min_frame_num &&
    (!mpp_frame_get_errinfo(mframe))) {
    min_frame_num = pp->FrameNumList[i];
    regs->comm_addr.reg132_error_ref_base = mpp_buffer_get_fd(mbuffer);
    if (!pp->weighted_pred_flag)
        comm_gen->reg021.error_intra_mode = 0;
}
```

Submission is **one hardware job per frame** carrying the whole bitstream
(`reg016_str_len = p_hal->strm_len`, `:321`), with `slice_num = 0x3fff` telling
the hardware to consume whatever slices it finds. There is no per-slice retry.

After the decode, the HAL reduces the hardware's status registers to one bit
(`vdpu34x_h264d_wait`, `:930-938`):

```c
if (p_regs->irq_status.reg224.dec_error_sta ||
    (!p_regs->irq_status.reg224.dec_rdy_sta) ||
    p_regs->irq_status.reg224.buf_empty_sta ||
    p_regs->irq_status.reg226.strmd_error_status ||
    p_regs->irq_status.reg227.colmv_error_ref_picidx ||
    p_regs->irq_status.reg225.strmd_detect_error_flag)
    param.hard_err = 1;
```

Note `strmd_error_status` is treated as boolean — *any* stream-decoder error
anywhere in the frame flags the whole picture.

---

## 2. The freeze latch (H.264)

### The load-bearing line

`vdpu34x_h264d_gen_regs()`, `hal_h264d_vdpu34x.c:728-731` — and identically in
`vdpu34x_h264d_wait()` at `:914-917`:

```c
if (task->dec.flags.parse_err ||
    (task->dec.flags.ref_err && !cfg->cfg->base.disable_error)) {
    goto __RETURN;
}
```

If `ref_err` is set, **the frame is never submitted to hardware at all**. No
registers are written, no job is sent. The frame slot is returned to the
application holding whatever was in it — a stale buffer from the pool. That is
the freeze, and it is why the output repeats with the pool period.

`base:disable_error=1` removes `ref_err` from that condition. That is the whole
fix.

### Where `ref_err` comes from

`h264d_api.c:663-675`:

```c
if (p_Dec->is_parser_end) {
    ret = update_dpb(p_Dec);
    if (ret)
        in_task->flags.ref_err = 1;
}
...
in_task->flags.ref_err |= ((p_err->dpb_err_flag | p_err->cur_err_flag) != 0) ? 1 : 0;
```

and `cur_err_flag` is set by `check_ref_dbp_err()`, `h264d_init.c:1488-1513`:

```c
mpp_buf_slot_get_prop(p_Dec->frame_slots, slot_idx, SLOT_FRAME_PTR, &mframe);
if (mframe) {
    if (i < active_refs && (...recovery-point window checks...)) {
        dpb_error_flag |= mpp_frame_get_errinfo(mframe);   /* <-- reads a reference's errinfo */
    }
}
```

### The race

`check_ref_dbp_err()` runs in the **parser thread**. The value it reads —
`mpp_frame_get_errinfo(ref)` — is written by `h264d_callback()` in the
**hardware-done thread** (`h264d_api.c:750-756`):

```c
DONE:
if (err_mark) {
    if (task_dec->flags.used_for_ref) {
        mpp_frame_set_errinfo(frame, err_mark);
    } else {
        mpp_frame_set_discard(frame, err_mark);
    }
}
```

There is no synchronisation between the two. Normally the parser runs well ahead
of the hardware, sees `errinfo == 0` on the reference, and decoding continues
normally — the damaged frame is flagged, the next one is fine. But if the
parser is *behind* — which is what consumer back-pressure causes — it observes
the non-zero `errinfo`, sets `ref_err`, and the frame skips hardware. That frame
then gets its own error mark, so the next frame sees an errored reference too.
Self-sustaining.

Evidence, all in [FINDINGS.md §4](FINDINGS.md):

- Making the consumer touch every frame → the latch rate jumps (5 of 6 runs on
  the camera stream; 2 of 8 on the synthetic clip).
- `taskset -c 0` (serialise the threads) → the rate drops sharply, but one of
  two 8-run samples still latched once. Consistent with a race; not a fix.
- `disable_error=1` → never latched in any sample, because `ref_err` no longer
  gates submission.

### Why it never recovers without an IDR

`dpb_err_flag` is sticky. It is cleared in exactly one place —
`h264d_slice.c:250-253`:

```c
p_Vid->p_Dec->errctx.used_ref_flag = (currSlice->nal_reference_idc != 0) ? 1 : 0;
if (currSlice->slice_type == H264_I_SLICE) {
    p_Vid->p_Dec->errctx.dpb_err_flag = 0;
}
```

Only an **I-slice** resets it. With intra-refresh and no IDR, nothing does, so
the latch persists to the end of the stream. There is a recovery-point escape
hatch in `check_ref_dbp_err` (`h264d_init.c:1504-1506`) that skips error
propagation for references inside the recovery window, which is why a stream
with periodic recovery-point SEI behaves better than one without.

### What we ruled out

`vdpu34x_h264d_wait` clears only one of the four status registers it reads
(`:942`):

```c
memset(&p_regs->irq_status.reg224, 0, sizeof(RK_U32));
```

`reg225`, `reg226`, `reg227` keep the previous decode's error bits. That looked
like a plausible sticky-error source. Patching it to clear the whole
`irq_status` struct did **not** change the behaviour (`70 1 1 70 1 1 70 1 70 70`
across ten runs). Not the cause — but arguably still worth fixing.

---

## 3. H.265 never notices a missing slice segment

The HEVC parser validates only that a slice address is in range, never that it
is *continuous* with the previous one — `h265d_flow.c:288-293`:

```c
if (slice->slice_segment_addr >= (RK_U32)(p->sps->ctb_width * p->sps->ctb_height)) {
    mpp_loge("slice: address over ctb count %u\n", slice->slice_segment_addr);
    return MPP_ERR_STREAM;
}
```

So a picture missing its middle slice segment parses cleanly, is submitted, and
comes back unflagged. The application is told the frame is perfect.

The picture *is* created only when the first slice segment arrives
(`h265d_flow.c:1111-1120`), and a non-first segment with no current picture is
rejected (`:1118`, `"slice: missing first slice"`) — hence losing slice 0 loses
the whole picture in HEVC.

Missing **references** are handled, unlike missing slices — `h265d_dpb.c:252-277`
creates an error-marked placeholder and sets `miss_ref_flag`, which
`h265d_flow.c:816-834` turns into `errinfo`/`discard`, gated by
`disable_error`. But `h265d_dpb.c:128` sets `errinfo` at frame creation
*ungated*:

```c
mpp_frame_set_errinfo(frame->frame, ref_only ? 1 : 0);
```

which is the likely reason `disable_error=1` did not suppress the H.265
last-slice-dropped flags (80 either way, value `0x1`).

---

## 4. Access-unit detection (H.264)

`judge_is_new_frame()`, `h264d_parse.c:536-605`. A new access unit starts on
exactly two conditions:

```c
} else if ((p_strm->nalu_len > 1)
           && (p_strm->nalu_type == H264_NALU_TYPE_SLICE
               || p_strm->nalu_type == H264_NALU_TYPE_IDR)) {
    RK_U32 first_mb_in_slice = 0;
    ...
    READ_UE(p_bitctx, &first_mb_in_slice);
    if (first_mb_in_slice == 0) {
        ...
        if (p_Cur->p_Dec->have_slice_data) {
            p_Cur->p_Dec->is_new_frame = 1;
        }
        p_Cur->p_Dec->have_slice_data = 1;
    }
```

— a slice with `first_mb_in_slice == 0`, or a standalone SEI/SPS/PPS/AUD NAL
following slice data (the branch just above). There is **no** check that the
slices of a picture are contiguous or complete.

Consequence: with `split_parse=1` and slice 0 lost, the surviving slices are
appended to the *previous* access unit, and a frame disappears from the output.
Feeding one complete access unit per `MppPacket` with `split_parse=0` sidesteps
the whole mechanism, because the packet boundary is the access-unit boundary.

---

## 5. Error flag values

`inc/mpp_frame.h:336-358`:

```c
MPP_FRAME_ERR_UNKNOW       = 0x0001,
MPP_FRAME_ERR_UNSUPPORT    = 0x0002,
MPP_FRAME_ERR_DEC_INVALID  = 0x0010,   /* "the pixel data is all invalid" */
MPP_FRAME_ERR_DEC_HW_ERR   = 0x0100,
MPP_FRAME_ERR_DEC_MISS_REF = 0x0200,
```

`h264d_api.c:709-716` decides which one:

```c
if (task_err) {                                  /* parse_err || ref_err */
    err_mark |= MPP_FRAME_ERR_DEC_INVALID;       /* 0x010 — and hardware was skipped */
    goto DONE;
}
if (hw_dec_err) {
    err_mark |= MPP_FRAME_ERR_DEC_HW_ERR;        /* 0x100 — hardware ran and complained */
    goto DONE;
}
```

So the signature `0x100` followed by an unbroken run of `0x010` reads directly
as: *the hardware decoded one damaged frame, and then MPP stopped using the
hardware.*

---

## 6. Downstream consumers make it worse

FFmpeg's `rkmppdec.c` never calls `MPP_DEC_SET_DISABLE_ERROR`, and treats any
flagged frame as fatal:

```c
else if (mpp_frame_get_errinfo(mppframe)) {
    av_log(avctx, AV_LOG_ERROR, "Received a errinfo frame.\n");
    ret = AVERROR_UNKNOWN;
    goto fail;
}
```

MPP's own `mpi_dec_test` also refuses to write flagged frames to its output
file, which is why casual testing suggests a flagged frame contains nothing:

```c
if (data->fp_output && !err_info)
    dump_mpp_frame_to_file(frame, data->fp_output);
```

Both behaviours discard pictures that are, in the measured cases, perfectly
watchable.
