# Verification run

The repo executed from scratch on a clean board on 2026-08-20, to confirm
the documented numbers are reproducible from these scripts and not just from
the ad-hoc commands they were originally measured with.

## `./scripts/00-build-mpp.sh` (tail)

```
decoder hardware reported by the kernel:
---- SUPPORT DEVICES ----
DEVICE[ 1]:VDPU2     
DEVICE[ 3]:VDPU2_PP  
DEVICE[ 4]:AV1DEC    HW_ID:0x80019000
DEVICE[ 9]:RKVDEC    HW_ID:0x53813f05
DEVICE[12]:AVSPLUS_DECHW_ID:0x67315178
DEVICE[13]:RKJPEGD   HW_ID:0xdb1f0005
DEVICE[16]:RKVENC    HW_ID:0x50603312
DEVICE[18]:VEPU2     
DEVICE[19]:VEPU2     
DEVICE[28]:IEP2      

OK. Next: ./scripts/10-make-corpus.sh
```

## `./scripts/10-make-corpus.sh && ./scripts/20-synthetic-matrix.sh`

```
== H.265, 4 slices
x265 [error]: unable to set thread affinity for NUMA node mask
x265 [error]: unable to set thread affinity for NUMA node mask

== slice geometry check (expect 4 VCL NALs per AU)
AU    0: AUD SPS PPS SEI IDR(fmb=0,3886B) IDR(fmb=880,2828B) IDR(fmb=1840,7508B) IDR(fmb=2720,6976B)
AU    1: AUD SLICE(fmb=0,1042B) SLICE(fmb=880,304B) SLICE(fmb=1840,5933B) SLICE(fmb=2720,5260B)
Exception ignored in: <_io.TextIOWrapper name='<stdout>' mode='w' encoding='utf-8'>
BrokenPipeError: [Errno 32] Broken pipe
=====================
########## H.264 — one complete access unit per packet (split_parse=0) #########
h264_base                  frames=91    errflag=0     yuv_frames=90
h264_drop_s1               frames=91    errflag=17    yuv_frames=90
h264_drop_s0               frames=91    errflag=8     yuv_frames=90
h264_drop_s3               frames=91    errflag=8     yuv_frames=90
h264_trunc_s1              frames=91    errflag=8     yuv_frames=90
h264_repair_s1             frames=91    errflag=0     yuv_frames=90
h264_dropau                frames=83    errflag=72    yuv_frames=82

########## H.264 — raw byte stream, MPP finds the boundaries (split_parse=1) ####
h264_sp_base               frames=90    errflag=0     yuv_frames=90
h264_sp_drop_s1            frames=90    errflag=35    yuv_frames=90
h264_sp_drop_s0            frames=82    errflag=72    yuv_frames=82

########## H.265 — one complete access unit per packet ##########################
h265_base                  frames=91    errflag=0     yuv_frames=90
h265_drop_s1               frames=91    errflag=0     yuv_frames=90
h265_drop_s0               frames=83    errflag=72    yuv_frames=82
h265_drop_s3               frames=91    errflag=80    yuv_frames=90
h265_repair_s1             frames=91    errflag=0     yuv_frames=90

########## picture quality vs the clean decode #################################
---- h264_drop_s1
80/90 frames differ
 frm    psnr   pix% maxdiff  dirty MB-rows
  10   29.41   2.81     130  10-23
  11   29.40   2.83     130  10-24
  12   29.40   2.84     130  10-24
---- h264_repair_s1
80/90 frames differ
 frm    psnr   pix% maxdiff  dirty MB-rows
  10   36.71   1.47     136  10-23
  11   37.15   1.58     136  10-24
  12   37.36   1.75     136  10-24
---- h264_trunc_s1
80/90 frames differ
 frm    psnr   pix% maxdiff  dirty MB-rows
  10   28.50   8.06     193  15-40
  11   28.77   7.93     193  16-40
  12   28.70   7.83     193  16-40
---- h264_drop_s3
80/90 frames differ
 frm    psnr   pix% maxdiff  dirty MB-rows
  10   38.33   2.39     115  33-40
  11   41.29   2.32      98  33-40
  12   41.50   2.16      85  33-40
---- h265_drop_s1
80/90 frames differ
 frm    psnr   pix% maxdiff  dirty MB-rows
  10   28.81   8.27     135  11-24,27-40
  11   29.47   7.98     138  11-25,27-40
  12   29.17   8.32     152  11-40
---- h265_repair_s1
80/90 frames differ
 frm    psnr   pix% maxdiff  dirty MB-rows
  10   40.01   1.68     114  12-23
  11   39.52   1.66     114  12-24
  12   39.69   1.66     113  12-25

OK. Next: ./scripts/30-latch-race.sh
```

## `N=8 ./scripts/30-latch-race.sh`

```
One slice lost once at AU20, intra-refresh, no IDR. 8 runs each.
Numbers are 'how many of the 90 output frames carried an errinfo flag'.
A stable 1 means only the damaged frame was flagged. Anything large means
MPP latched and stopped submitting to hardware until the end of the clip.

idle consumer:                    1 1 1 1 1 1 1 1 
consumer touches every frm:       1 1 30 1 2 22 1 1 
  + base:disable_error=1:         1 1 1 1 2 2 1 1 
  + all threads on 1 CPU:         1 1 70 1 1 1 1 1 
repaired slice instead:           0 0 0 0 0 0 0 0 

Expected shape of the result (see docs/FINDINGS.md §4):
  idle consumer            -> stable, small
  consumer touches frames  -> erratic, often latches to ~70
  + disable_error=1        -> stable, small
  + single CPU             -> stable 1 (serialises the racing threads)
  repaired slice           -> 0 every run

Proof the latched frames are not decoded at all — inside a latched region
the output repeats with the buffer-pool period, bit for bit:
  python3 /home/orangepi/rkvdec-slice-lab/tools/freeze_check.py /home/orangepi/slicelab/out/ir300_drop.yuv -w 1280 -H 720 --from 21 --to 60
```

Note the `single CPU` row latching once (`1 1 70 1 1 1 1 1`). An earlier 8-run
sample was clean, which we had initially read as "pinning fixes it". It does
not — it only makes the race rare. FINDINGS.md §4.3 was corrected accordingly.

## Freeze proof, caught automatically by the same script

```
90 frames in /home/orangepi/slicelab/out/latched.yuv; scanning 21..70
  FREEZE LATCH: 8 frame pairs are bit-identical at period 5 (e.g. 21==26, 22==27)
  -> MPP stopped decoding and is recycling 5 stale pool buffers.

  frame-to-frame max luma delta:
     21-> 22   136
     22-> 23   134
     23-> 24   146
     24-> 25   133
     25-> 26   140
     26-> 27   136
     27-> 28   134
     28-> 29   146
     29-> 30   133
     30-> 31   140
     31-> 32   136
     32-> 33   134

   control — the same clip with the slice REPAIRED instead of dropped:
  no latch: consecutive frames all differ, decoder kept running
```
