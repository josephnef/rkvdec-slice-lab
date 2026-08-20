# Raw logs

`slice_probe` output from the runs quoted in [../docs/FINDINGS.md](../docs/FINDINGS.md).
One line per output frame:

```
frame   25 err 100 discard 0
```

`err` is `mpp_frame_get_errinfo()` in hex, `discard` is `mpp_frame_get_discard()`.
See [REPRODUCE.md §6](../docs/REPRODUCE.md) for the flag values.

## `synthetic/`

1280x720, 90 frames of `testsrc2`, 4 slices per picture, MPP `develop` @ `c08762eb`
on RK3588 vendor kernel 6.1.115.

| log | what was done |
|---|---|
| `h264_base.log` | clean reference decode |
| `h264_drop_s1.log` | slice 1 of 4 dropped on AU 10,20,…,80 |
| `h264_drop_s0.log` | slice 0 dropped — the picture-parameter-carrying slice |
| `h264_drop_s3.log` | last slice dropped |
| `h264_drop_s1_de.log` | same as `drop_s1` with `base:disable_error=1` |
| `h264_dropau.log` | whole access units dropped |
| `h264ir_base.log` | intra-refresh, 300-frame refresh period, clean |
| `h264ir_drop_s1.log` | one slice lost once at AU 20 — **shows the freeze latch** |
| `h264ir_repair_s1.log` | same loss, repaired by replaying the previous slice |
| `h264ir_dropau.log` | intra-refresh, whole AU dropped |

`h264ir_drop_s1.log` is the interesting one: `0x100` on frame 20 then an
unbroken run of `0x010` to the end of the clip. That is MPP having stopped
submitting to hardware. Note this log captures *one* run — the same command
produces a stable `1` on other runs. See [FINDINGS.md §4](../docs/FINDINGS.md).

## `camera/`

Real OpenIPC SigmaStar SSC30KQ output, 2560x1920, 161 frames, IDR every 20
frames. 8-slice H.264 and 4-slice H.265.

| log | what was done |
|---|---|
| `ss264_noslice.log` / `ss265_noslice.log` | single-slice control, decodes clean |
| `ss264_slice.log` / `ss265_slice.log` | multi-slice, clean — output is bit-identical to libavcodec |
| `ss264_slice_aud.log` / `ss265_slice_aud.log` | same with AUDs inserted (no difference) |
| `ss264_drop_s3.log` | slice 3 of 8 dropped at AU 25/65/105/145 |
| `ss264_repair_s3.log` | same losses repaired by slice replay — 0 flags |
| `ss264_dropau.log` | whole access units dropped |
| `ss265_drop_s2.log` | slice segment 2 of 4 dropped — **0 flags on every frame despite visible corruption** |
| `ss265_repair_s2.log` | same, repaired |

`ss264_drop_s3.log` shows all four behaviours in one file: AU 25 and AU 145
flagged a single frame; AU 65 and AU 105 latched (`0x100` then `0x010` until the
next IDR). Four identical loss events, two outcomes.
