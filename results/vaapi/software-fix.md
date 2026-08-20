# VAAPI: fixing the software instead of repairing the bitstream

Radxa X4, Intel N100, iHD 25.2.3, ffmpeg 7.1.5. Damaged stream is the
SigmaStar 8-slice H.264 with slice 3 removed from AU 25/65/105/145.

## No existing ffmpeg tolerance flag helps

```
### can stock ffmpeg be told to tolerate it? (161 = fixed, 25 = still dies)
  (nothing)                                  frames=25
  -fflags +output_corrupt                    frames=25
  -flags2 +ignore_err                        frames=25
  -err_detect ignore_err                     frames=25
  -hwaccel_flags +ignore_err                 frames=25
  -hwaccel_flags +unsafe_output              frames=25
  all of the above                           frames=25
```

## Downgrading only VA_STATUS_ERROR_DECODING_ERROR recovers everything

```
### baseline: stock ffmpeg on the damaged H.264
  frames: 25
### with the shim (only status 23 downgraded)
[vasync_shim] downgraded 4 VA_STATUS_ERROR_DECODING_ERROR to SUCCESS
  frames: 161
```

## The recovered picture, raw comparison against a clean VAAPI decode

```
ref frames=161 test frames=161 comparing=161
60/161 frames differ
 frm    psnr   pix% maxdiff  dirty MB-rows
  25   69.88   0.24      35  47-64
  26   69.91   0.25      35  47-64
  27   69.84   0.26      35  47-64
  28   69.79   0.27      35  47-64
```

Damage confined to the lost slice (rows 48-63) plus one deblocking row.
Nothing was wrong with the surface ffmpeg was discarding.
