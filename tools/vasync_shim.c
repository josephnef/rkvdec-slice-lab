/*
 * vasync_shim.c — prove that the VA-API surface ffmpeg throws away is usable.
 *
 * ffmpeg dies on the first picture that lost a slice because
 * libavutil/hwcontext_vaapi.c does:
 *
 *     vas = vaSyncSurface(hwctx->display, surface_id);
 *     if (vas != VA_STATUS_SUCCESS) {
 *         av_log(..., "Failed to sync surface %#x: %d (%s).\n", ...);
 *         return AVERROR(EIO);
 *     }
 *
 * The driver returns VA_STATUS_ERROR_DECODING_ERROR (23) — "some macroblocks in
 * this surface came from a slice I never received" — and ffmpeg treats that as
 * a transport failure rather than as a quality annotation.
 *
 * This shim intercepts vaSyncSurface and downgrades exactly that one status to
 * success, leaving every other error untouched. If the frames that come out are
 * good, the surface was always good and the fatal error is pure policy.
 *
 *   gcc -shared -fPIC -O2 -o vasync_shim.so vasync_shim.c -ldl
 *   LD_PRELOAD=$PWD/vasync_shim.so ffmpeg -hwaccel vaapi ...
 *
 * This is a DIAGNOSTIC, not a fix. The real fix belongs in ffmpeg: keep the
 * frame and mark it AV_FRAME_FLAG_CORRUPT so the application can decide.
 */

#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>

typedef int VAStatus;
typedef void *VADisplay;
typedef unsigned int VASurfaceID;

#define VA_STATUS_SUCCESS               0x00000000
#define VA_STATUS_ERROR_DECODING_ERROR  0x00000017  /* 23 */

static unsigned long downgraded;

__attribute__((destructor)) static void report(void)
{
    if (downgraded)
        fprintf(stderr, "[vasync_shim] downgraded %lu VA_STATUS_ERROR_DECODING_ERROR "
                        "to SUCCESS\n", downgraded);
}

VAStatus vaSyncSurface(VADisplay dpy, VASurfaceID render_target)
{
    static VAStatus (*real)(VADisplay, VASurfaceID);
    VAStatus st;

    if (!real) {
        real = dlsym(RTLD_NEXT, "vaSyncSurface");
        if (!real) {
            fprintf(stderr, "[vasync_shim] cannot resolve vaSyncSurface\n");
            abort();
        }
    }

    st = real(dpy, render_target);
    if (st == VA_STATUS_ERROR_DECODING_ERROR) {
        downgraded++;
        return VA_STATUS_SUCCESS;
    }
    return st;
}
