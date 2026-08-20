# Rockchip: fixing the software vs repairing the bitstream

Re-run after a power cycle, 2026-08-20. RK3588, MPP develop c08762eb,
real SigmaStar 8-slice H.264, slice 3 removed from AU 25/65/105/145.

```

########## does the decoder keep decoding? 6 runs, consumer reads every frame ####
  (errinfo-flagged frames per run: small and stable is healthy,
   a large number means the freeze latch fired)
  default:                          33 18 46 46 32 46 
  base:disable_error=1:             5 4 5 5 5 5 
  repaired bitstream:               0 0 0 0 0 0 

########## picture quality — clean reference, then each treatment ##########
fix_clean                  frames=162   errflag=0     yuv_frames=161
fix_drop                   frames=162   errflag=23    yuv_frames=161
```

## Freeze and damage, whole stream

```
      25   38.03   8.16     232  47-64
      26   38.09   8.16     232  47-64
    freeze check (whole stream): FREEZE LATCH: 21 frame pairs are bit-identical at period 6 (e.g. 60==66, 61==67)
---- dropped, disable_error=1
    60/161 frames differ
     frm    psnr   pix% maxdiff  dirty MB-rows
      25   38.03   8.16     232  47-64
      26   38.09   8.16     232  47-64
    freeze check (whole stream): no latch: consecutive frames all differ, decoder kept running
---- repaired bitstream
    60/161 frames differ
     frm    psnr   pix% maxdiff  dirty MB-rows
      25   64.10   0.86      35  47-64
      26   64.08   0.87      35  47-64
    freeze check (whole stream): no latch: consecutive frames all differ, decoder kept running

########## head to head inside a window where the latch fired ##########
  (watch the dirty-rows column, not the dB: a frozen frame is numerically
   close everywhere and wrong everywhere, which flatters its PSNR)
---- dropped, default
      65   38.02   7.95     230  47-64
      66   52.19  18.59      35  0-119
      67   52.76  16.66      35  0-119
      68   53.23  15.47      35  0-119
      69   53.51  14.88      44  0-119
      70   53.73  14.42      44  0-119
      71   37.93  19.87     230  0-119
      72   50.69  25.87      36  0-119
---- dropped, disable_error=1
      65   38.02   7.95     230  47-64
      66   38.03   7.93     230  47-64
      67   38.03   7.92     230  47-64
      68   38.04   7.91     230  46-64
      69   38.04   7.91     230  46-64
      70   38.06   7.89     230  46-64
      71   38.05   7.88     230  46-64
      72   38.04   7.88     230  46-64
---- repaired bitstream
      65   63.46   0.92      66  47-64
      66   63.48   0.91      66  47-64
      67   63.47   0.91      66  47-64
      68   63.48   0.91      66  47-64
      69   63.48   0.91      66  47-64
      70   63.49   0.91      66  47-64
      71   63.46   0.92      66  47-64
      72   63.46   0.92      66  47-64

Read it as: a large errinfo count with a 'FREEZE LATCH' line means the
decoder stopped and the picture is stale. disable_error should show a small
stable count, no latch, and damage confined to the lost slice's rows.
```
