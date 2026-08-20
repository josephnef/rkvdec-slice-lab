/*
 * slice_probe.c — feed H.264/H.265 to Rockchip MPP and report per-frame error state.
 *
 * Unlike mpi_dec_test, this always dumps every returned frame (mpi_dec_test skips
 * frames whose errinfo is set), and it can feed one access unit per MppPacket,
 * which is the "I already have a whole frame from shared memory" case.
 *
 * Input is either a raw Annex-B stream (-m split) or a length-prefixed access-unit
 * file produced by nalcut.py --framed (-m au).
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "rk_mpi.h"
#include "mpp_frame.h"
#include "mpp_packet.h"
#include "mpp_buffer.h"

#define CHUNK (2 * 1024 * 1024)

typedef struct {
    MppCtx          ctx;
    MppApi         *mpi;
    MppBufferGroup  grp;
    FILE           *fout;
    int             frames;
    int             err_frames;
    int             discard_frames;
    int             eos_seen;
} Probe;

static void dump_frame(MppFrame frame, FILE *fp)
{
    MppBuffer buf = mpp_frame_get_buffer(frame);
    RK_U32 w  = mpp_frame_get_width(frame);
    RK_U32 h  = mpp_frame_get_height(frame);
    RK_U32 hs = mpp_frame_get_hor_stride(frame);
    RK_U32 vs = mpp_frame_get_ver_stride(frame);
    RK_U8 *base;
    RK_U32 i;

    if (!buf || !fp)
        return;
    base = (RK_U8 *)mpp_buffer_get_ptr(buf);
    for (i = 0; i < h; i++)
        fwrite(base + i * hs, 1, w, fp);
    base += (size_t)hs * vs;
    for (i = 0; i < h / 2; i++)
        fwrite(base + i * hs, 1, w, fp);
}

/* returns 1 when the eos frame has been seen */
static int drain(Probe *p)
{
    while (1) {
        MppFrame frame = NULL;

        if (p->mpi->decode_get_frame(p->ctx, &frame) || !frame)
            return 0;

        if (mpp_frame_get_info_change(frame)) {
            RK_U32 buf_size = mpp_frame_get_buf_size(frame);

            printf("info change %ux%u stride %ux%u fmt %x bufsize %u\n",
                   mpp_frame_get_width(frame), mpp_frame_get_height(frame),
                   mpp_frame_get_hor_stride(frame), mpp_frame_get_ver_stride(frame),
                   mpp_frame_get_fmt(frame), buf_size);

            if (!p->grp)
                mpp_buffer_group_get_internal(&p->grp, MPP_BUFFER_TYPE_ION);
            mpp_buffer_group_limit_config(p->grp, buf_size, 24);
            p->mpi->control(p->ctx, MPP_DEC_SET_EXT_BUF_GROUP, p->grp);
            p->mpi->control(p->ctx, MPP_DEC_SET_INFO_CHANGE_READY, NULL);
            mpp_frame_deinit(&frame);
            continue;
        }

        {
            RK_U32 e = mpp_frame_get_errinfo(frame);
            RK_U32 d = mpp_frame_get_discard(frame);

            printf("frame %4d err %x discard %x\n", p->frames, e, d);
            if (e) p->err_frames++;
            if (d) p->discard_frames++;
            dump_frame(frame, p->fout);
            p->frames++;
        }

        if (mpp_frame_get_eos(frame)) {
            mpp_frame_deinit(&frame);
            p->eos_seen = 1;
            return 1;
        }
        mpp_frame_deinit(&frame);
    }
}

int main(int argc, char **argv)
{
    const char *in_path = NULL, *out_path = NULL, *mode = "split";
    MppCodingType coding = MPP_VIDEO_CodingAVC;
    RK_U32 disable_error = 0, immediate_out = 0;
    MppDecCfg cfg = NULL;
    FILE *fin = NULL;
    RK_U8 *buf = NULL;
    Probe p;
    int i, pkt_eos = 0;

    memset(&p, 0, sizeof(p));

    for (i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-i") && i + 1 < argc) in_path = argv[++i];
        else if (!strcmp(argv[i], "-o") && i + 1 < argc) out_path = argv[++i];
        else if (!strcmp(argv[i], "-m") && i + 1 < argc) mode = argv[++i];
        else if (!strcmp(argv[i], "-c") && i + 1 < argc)
            coding = strcmp(argv[++i], "h265") ? MPP_VIDEO_CodingAVC : MPP_VIDEO_CodingHEVC;
        else if (!strcmp(argv[i], "--disable-error")) disable_error = 1;
        else if (!strcmp(argv[i], "--immediate-out")) immediate_out = 1;
        else {
            fprintf(stderr, "usage: %s -i in -o out.yuv -c h264|h265 -m split|au"
                    " [--disable-error] [--immediate-out]\n", argv[0]);
            return 1;
        }
    }
    if (!in_path) return 1;

    fin = fopen(in_path, "rb");
    if (!fin) { perror("open input"); return 1; }
    if (out_path) p.fout = fopen(out_path, "wb");

    if (mpp_create(&p.ctx, &p.mpi)) { fprintf(stderr, "mpp_create failed\n"); return 1; }
    if (mpp_init(p.ctx, MPP_CTX_DEC, coding)) { fprintf(stderr, "mpp_init failed\n"); return 1; }

    mpp_dec_cfg_init(&cfg);
    p.mpi->control(p.ctx, MPP_DEC_GET_CFG, cfg);
    mpp_dec_cfg_set_u32(cfg, "base:split_parse", !strcmp(mode, "split"));
    mpp_dec_cfg_set_u32(cfg, "base:disable_error", disable_error);
    if (p.mpi->control(p.ctx, MPP_DEC_SET_CFG, cfg))
        fprintf(stderr, "MPP_DEC_SET_CFG failed\n");
    if (immediate_out) {
        RK_U32 v = 1;
        p.mpi->control(p.ctx, MPP_DEC_SET_IMMEDIATE_OUT, &v);
    }

    buf = malloc(CHUNK);

    while (!p.eos_seen) {
        size_t len = 0;
        MppPacket packet = NULL;
        int pkt_done = 0;

        if (!pkt_eos) {
            if (!strcmp(mode, "au")) {
                RK_U8 hdr[4];
                if (fread(hdr, 1, 4, fin) == 4) {
                    size_t want = hdr[0] | (hdr[1] << 8) | (hdr[2] << 16) | ((size_t)hdr[3] << 24);
                    if (want > CHUNK) { fprintf(stderr, "AU too big %zu\n", want); break; }
                    len = fread(buf, 1, want, fin);
                }
            } else {
                len = fread(buf, 1, 262144, fin);
            }
        }

        mpp_packet_init(&packet, buf, len);
        mpp_packet_set_pos(packet, buf);
        mpp_packet_set_length(packet, len);
        if (!len) { mpp_packet_set_eos(packet); pkt_eos = 1; }

        {
            int guard = 0;

            while (!pkt_done && guard++ < 20000) {
                if (MPP_OK == p.mpi->decode_put_packet(p.ctx, packet))
                    pkt_done = 1;
                else
                    usleep(1000);
                if (drain(&p))
                    break;
            }
        }
        mpp_packet_deinit(&packet);

        if (pkt_eos) {
            int spin = 0;

            while (!p.eos_seen && spin++ < 3000) {
                if (!drain(&p))
                    usleep(1000);
            }
            break;
        }
    }

    printf("SUMMARY frames=%d err=%d discard=%d\n", p.frames, p.err_frames, p.discard_frames);
    if (p.fout) fclose(p.fout);
    fclose(fin);
    free(buf);
    mpp_dec_cfg_deinit(cfg);
    p.mpi->reset(p.ctx);
    mpp_destroy(p.ctx);
    if (p.grp) mpp_buffer_group_put(p.grp);
    return 0;
}
