#include "FFmpegShim.h"

#include <errno.h>
#include <libavutil/opt.h>
#include <math.h>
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

static float ff_pq_to_nits_scalar(double pq) {
    if (pq <= 0.0) {
        return 0.0f;
    }
    if (pq > 1.0) {
        pq = 1.0;
    }
    const double m1 = 2610.0 / 16384.0;
    const double m2 = 2523.0 / 4096.0 * 128.0;
    const double c1 = 3424.0 / 4096.0;
    const double c2 = 2413.0 / 4096.0 * 32.0;
    const double c3 = 2392.0 / 4096.0 * 32.0;
    double p = pow(pq, 1.0 / m2);
    double num = fmax(p - c1, 0.0);
    double den = fmax(c2 - c3 * p, 1e-9);
    return (float)(10000.0 * pow(num / den, 1.0 / m1));
}

int ff_stream_dovi_profile(const AVStream *stream) {
    if (!stream || !stream->codecpar) {
        return 0;
    }
    const AVPacketSideData *sd = av_packet_side_data_get(
        stream->codecpar->coded_side_data,
        stream->codecpar->nb_coded_side_data,
        AV_PKT_DATA_DOVI_CONF
    );
    if (sd && sd->size >= sizeof(AVDOVIDecoderConfigurationRecord)) {
        const AVDOVIDecoderConfigurationRecord *rec = (const AVDOVIDecoderConfigurationRecord *)sd->data;
        return (int)rec->dv_profile;
    }
    return 0;
}

void ff_extract_frame_color_metadata(const AVFrame *frame, FFColorMetadata *out_meta) {
    if (!out_meta) {
        return;
    }
    memset(out_meta, 0, sizeof(*out_meta));
    out_meta->dovi_trim_slope = 1.0f;
    out_meta->dovi_trim_offset = 0.0f;
    out_meta->dovi_trim_power = 1.0f;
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

    const AVFrameSideData *dovi_sd = av_frame_get_side_data(
        frame,
        AV_FRAME_DATA_DOVI_METADATA
    );
    if (dovi_sd && dovi_sd->size >= sizeof(AVDOVIMetadata)) {
        const AVDOVIMetadata *dovi = (const AVDOVIMetadata *)dovi_sd->data;
        const AVDOVIRpuDataHeader *hdr = av_dovi_get_header(dovi);
        const AVDOVIDataMapping *mapping = av_dovi_get_mapping(dovi);
        const AVDOVIColorMetadata *color = av_dovi_get_color(dovi);
        out_meta->has_dovi = 1;
        if (hdr) {
            out_meta->dovi_profile = hdr->vdr_rpu_profile;
        }

        if (color) {
            out_meta->dovi_has_color = 1;
            for (int i = 0; i < 9; i++) {
                out_meta->dovi_ycc_to_rgb[i] = color->ycc_to_rgb_matrix[i].den != 0
                    ? (float)av_q2d(color->ycc_to_rgb_matrix[i]) : (i % 4 == 0 ? 1.0f : 0.0f);
                out_meta->dovi_rgb_to_lms[i] = color->rgb_to_lms_matrix[i].den != 0
                    ? (float)av_q2d(color->rgb_to_lms_matrix[i]) : (i % 4 == 0 ? 1.0f : 0.0f);
            }
            for (int i = 0; i < 3; i++) {
                out_meta->dovi_ycc_to_rgb_offset[i] = color->ycc_to_rgb_offset[i].den != 0
                    ? (float)av_q2d(color->ycc_to_rgb_offset[i]) : 0.0f;
            }
            if (color->source_max_pq > 0) {
                out_meta->dovi_source_max_nits = ff_pq_to_nits_scalar((double)color->source_max_pq / 4095.0);
            }
        }

        if (hdr && mapping) {
            int bit_depth = hdr->bl_bit_depth >= 8 && hdr->bl_bit_depth <= 16 ? hdr->bl_bit_depth : 10;
            double max_pivot = (double)((1u << bit_depth) - 1u);
            double coef_scale = ldexp(1.0, -(int)hdr->coef_log2_denom);
            int any_poly = 0;
            for (int c = 0; c < 3; c++) {
                const AVDOVIReshapingCurve *curve = &mapping->curves[c];
                uint8_t num_pivots = curve->num_pivots;
                if (num_pivots < 2) {
                    continue;
                }
                if (num_pivots > 9) {
                    num_pivots = 9;
                }
                out_meta->dovi_num_pivots[c] = num_pivots;
                for (int p = 0; p < num_pivots; p++) {
                    out_meta->dovi_pivots[c][p] = (float)((double)curve->pivots[p] / max_pivot);
                }
                int pieces = (int)num_pivots - 1;
                for (int p = 0; p < pieces && p < 8; p++) {
                    if (curve->mapping_idc[p] == AV_DOVI_MAPPING_POLYNOMIAL) {
                        any_poly = 1;
                        out_meta->dovi_poly_coef[c][p][0] = (float)((double)curve->poly_coef[p][0] * coef_scale);
                        out_meta->dovi_poly_coef[c][p][1] = (float)((double)curve->poly_coef[p][1] * coef_scale);
                        out_meta->dovi_poly_coef[c][p][2] = (curve->poly_order[p] >= 2)
                            ? (float)((double)curve->poly_coef[p][2] * coef_scale) : 0.0f;
                    } else {
                        out_meta->dovi_poly_coef[c][p][0] = 0.0f;
                        out_meta->dovi_poly_coef[c][p][1] = 1.0f;
                        out_meta->dovi_poly_coef[c][p][2] = 0.0f;
                    }
                }
            }
            out_meta->dovi_has_poly = any_poly;
        }

        const AVDOVIDmData *l1 = av_dovi_find_level(dovi, 1);
        if (l1 && l1->l1.max_pq > 0) {
            float l1_nits = ff_pq_to_nits_scalar((double)l1->l1.max_pq / 4095.0);
            if (l1_nits > 1.0f) {
                out_meta->dovi_source_max_nits = l1_nits;
            }
        }
        const AVDOVIDmData *l2 = av_dovi_find_level(dovi, 2);
        if (l2) {
            out_meta->dovi_target_max_nits = ff_pq_to_nits_scalar((double)l2->l2.target_max_pq / 4095.0);
            out_meta->dovi_trim_slope = 1.0f + ((float)l2->l2.trim_slope - 2048.0f) / 4096.0f;
            out_meta->dovi_trim_offset = ((float)l2->l2.trim_offset - 2048.0f) / 4096.0f;
            out_meta->dovi_trim_power = 1.0f + ((float)l2->l2.trim_power - 2048.0f) / 4096.0f;
        }
    }

    const AVFrameSideData *hdrp_sd = av_frame_get_side_data(
        frame,
        AV_FRAME_DATA_DYNAMIC_HDR_PLUS
    );
    if (hdrp_sd && hdrp_sd->size >= sizeof(AVDynamicHDRPlus)) {
        const AVDynamicHDRPlus *hdrp = (const AVDynamicHDRPlus *)hdrp_sd->data;
        if (hdrp->num_windows > 0) {
            const AVHDRPlusColorTransformParams *win0 = &hdrp->params[0];
            double maxscl = 0.0;
            for (int c = 0; c < 3; c++) {
                if (win0->maxscl[c].den != 0) {
                    maxscl = fmax(maxscl, av_q2d(win0->maxscl[c]));
                }
            }
            if (maxscl > 0.0) {
                out_meta->has_hdr10_plus = 1;
                out_meta->hdr10_plus_max_nits = (float)(maxscl * 10000.0);
                out_meta->hdr10_plus_avg_nits = win0->average_maxrgb.den != 0
                    ? (float)(av_q2d(win0->average_maxrgb) * 10000.0)
                    : 0.0f;
            }
        }
    }
}

static int create_resampler_common(
    const AVCodecContext *dec_ctx,
    int out_channels,
    enum AVSampleFormat out_fmt,
    int out_sample_rate,
    double center_mix_level,
    double surround_mix_level,
    double lfe_mix_level,
    int apply_custom_matrix,
    SwrContext *_Nullable *_Nonnull out_swr
) {
    if (!dec_ctx || !out_swr || out_sample_rate <= 0 || out_channels <= 0) {
        return AVERROR(EINVAL);
    }

    AVChannelLayout out_layout = {0};
    if (out_channels == 6) {
        AVChannelLayout l51 = AV_CHANNEL_LAYOUT_5POINT1;
        av_channel_layout_copy(&out_layout, &l51);
    } else if (out_channels == 8) {
        AVChannelLayout l71 = AV_CHANNEL_LAYOUT_7POINT1;
        av_channel_layout_copy(&out_layout, &l71);
    } else {
        av_channel_layout_default(&out_layout, out_channels);
    }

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

    if (ret >= 0 && swr && apply_custom_matrix && in_layout.nb_channels > 2 && out_channels == 2) {
        av_opt_set_double(swr, "center_mix_level", fmax(0.0, fmin(4.0, center_mix_level)), 0);
        av_opt_set_double(swr, "surround_mix_level", fmax(0.0, fmin(4.0, surround_mix_level)), 0);
        av_opt_set_double(swr, "lfe_mix_level", fmax(0.0, fmin(4.0, lfe_mix_level)), 0);
        av_opt_set_double(swr, "rematrix_maxval", 1.0, 0);
    }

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
    return create_resampler_common(dec_ctx, 2, AV_SAMPLE_FMT_FLT, out_sample_rate, 0.70710678, 0.70710678, 0.0, 0, out_swr);
}

int ff_create_custom_float_resampler(
    const AVCodecContext *dec_ctx,
    int out_channels,
    int out_sample_rate,
    double center_mix_level,
    double surround_mix_level,
    double lfe_mix_level,
    SwrContext *_Nullable *_Nonnull out_swr
) {
    return create_resampler_common(
        dec_ctx,
        out_channels,
        AV_SAMPLE_FMT_FLT,
        out_sample_rate,
        center_mix_level,
        surround_mix_level,
        lfe_mix_level,
        1,
        out_swr
    );
}

int ff_create_mono_float_resampler(
    const AVCodecContext *dec_ctx,
    int out_sample_rate,
    SwrContext *_Nullable *_Nonnull out_swr
) {
    return create_resampler_common(dec_ctx, 1, AV_SAMPLE_FMT_FLT, out_sample_rate, 1.0, 1.0, 0.0, 0, out_swr);
}

int ff_create_mono_s16_resampler(
    const AVCodecContext *dec_ctx,
    int out_sample_rate,
    SwrContext *_Nullable *_Nonnull out_swr
) {
    return create_resampler_common(dec_ctx, 1, AV_SAMPLE_FMT_S16, out_sample_rate, 1.0, 1.0, 0.0, 0, out_swr);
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
        float discard[8 * 128];
        uint8_t *out_planes[1] = { (uint8_t *)discard };
        int converted = swr_convert(swr, out_planes, 128, NULL, 0);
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

int64_t ff_atomic_i64_fetch_add(FFAtomicInt64 *a, int64_t delta) {
    return atomic_fetch_add_explicit(&a->value, delta, memory_order_relaxed);
}

int64_t ff_atomic_i64_exchange(FFAtomicInt64 *a, int64_t val) {
    return atomic_exchange_explicit(&a->value, val, memory_order_acq_rel);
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

void ff_set_non_subtitle_streams_discard(AVFormatContext *fmt, int target_sub_stream) {
    if (!fmt) {
        return;
    }
    for (unsigned int i = 0; i < fmt->nb_streams; i++) {
        AVStream *st = fmt->streams[i];
        if (!st) {
            continue;
        }
        st->discard = ((int)i == target_sub_stream) ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
    }
}

int ff_export_lossless_clip(
    const char *input_path,
    const char *output_path,
    double start_seconds,
    double end_seconds,
    const FFAtomicInt64 *_Nullable cancel_flag,
    char *err_buf,
    size_t err_len
) {
    if (!input_path || !output_path || end_seconds <= start_seconds) {
        write_err(err_buf, err_len, 0, "Invalid clip export parameters");
        return AVERROR(EINVAL);
    }

    AVFormatContext *in_ctx = NULL;
    AVFormatContext *out_ctx = NULL;
    AVPacket *pkt = NULL;
    int *stream_map = NULL;
    int64_t *last_dts = NULL;
    int *stream_done = NULL;
    int ret = 0;

    ret = avformat_open_input(&in_ctx, input_path, NULL, NULL);
    if (ret < 0 || !in_ctx) {
        write_err(err_buf, err_len, ret, "Failed to open input media");
        goto cleanup;
    }

    ret = avformat_find_stream_info(in_ctx, NULL);
    if (ret < 0) {
        write_err(err_buf, err_len, ret, "Failed to inspect media streams");
        goto cleanup;
    }

    ret = avformat_alloc_output_context2(&out_ctx, NULL, NULL, output_path);
    if (ret < 0 || !out_ctx) {
        write_err(err_buf, err_len, ret, "Failed to allocate output container");
        ret = ret < 0 ? ret : AVERROR_MUXER_NOT_FOUND;
        goto cleanup;
    }

    unsigned int nb_streams = in_ctx->nb_streams;
    if (nb_streams == 0) {
        write_err(err_buf, err_len, 0, "Input file contains no streams");
        ret = AVERROR_STREAM_NOT_FOUND;
        goto cleanup;
    }

    stream_map = (int *)calloc(nb_streams, sizeof(int));
    last_dts = (int64_t *)calloc(nb_streams, sizeof(int64_t));
    stream_done = (int *)calloc(nb_streams, sizeof(int));
    if (!stream_map || !last_dts || !stream_done) {
        write_err(err_buf, err_len, 0, "Out of memory");
        ret = AVERROR(ENOMEM);
        goto cleanup;
    }

    int primary_video_in = av_find_best_stream(in_ctx, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    int out_idx = 0;
    for (unsigned int i = 0; i < nb_streams; i++) {
        stream_map[i] = -1;
        last_dts[i] = AV_NOPTS_VALUE;
        AVStream *in_stream = in_ctx->streams[i];
        if (!in_stream || !in_stream->codecpar) {
            continue;
        }
        if (ff_stream_is_attached_pic(in_stream)) {
            continue;
        }
        enum AVMediaType mtype = in_stream->codecpar->codec_type;
        if (mtype != AVMEDIA_TYPE_VIDEO && mtype != AVMEDIA_TYPE_AUDIO && mtype != AVMEDIA_TYPE_SUBTITLE) {
            continue;
        }
        if (avformat_query_codec(out_ctx->oformat, in_stream->codecpar->codec_id, FF_COMPLIANCE_NORMAL) <= 0) {
            continue;
        }

        AVStream *out_stream = avformat_new_stream(out_ctx, NULL);
        if (!out_stream) {
            ret = AVERROR(ENOMEM);
            write_err(err_buf, err_len, ret, "Failed to create output stream");
            goto cleanup;
        }
        ret = avcodec_parameters_copy(out_stream->codecpar, in_stream->codecpar);
        if (ret < 0) {
            write_err(err_buf, err_len, ret, NULL);
            goto cleanup;
        }
        out_stream->codecpar->codec_tag = 0;
        out_stream->time_base = in_stream->time_base;
        stream_map[i] = out_idx++;
    }

    if (out_idx == 0) {
        write_err(err_buf, err_len, 0, "No compatible streams found for container copy");
        ret = AVERROR_STREAM_NOT_FOUND;
        goto cleanup;
    }

    if (!(out_ctx->oformat->flags & AVFMT_NOFILE)) {
        ret = avio_open(&out_ctx->pb, output_path, AVIO_FLAG_WRITE);
        if (ret < 0) {
            write_err(err_buf, err_len, ret, "Failed to open output file");
            goto cleanup;
        }
    }

    ret = avformat_write_header(out_ctx, NULL);
    if (ret < 0) {
        write_err(err_buf, err_len, ret, "Failed to write container header");
        goto cleanup;
    }

    int64_t seek_us = (int64_t)(fmax(0.0, start_seconds) * (double)AV_TIME_BASE);
    if (seek_us > 0) {
        av_seek_frame(in_ctx, -1, seek_us, AVSEEK_FLAG_BACKWARD);
    }

    pkt = av_packet_alloc();
    if (!pkt) {
        ret = AVERROR(ENOMEM);
        goto cleanup;
    }

    int has_anchor = (primary_video_in < 0 || stream_map[primary_video_in] < 0) ? 1 : 0;
    double anchor_seconds = fmax(0.0, start_seconds);
    int video_key_seen = has_anchor;

    while (1) {
        if (cancel_flag && ff_atomic_i64_load_acquire(cancel_flag) != 0) {
            ret = AVERROR_EXIT;
            write_err(err_buf, err_len, 0, "Clip export cancelled");
            goto cleanup;
        }

        ret = av_read_frame(in_ctx, pkt);
        if (ret < 0) {
            if (ret == AVERROR_EOF) {
                ret = 0;
            }
            break;
        }

        int in_idx = pkt->stream_index;
        if (in_idx < 0 || (unsigned int)in_idx >= nb_streams || stream_map[in_idx] < 0) {
            av_packet_unref(pkt);
            continue;
        }

        int mapped_out_idx = stream_map[in_idx];
        AVStream *in_stream = in_ctx->streams[in_idx];
        AVStream *out_stream = out_ctx->streams[mapped_out_idx];
        double in_tb = av_q2d(in_stream->time_base);
        int64_t raw_ts = (pkt->pts != AV_NOPTS_VALUE) ? pkt->pts : pkt->dts;
        double pkt_sec = (raw_ts != AV_NOPTS_VALUE && in_tb > 0.0) ? ((double)raw_ts * in_tb) : anchor_seconds;

        if (!video_key_seen) {
            if (in_idx == primary_video_in && (pkt->flags & AV_PKT_FLAG_KEY)) {
                video_key_seen = 1;
                anchor_seconds = pkt_sec;
            } else {
                av_packet_unref(pkt);
                continue;
            }
        }

        if (pkt_sec > end_seconds + 0.02) {
            stream_done[mapped_out_idx] = 1;
            int all_done = 1;
            for (int k = 0; k < out_idx; k++) {
                if (!stream_done[k]) {
                    all_done = 0;
                    break;
                }
            }
            av_packet_unref(pkt);
            if (all_done) {
                break;
            }
            continue;
        }

        if (pkt_sec < anchor_seconds - 0.05 && in_stream->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) {
            av_packet_unref(pkt);
            continue;
        }

        int64_t offset_in_tb = (in_tb > 0.0) ? (int64_t)llround(anchor_seconds / in_tb) : 0;
        if (pkt->pts != AV_NOPTS_VALUE) {
            pkt->pts -= offset_in_tb;
        }
        if (pkt->dts != AV_NOPTS_VALUE) {
            pkt->dts -= offset_in_tb;
        }
        if (pkt->dts != AV_NOPTS_VALUE && pkt->dts < 0) {
            pkt->dts = 0;
        }
        if (pkt->pts != AV_NOPTS_VALUE && pkt->pts < 0) {
            pkt->pts = 0;
        }

        av_packet_rescale_ts(pkt, in_stream->time_base, out_stream->time_base);
        if (pkt->dts != AV_NOPTS_VALUE && last_dts[mapped_out_idx] != AV_NOPTS_VALUE && pkt->dts <= last_dts[mapped_out_idx]) {
            pkt->dts = last_dts[mapped_out_idx] + 1;
        }
        if (pkt->pts != AV_NOPTS_VALUE && pkt->dts != AV_NOPTS_VALUE && pkt->pts < pkt->dts) {
            pkt->pts = pkt->dts;
        }
        if (pkt->dts != AV_NOPTS_VALUE) {
            last_dts[mapped_out_idx] = pkt->dts;
        }
        pkt->stream_index = mapped_out_idx;
        pkt->pos = -1;

        ret = av_interleaved_write_frame(out_ctx, pkt);
        av_packet_unref(pkt);
        if (ret < 0) {
            write_err(err_buf, err_len, ret, "Failed to write packet");
            goto cleanup;
        }
    }

    ret = av_write_trailer(out_ctx);
    if (ret < 0) {
        write_err(err_buf, err_len, ret, "Failed to finalize clip container");
    }

cleanup:
    if (pkt) {
        av_packet_free(&pkt);
    }
    free(stream_map);
    free(last_dts);
    free(stream_done);
    if (in_ctx) {
        avformat_close_input(&in_ctx);
    }
    if (out_ctx) {
        if (!(out_ctx->oformat->flags & AVFMT_NOFILE) && out_ctx->pb) {
            avio_closep(&out_ctx->pb);
        }
        avformat_free_context(out_ctx);
    }
    return ret;
}
