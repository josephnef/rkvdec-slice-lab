# Samples

2 seconds of real SigmaStar VENC output, so the camera experiments can be run
without a camera.

| file | codec | geometry |
|---|---|---|
| `sstar_slice16_2s.h264` | H.264 Main | 2560x1920, 40 AUs, **8 slices per picture** |
| `sstar_slice16_2s.h265` | HEVC Main | 2560x1920, 40 AUs, **4 slice segments per picture** |

Captured from an OpenIPC SSC30KQ (Infinity6B0) running majestic
`master+c5bf196` with `video0.sliceUnits=16`, 20 fps, IDR every 20 frames.
Annex-B elementary streams, no container. Neither carries AUD NALs.

To use them with `scripts/50-camera-matrix.sh`, copy them into `$CORPUS` under
the names the script expects:

```bash
cp samples/sstar_slice16_2s.h264 "$CORPUS/sstar_slice.h264"
cp samples/sstar_slice16_2s.h265 "$CORPUS/sstar_slice.h265"
```

The script also wants single-slice controls (`sstar_noslice.h264/.h265`). If you
have no camera, either capture your own with `sliceUnits=0` or skip the control
rows — the loss experiments only need the sliced streams.

Inspect the slice structure with:

```bash
python3 tools/nalcut.py samples/sstar_slice16_2s.h264 --codec h264 --mode list | head
```
