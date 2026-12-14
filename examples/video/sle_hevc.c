// SPDX-License-Identifier: AGPL-3.0-only
// Synchronous 720p30 NV12 to Annex B, one HEVC access unit per call.
#include <libavcodec/avcodec.h>
#include <libavutil/opt.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
enum {
    WIDTH = 1280,
    HEIGHT = 720
};
struct hevc {
    AVCodecContext *ctx;
    AVFrame *frame;
    AVPacket *pkt;
    int64_t pts;
};
void hevc_close(struct hevc *h) {
    if (!h)
        return;
    av_packet_free(&h->pkt);
    av_frame_free(&h->frame);
    avcodec_free_context(&h->ctx);
    free(h);
}
static void set_rate(AVCodecContext *ctx, int kbps) {
    ctx->bit_rate = kbps * 1000;
    ctx->rc_max_rate = ctx->bit_rate;
}
struct hevc *hevc_open(int kbps) {
    const AVCodec *codec = avcodec_find_encoder_by_name("hevc_qsv");
    if (!codec || kbps < 1 || kbps > 2000)
        return NULL;
    struct hevc *h = calloc(1, sizeof(*h));
    if (!h)
        return NULL;
    AVCodecContext *ctx = h->ctx = avcodec_alloc_context3(codec);
    AVFrame *f = h->frame = av_frame_alloc();
    h->pkt = av_packet_alloc();
    if (!ctx || !f || !h->pkt)
        goto fail;
    ctx->width = f->width = WIDTH;
    ctx->height = f->height = HEIGHT;
    ctx->pix_fmt = f->format = AV_PIX_FMT_NV12;
    ctx->framerate = (AVRational){30, 1};
    ctx->time_base = (AVRational){1, 30};
    ctx->gop_size = 60;
    ctx->max_b_frames = 0;
    ctx->rc_buffer_size = 140000;
    set_rate(ctx, kbps);
    // Allow in-stream bitrate resets without announcing a fixed HRD schedule.
    // oneVPL defines MFX_CODINGOPTION_OFF as 32.
    if (av_opt_set(
            ctx->priv_data,
            "qsv_params",
            "mfxExtCodingOption.NalHrdConformance=32:mfxExtCodingOption.VuiNalHrdParameters=32",
            0)
            < 0
        || av_frame_get_buffer(f, 32) < 0 || av_opt_set(ctx->priv_data, "preset", "slow", 0) < 0
        || av_opt_set_int(ctx->priv_data, "async_depth", 1, 0) < 0
        || av_opt_set_int(ctx->priv_data, "low_delay_brc", 1, 0) < 0
        || av_opt_set_int(ctx->priv_data, "max_frame_size", 8500, 0) < 0
        || avcodec_open2(ctx, codec, NULL) < 0)
        goto fail;
    return h;
fail:
    hevc_close(h);
    return NULL;
}
// The returned pointer remains valid until the next encode or close.
int hevc_encode(struct hevc *h, const uint8_t *nv12, size_t bytes, int kbps, uint8_t **out) {
    if (!h || !nv12 || !out || bytes != WIDTH * HEIGHT * 3 / 2 || kbps < 1 || kbps > 2000)
        return AVERROR(EINVAL);
    AVFrame *f = h->frame;
    int rc = av_frame_make_writable(f);
    if (rc < 0)
        return rc;
    for (int plane = 0; plane < 2; plane++)
        for (int y = 0; y < (HEIGHT >> plane); y++) {
            memcpy(f->data[plane] + f->linesize[plane] * y, nv12, WIDTH);
            nv12 += WIDTH;
        }
    f->pts = h->pts++;
    set_rate(h->ctx, kbps);
    av_packet_unref(h->pkt);
    rc = avcodec_send_frame(h->ctx, f);
    if (rc < 0)
        return rc;
    rc = avcodec_receive_packet(h->ctx, h->pkt);
    if (rc < 0)
        return rc;
    *out = h->pkt->data;
    return h->pkt->size;
}
