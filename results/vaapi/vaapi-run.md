# VAAPI runs — Radxa X4 (Intel N100), iHD 25.2.3, ffmpeg 7.1.5

Same SigmaStar streams, byte-identical to the ones fed to RKVDEC.

## H.264, 8 slices/picture, slice 3 lost at AU 25/65/105/145

```
== sstar_slice16.h264, 2560x1920, h264
== vainfo: Driver version: Intel iHD driver for Intel(R) Gen Graphics - 25.2.3 ()

########## clean / damaged / repaired ##########
  (readback = frames the CPU got; on_gpu_frames = frames the GPU produced)
  clean                  readback=161    gpu_decode=OK     on_gpu_frames=161
  slice dropped          readback=25     gpu_decode=OK     on_gpu_frames=161
  slice replayed         readback=25     gpu_decode=OK     on_gpu_frames=161

########## is the readback failure deterministic? 5 runs ##########
  slice dropped: 25 25 25 25 25   (frames before it stops; 161 = survived)

########## what the GPU actually produced ##########
  (compare the on-GPU re-encodes: both sides carry identical re-encode
   distortion, so it cancels and only the slice loss shows)
---- drop
111/161 frames differ
 frm    psnr   pix% maxdiff  dirty MB-rows
  25   69.27   0.35      33  47-64
---- repair
111/161 frames differ
 frm    psnr   pix% maxdiff  dirty MB-rows
  25   69.27   0.35      33  47-64

########## exact failure, and what libavcodec says ##########
  drop:   [AVHWFramesContext @ 0x7f6ab80aeb80] Failed to sync surface 0xa: 23 (internal decoding error).
  repair:       1 [h264 @ 0x562114398180] Frame num change from 5 to 4
  repair:       1 [h264 @ 0x562114398180] decode_slice_header error
```

## H.265, 4 slice segments/picture, segment 2 lost

```
== sstar_slice16.h265, 2560x1920, h265
== vainfo: Driver version: Intel iHD driver for Intel(R) Gen Graphics - 25.2.3 ()

########## clean / damaged / repaired ##########
  (readback = frames the CPU got; on_gpu_frames = frames the GPU produced)
  clean                  readback=161    gpu_decode=OK     on_gpu_frames=161
  slice dropped          readback=161    gpu_decode=OK     on_gpu_frames=161
  slice replayed         readback=161    gpu_decode=OK     on_gpu_frames=161

########## is the readback failure deterministic? 5 runs ##########
  slice dropped: 161 161 161 161 161   (frames before it stops; 161 = survived)

########## what the GPU actually produced ##########
  (compare the on-GPU re-encodes: both sides carry identical re-encode
   distortion, so it cancels and only the slice loss shows)
---- drop
111/161 frames differ
 frm    psnr   pix% maxdiff  dirty MB-rows
  25   62.97   2.42      41  63-99
---- repair
111/161 frames differ
 frm    psnr   pix% maxdiff  dirty MB-rows
  25   42.95   8.47     112  63-99

########## exact failure, and what libavcodec says ##########
```
