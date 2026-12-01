#include "FFmpegShim.h"

#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>

static pthread_mutex_t g_vt_hw_mutex = PTHREAD_MUTEX_INITIALIZER;
static AVBufferRef *_Nullable g_vt_hw_device_ctx = NULL;

static AVBufferRef *_Nullable retain_shared_videotoolbox_ctx(void) {
    pthread_mutex_lock(&g_vt_hw_mutex);
    if (!g_vt_hw_device_ctx) {
        AVBufferRef *created = NULL;
        if (av_hwdevice_ctx_create(&created, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) >= 0 && created) {
            g_vt_hw_device_ctx = created;
        }
    }
    AVBufferRef *ref = g_vt_hw_device_ctx ? av_buffer_ref(g_vt_hw_device_ctx) : NULL;
    pthread_mutex_unlock(&g_vt_hw_mutex);
    return ref;
}

static void write_err(char *buf, size_t len, int err, const char *fallback) {
    if (!buf || len == 0) {
        return;
    }
    if (err < 0) {
        av_strerror(err, buf, len);
    } else if (fallback) {
        snprintf(buf, len, "%s", fallback);
    } else {
        buf[0] = '\0';
    }
}

int ff_is_eagain(int err) {
    return err == AVERROR(EAGAIN);
}

int ff_is_eof(int err) {
    return err == AVERROR_EOF;
}

int64_t ff_nopts_value(void) {
    return AV_NOPTS_VALUE;
}

int ff_time_base(void) {
    return AV_TIME_BASE;
}

int ff_seek_flag_backward(void) {
    return AVSEEK_FLAG_BACKWARD;
}

void ff_error_string(int err, char *buf, size_t len) {
    write_err(buf, len, err, "Unknown FFmpeg error");
}

static enum AVPixelFormat ff_get_videotoolbox_format(
    AVCodecContext *ctx,
    const enum AVPixelFormat *pix_fmts
) {
    (void)ctx;
    enum AVPixelFormat fallback = AV_PIX_FMT_NONE;
    for (const enum AVPixelFormat *p = pix_fmts; *p != AV_PIX_FMT_NONE; p++) {
        if (*p == AV_PIX_FMT_VIDEOTOOLBOX) {
            return *p;
        }
        if (fallback == AV_PIX_FMT_NONE) {
            fallback = *p;
        }
    }
    return fallback;
}

static int codec_supports_videotoolbox(const AVCodec *codec) {
    for (int i = 0;; i++) {
        const AVCodecHWConfig *config = avcodec_get_hw_config(codec, i);
        if (!config) {
            return 0;
        }
        if ((config->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) &&
            config->device_type == AV_HWDEVICE_TYPE_VIDEOTOOLBOX) {
            return 1;
        }
    }
}

static int open_decoder_common(
    AVStream *stream,
    int allow_hw,
    int is_video,
    int max_threads,
    AVCodecContext **out_ctx,
    int *out_is_hw,
    char *err_buf,
    size_t err_len
) {
    if (!stream || !stream->codecpar || !out_ctx) {
        write_err(err_buf, err_len, 0, "Invalid stream or output context");
        return AVERROR(EINVAL);
    }

    *out_ctx = NULL;
    if (out_is_hw) {
        *out_is_hw = 0;
    }

    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    if (!codec) {
        write_err(err_buf, err_len, 0, "No decoder found for codec");
        return AVERROR_DECODER_NOT_FOUND;
    }

    AVCodecContext *ctx = avcodec_alloc_context3(codec);
    if (!ctx) {
        write_err(err_buf, err_len, 0, "Failed to allocate AVCodecContext");
        return AVERROR(ENOMEM);
    }

    int ret = avcodec_parameters_to_context(ctx, stream->codecpar);
    if (ret < 0) {
        write_err(err_buf, err_len, ret, NULL);
        avcodec_free_context(&ctx);
        return ret;
    }

    ctx->pkt_timebase = stream->time_base;

    int hw_enabled = 0;
    if (is_video && allow_hw && codec_supports_videotoolbox(codec)) {
        AVBufferRef *hw_device_ctx = retain_shared_videotoolbox_ctx();
        if (hw_device_ctx) {
            ctx->hw_device_ctx = hw_device_ctx;
            ctx->get_format = ff_get_videotoolbox_format;
            hw_enabled = 1;
        }
    }

    if (is_video) {
        if (hw_enabled) {
            // VideoToolbox decodes asynchronously in hardware; single-threaded parsing avoids unused per-thread SW frame DPBs (~120 MB saved on 4K).
            ctx->thread_count = 1;
        } else {
            ctx->thread_count = (max_threads > 0) ? max_threads : 4;
        }
    } else {
        ctx->thread_count = 0;
    }

    ret = avcodec_open2(ctx, codec, NULL);
    if (ret < 0 && hw_enabled) {
        // Retry in software mode if VideoToolbox refuses the stream configuration.
        avcodec_free_context(&ctx);
        return open_decoder_common(stream, 0, is_video, max_threads, out_ctx, out_is_hw, err_buf, err_len);
    }

    if (ret < 0) {
        write_err(err_buf, err_len, ret, NULL);
        avcodec_free_context(&ctx);
        return ret;
    }

    *out_ctx = ctx;
    if (out_is_hw) {
        *out_is_hw = hw_enabled;
    }
    return 0;
}

int ff_open_video_decoder_with_threads(
    AVStream *stream,
    int allow_hw,
    int max_threads,
    AVCodecContext **out_ctx,
    int *out_is_hw,
    char *err_buf,
    size_t err_len
) {
    return open_decoder_common(stream, allow_hw, 1, max_threads, out_ctx, out_is_hw, err_buf, err_len);
}

int ff_open_video_decoder(
    AVStream *stream,
    int allow_hw,
    AVCodecContext **out_ctx,
    int *out_is_hw,
    char *err_buf,
    size_t err_len
) {
    return open_decoder_common(stream, allow_hw, 1, 0, out_ctx, out_is_hw, err_buf, err_len);
}

int ff_open_audio_decoder(
    AVStream *stream,
    AVCodecContext **out_ctx,
    char *err_buf,
    size_t err_len
) {
    return open_decoder_common(stream, 0, 0, 0, out_ctx, NULL, err_buf, err_len);
}

int ff_open_subtitle_decoder(
    AVStream *stream,
    AVCodecContext **out_ctx,
    char *err_buf,
    size_t err_len
) {
    return open_decoder_common(stream, 0, 0, 0, out_ctx, NULL, err_buf, err_len);
}

int ff_frame_is_videotoolbox(const AVFrame *frame) {
    return frame && frame->format == AV_PIX_FMT_VIDEOTOOLBOX && frame->data[3] != NULL;
}

int ff_frame_is_key(const AVFrame *frame) {
    return frame && ((frame->flags & AV_FRAME_FLAG_KEY) != 0);
}

CVPixelBufferRef _Nullable ff_frame_retain_cvpixelbuffer(const AVFrame *frame) {
    if (!ff_frame_is_videotoolbox(frame)) {
        return NULL;
    }
    CVPixelBufferRef buffer = (CVPixelBufferRef)frame->data[3];
    return CVPixelBufferRetain(buffer);
}

void ff_extract_frame_color_metadata(const AVFrame *frame, FFColorMetadata *out_meta) {
    if (!out_meta) {
        return;
    }
    memset(out_meta, 0, sizeof(*out_meta));
    if (!frame) {
        return;
    }

    out_meta->color_range = (int)frame->color_range;
    out_meta->colorspace = (int)frame->colorspace;
    out_meta->color_primaries = (int)frame->color_primaries;
    out_meta->color_trc = (int)frame->color_trc;

    const AVFrameSideData *md_sd = av_frame_get_side_data(
        frame,
        AV_FRAME_DATA_MASTERING_DISPLAY_METADATA
    );
    if (md_sd && md_sd->size >= sizeof(AVMasteringDisplayMetadata)) {
        const AVMasteringDisplayMetadata *md = (const AVMasteringDisplayMetadata *)md_sd->data;
        if (md->has_luminance) {
            out_meta->has_mastering_display = 1;
            out_meta->mastering_max_luminance = (float)av_q2d(md->max_luminance);
            out_meta->mastering_min_luminance = (float)av_q2d(md->min_luminance);
        }
    }

    const AVFrameSideData *cll_sd = av_frame_get_side_data(
        frame,
        AV_FRAME_DATA_CONTENT_LIGHT_LEVEL
    );
    if (cll_sd && cll_sd->size >= sizeof(AVContentLightMetadata)) {
        const AVContentLightMetadata *cll = (const AVContentLightMetadata *)cll_sd->data;
        out_meta->has_content_light = 1;
        out_meta->max_cll = cll->MaxCLL;
        out_meta->max_fall = cll->MaxFALL;
    }
}

static int create_resampler_common(
    const AVCodecContext *dec_ctx,
    int out_channels,
    enum AVSampleFormat out_fmt,
    int out_sample_rate,
    SwrContext *_Nullable *_Nonnull out_swr
) {
    if (!dec_ctx || !out_swr || out_sample_rate <= 0 || out_channels <= 0) {
        return AVERROR(EINVAL);
    }

    AVChannelLayout out_layout = {0};
    av_channel_layout_default(&out_layout, out_channels);
    AVChannelLayout in_layout = {0};
    if (dec_ctx->ch_layout.nb_channels > 0) {
        av_channel_layout_copy(&in_layout, &dec_ctx->ch_layout);
    } else {
        av_channel_layout_default(&in_layout, 2);
    }

    SwrContext *swr = NULL;
    int ret = swr_alloc_set_opts2(
        &swr,
        &out_layout,
        out_fmt,
        out_sample_rate,
        &in_layout,
        dec_ctx->sample_fmt,
        dec_ctx->sample_rate > 0 ? dec_ctx->sample_rate : out_sample_rate,
        0,
        NULL
    );

    av_channel_layout_uninit(&in_layout);
    av_channel_layout_uninit(&out_layout);

    if (ret < 0 || !swr) {
        return ret < 0 ? ret : AVERROR(ENOMEM);
    }

    ret = swr_init(swr);
    if (ret < 0) {
        swr_free(&swr);
        return ret;
    }

    *out_swr = swr;
    return 0;
}

int ff_create_stereo_float_resampler(
    const AVCodecContext *dec_ctx,
    int out_sample_rate,
    SwrContext *_Nullable *_Nonnull out_swr
) {
    return create_resampler_common(dec_ctx, 2, AV_SAMPLE_FMT_FLT, out_sample_rate, out_swr);
}

int ff_create_mono_float_resampler(
    const AVCodecContext *dec_ctx,
    int out_sample_rate,
    SwrContext *_Nullable *_Nonnull out_swr
) {
    return create_resampler_common(dec_ctx, 1, AV_SAMPLE_FMT_FLT, out_sample_rate, out_swr);
}

int ff_create_mono_s16_resampler(
    const AVCodecContext *dec_ctx,
    int out_sample_rate,
    SwrContext *_Nullable *_Nonnull out_swr
) {
    return create_resampler_common(dec_ctx, 1, AV_SAMPLE_FMT_S16, out_sample_rate, out_swr);
}

int ff_resample_to_mono_s16(
    SwrContext *swr,
    const AVFrame *_Nullable frame,
    int16_t *out_buf,
    int max_out_frames,
    int *out_frames
) {
    if (!swr || !out_buf || max_out_frames <= 0 || !out_frames) {
        return AVERROR(EINVAL);
    }
    uint8_t *out_planes[1] = { (uint8_t *)out_buf };
    const uint8_t **in_planes = frame ? (const uint8_t **)frame->extended_data : NULL;
    int in_samples = frame ? frame->nb_samples : 0;
    int converted = swr_convert(swr, out_planes, max_out_frames, in_planes, in_samples);
    if (converted < 0) {
        *out_frames = 0;
        return converted;
    }
    *out_frames = converted;
    return 0;
}

#include <libswscale/swscale.h>

int ff_resample_to_interleaved_float(
    SwrContext *swr,
    const AVFrame *_Nullable frame,
    float *out_buf,
    int max_out_frames,
    int *out_frames
) {
    if (!swr || !out_buf || max_out_frames <= 0 || !out_frames) {
        return AVERROR(EINVAL);
    }

    uint8_t *out_planes[1] = { (uint8_t *)out_buf };
    const uint8_t **in_planes = frame ? (const uint8_t **)frame->extended_data : NULL;
    int in_samples = frame ? frame->nb_samples : 0;

    int converted = swr_convert(swr, out_planes, max_out_frames, in_planes, in_samples);
    if (converted < 0) {
        *out_frames = 0;
        return converted;
    }

    *out_frames = converted;
    return 0;
}

void ff_flush_resampler(SwrContext *swr) {
    if (!swr) {
        return;
    }
    while (swr_get_delay(swr, 48000) > 0) {
        uint8_t discard[4096];
        uint8_t *out_planes[1] = { discard };
        int out_frames = (int)(sizeof(discard) / (sizeof(float) * 2));
        int converted = swr_convert(swr, out_planes, out_frames, NULL, 0);
        if (converted <= 0) {
            break;
        }
    }
}

int ff_sws_scale_frame_to_bgra(
    struct SwsContext *sws,
    const AVFrame *frame,
    uint8_t *dst_bgra,
    int dst_stride
) {
    if (!sws || !frame || !dst_bgra || dst_stride <= 0) {
        return AVERROR(EINVAL);
    }
    uint8_t *dst_planes[4] = { dst_bgra, NULL, NULL, NULL };
    int dst_strides[4] = { dst_stride, 0, 0, 0 };
    return sws_scale(
        sws,
        (const uint8_t * const *)frame->data,
        frame->linesize,
        0,
        frame->height,
        dst_planes,
        dst_strides
    );
}

int ff_subtitle_bitmap_to_rgba(
    const AVSubtitleRect *rect,
    uint8_t *dst_rgba,
    int dst_stride
) {
    if (!rect || rect->type != SUBTITLE_BITMAP || !rect->data[0] || !rect->data[1] || !dst_rgba) {
        return AVERROR(EINVAL);
    }
    if (rect->w <= 0 || rect->h <= 0 || dst_stride < rect->w * 4) {
        return AVERROR(EINVAL);
    }

    const uint32_t *palette = (const uint32_t *)rect->data[1];
    const uint8_t *indices = rect->data[0];
    int src_stride = rect->linesize[0];

    for (int y = 0; y < rect->h; y++) {
        const uint8_t *src_row = indices + y * src_stride;
        uint8_t *dst_row = dst_rgba + y * dst_stride;
        for (int x = 0; x < rect->w; x++) {
            uint32_t argb = palette[src_row[x]];
            uint8_t a = (uint8_t)((argb >> 24) & 0xFF);
            uint8_t r = (uint8_t)((argb >> 16) & 0xFF);
            uint8_t g = (uint8_t)((argb >> 8) & 0xFF);
            uint8_t b = (uint8_t)(argb & 0xFF);

            // Premultiply alpha for clean Metal shader compositing
            dst_row[x * 4 + 0] = (uint8_t)(((uint16_t)r * a + 127) / 255);
            dst_row[x * 4 + 1] = (uint8_t)(((uint16_t)g * a + 127) / 255);
            dst_row[x * 4 + 2] = (uint8_t)(((uint16_t)b * a + 127) / 255);
            dst_row[x * 4 + 3] = a;
        }
    }
    return 0;
}

const char *_Nullable ff_stream_metadata_value(const AVStream *stream, const char *key) {
    if (!stream || !stream->metadata || !key) {
        return NULL;
    }
    const AVDictionaryEntry *entry = av_dict_get(stream->metadata, key, NULL, 0);
    return entry ? entry->value : NULL;
}

const char *_Nullable ff_format_metadata_value(const AVFormatContext *fmt, const char *key) {
    if (!fmt || !fmt->metadata || !key) {
        return NULL;
    }
    const AVDictionaryEntry *entry = av_dict_get(fmt->metadata, key, NULL, 0);
    return entry ? entry->value : NULL;
}

int ff_stream_is_attached_pic(const AVStream *stream) {
    return stream && ((stream->disposition & AV_DISPOSITION_ATTACHED_PIC) != 0);
}

double ff_rational_to_double(AVRational q) {
    if (q.den == 0) {
        return 0.0;
    }
    return av_q2d(q);
}

void ff_atomic_i64_init(FFAtomicInt64 *a, int64_t initial) {
    atomic_init(&a->value, initial);
}

int64_t ff_atomic_i64_load_acquire(const FFAtomicInt64 *a) {
    return atomic_load_explicit((_Atomic int64_t *)&a->value, memory_order_acquire);
}

void ff_atomic_i64_store_release(FFAtomicInt64 *a, int64_t val) {
    atomic_store_explicit(&a->value, val, memory_order_release);
}

void ff_atomic_u64_init(FFAtomicUInt64 *a, uint64_t initial) {
    atomic_init(&a->value, initial);
}

uint64_t ff_atomic_u64_load_acquire(const FFAtomicUInt64 *a) {
    return atomic_load_explicit((_Atomic uint64_t *)&a->value, memory_order_acquire);
}

void ff_atomic_u64_store_release(FFAtomicUInt64 *a, uint64_t val) {
    atomic_store_explicit(&a->value, val, memory_order_release);
}

void ff_audio_clock_init(FFAudioClockSnapshot *snap) {
    atomic_init(&snap->seq, 0);
    atomic_init(&snap->total_frames_written, 0);
    atomic_init(&snap->end_pts_bits, 0);
    atomic_init(&snap->epoch, 0);
}

void ff_audio_clock_update(FFAudioClockSnapshot *snap, int64_t total_frames_written, double end_pts_seconds, uint64_t epoch) {
    uint64_t pts_bits = 0;
    memcpy(&pts_bits, &end_pts_seconds, sizeof(pts_bits));
    uint64_t seq = atomic_load_explicit(&snap->seq, memory_order_relaxed);
    atomic_store_explicit(&snap->seq, seq + 1, memory_order_release);
    atomic_thread_fence(memory_order_seq_cst);
    atomic_store_explicit(&snap->total_frames_written, total_frames_written, memory_order_relaxed);
    atomic_store_explicit(&snap->end_pts_bits, pts_bits, memory_order_relaxed);
    atomic_store_explicit(&snap->epoch, epoch, memory_order_relaxed);
    atomic_store_explicit(&snap->seq, seq + 2, memory_order_release);
}

void ff_audio_clock_read(const FFAudioClockSnapshot *snap, int64_t *out_written, double *out_end_pts, uint64_t *_Nullable out_epoch) {
    for (;;) {
        uint64_t seq1 = atomic_load_explicit((_Atomic uint64_t *)&snap->seq, memory_order_acquire);
        if (seq1 & 1ULL) {
            continue;
        }
        int64_t written = atomic_load_explicit((_Atomic int64_t *)&snap->total_frames_written, memory_order_relaxed);
        uint64_t pts_bits = atomic_load_explicit((_Atomic uint64_t *)&snap->end_pts_bits, memory_order_relaxed);
        uint64_t epoch = atomic_load_explicit((_Atomic uint64_t *)&snap->epoch, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        uint64_t seq2 = atomic_load_explicit((_Atomic uint64_t *)&snap->seq, memory_order_acquire);
        if (seq1 == seq2) {
            double pts = 0.0;
            memcpy(&pts, &pts_bits, sizeof(pts));
            *out_written = written;
            *out_end_pts = pts;
            if (out_epoch) {
                *out_epoch = epoch;
            }
            return;
        }
    }
}
