#ifndef LUMA_FFMPEG_SHIM_H
#define LUMA_FFMPEG_SHIM_H

#include <stddef.h>
#include <stdint.h>

#include <CoreVideo/CoreVideo.h>

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/error.h>
#include <libavutil/hdr_dynamic_metadata.h>
#include <libavutil/imgutils.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libavutil/time.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct FFColorMetadata {
    int color_range;
    int colorspace;
    int color_primaries;
    int color_trc;
    int has_mastering_display;
    float mastering_max_luminance;
    float mastering_min_luminance;
    int has_content_light;
    unsigned int max_cll;
    unsigned int max_fall;

    // Dolby Vision (Profile 5 / Profile 8.1) & HDR10+ dynamic metadata
    int has_dovi;
    uint8_t dovi_profile;
    int dovi_has_poly;
    int dovi_has_color;
    float dovi_ycc_to_rgb[9];
    float dovi_ycc_to_rgb_offset[3];
    float dovi_rgb_to_lms[9];
    float dovi_trim_slope;
    float dovi_trim_offset;
    float dovi_trim_power;
    float dovi_target_max_nits;
    float dovi_source_max_nits;
    uint8_t dovi_num_pivots[3];
    float dovi_pivots[3][9];
    float dovi_poly_coef[3][8][3];

    int has_hdr10_plus;
    float hdr10_plus_max_nits;
    float hdr10_plus_avg_nits;
} FFColorMetadata;

int ff_is_eagain(int err);
int ff_is_eof(int err);
int64_t ff_nopts_value(void);
int ff_time_base(void);
int ff_seek_flag_backward(void);
void ff_error_string(int err, char *buf, size_t len);

int ff_open_video_decoder(
    AVStream *stream,
    int allow_hw,
    AVCodecContext **out_ctx,
    int *out_is_hw,
    char *err_buf,
    size_t err_len
);

int ff_open_video_decoder_with_threads(
    AVStream *stream,
    int allow_hw,
    int max_threads,
    AVCodecContext **out_ctx,
    int *out_is_hw,
    char *err_buf,
    size_t err_len
);

int ff_open_audio_decoder(
    AVStream *stream,
    AVCodecContext **out_ctx,
    char *err_buf,
    size_t err_len
);

int ff_open_subtitle_decoder(
    AVStream *stream,
    AVCodecContext **out_ctx,
    char *err_buf,
    size_t err_len
);

int ff_frame_is_videotoolbox(const AVFrame *frame);
int ff_frame_is_key(const AVFrame *frame);
CVPixelBufferRef _Nullable ff_frame_retain_cvpixelbuffer(const AVFrame *frame);
void ff_extract_frame_color_metadata(const AVFrame *frame, FFColorMetadata *out_meta);
int ff_stream_dovi_profile(const AVStream *stream);

int ff_create_stereo_float_resampler(
    const AVCodecContext *dec_ctx,
    int out_sample_rate,
    SwrContext *_Nullable *_Nonnull out_swr
);

int ff_create_custom_float_resampler(
    const AVCodecContext *dec_ctx,
    int out_channels,
    int out_sample_rate,
    double center_mix_level,
    double surround_mix_level,
    double lfe_mix_level,
    SwrContext *_Nullable *_Nonnull out_swr
);

void ff_set_non_subtitle_streams_discard(AVFormatContext *fmt, int target_sub_stream);

int ff_create_mono_float_resampler(
    const AVCodecContext *dec_ctx,
    int out_sample_rate,
    SwrContext *_Nullable *_Nonnull out_swr
);

int ff_create_mono_s16_resampler(
    const AVCodecContext *dec_ctx,
    int out_sample_rate,
    SwrContext *_Nullable *_Nonnull out_swr
);

int ff_resample_to_mono_s16(
    SwrContext *swr,
    const AVFrame *_Nullable frame,
    int16_t *out_buf,
    int max_out_frames,
    int *out_frames
);

int ff_resample_to_interleaved_float(
    SwrContext *swr,
    const AVFrame *_Nullable frame,
    float *out_buf,
    int max_out_frames,
    int *out_frames
);

void ff_flush_resampler(SwrContext *swr);

struct SwsContext;
int ff_sws_scale_frame_to_bgra(
    struct SwsContext *sws,
    const AVFrame *frame,
    uint8_t *dst_bgra,
    int dst_stride
);

int ff_subtitle_bitmap_to_rgba(
    const AVSubtitleRect *rect,
    uint8_t *dst_rgba,
    int dst_stride
);

const char *_Nullable ff_stream_metadata_value(const AVStream *stream, const char *key);
const char *_Nullable ff_format_metadata_value(const AVFormatContext *fmt, const char *key);
int ff_stream_is_attached_pic(const AVStream *stream);
double ff_rational_to_double(AVRational q);

typedef struct FFAtomicInt64 {
    _Atomic int64_t value;
} FFAtomicInt64;

void ff_atomic_i64_init(FFAtomicInt64 *a, int64_t initial);
int64_t ff_atomic_i64_load_acquire(const FFAtomicInt64 *a);
void ff_atomic_i64_store_release(FFAtomicInt64 *a, int64_t val);
int64_t ff_atomic_i64_fetch_add(FFAtomicInt64 *a, int64_t delta);
int64_t ff_atomic_i64_exchange(FFAtomicInt64 *a, int64_t val);

int ff_export_lossless_clip(
    const char *input_path,
    const char *output_path,
    double start_seconds,
    double end_seconds,
    const FFAtomicInt64 *_Nullable cancel_flag,
    char *err_buf,
    size_t err_len
);

typedef struct FFAtomicUInt64 {
    _Atomic uint64_t value;
} FFAtomicUInt64;

void ff_atomic_u64_init(FFAtomicUInt64 *a, uint64_t initial);
uint64_t ff_atomic_u64_load_acquire(const FFAtomicUInt64 *a);
void ff_atomic_u64_store_release(FFAtomicUInt64 *a, uint64_t val);

typedef struct FFAudioClockSnapshot {
    _Atomic uint64_t seq;
    _Atomic int64_t total_frames_written;
    _Atomic uint64_t end_pts_bits;
    _Atomic uint64_t epoch;
} FFAudioClockSnapshot;

void ff_audio_clock_init(FFAudioClockSnapshot *snap);
void ff_audio_clock_update(FFAudioClockSnapshot *snap, int64_t total_frames_written, double end_pts_seconds, uint64_t epoch);
void ff_audio_clock_read(const FFAudioClockSnapshot *snap, int64_t *out_written, double *out_end_pts, uint64_t *_Nullable out_epoch);

#ifdef __cplusplus
}
#endif

#endif /* LUMA_FFMPEG_SHIM_H */
