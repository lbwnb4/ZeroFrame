#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <libavutil/pixfmt.h>
#include <media/NdkMediaCodec.h>

typedef struct {
    AMediaCodec *codec;
    int64_t last_pts;
    int width, height, stride, slice_height, color;
    int left, top;
    bool surface_output;
    pthread_t output_thread;
    bool output_thread_started;
    atomic_bool running;
    atomic_int output_error;
    atomic_int rendered_frames;
    int64_t last_render_us;
} RemotePlayDecoder;

enum { MIN_SURFACE_RENDER_INTERVAL_US = 2500 };

typedef void (*FrameCallback)(void *, int, int, int,
                              const int *, uint8_t *const *);

enum { YUV420_PLANAR = 19, YUV420_SEMIPLANAR = 21 };

static const uint8_t *start_code(const uint8_t *p, const uint8_t *end) {
    for (; end - p >= 3; ++p) {
        if (p[0] == 0 && p[1] == 0 && (p[2] == 1 ||
            (end - p >= 4 && p[2] == 0 && p[3] == 1)))
            return p;
    }
    return end;
}

static bool set_headers(AMediaFormat *format, bool hevc, const uint8_t *data, int length) {
    const uint8_t *end = data + length;
    const uint8_t *first = NULL, *last = NULL;
    unsigned found = 0;
    for (const uint8_t *nal = start_code(data, end); nal != end;) {
        const uint8_t *payload = nal + (nal[2] == 1 ? 3 : 4);
        if (payload == end)
            break;
        const uint8_t *next = start_code(payload + 1, end);
        unsigned type = hevc ? (*payload >> 1) & 63 : *payload & 31;
        if (hevc && type >= 32 && type <= 34) {
            if (!first)
                first = nal;
            last = next;
            found |= 1u << (type - 32);
        } else if (!hevc && (type == 7 || type == 8)) {
            AMediaFormat_setBuffer(format, type == 7 ? "csd-0" : "csd-1", nal, next - nal);
            found |= 1u << (type - 7);
        }
        nal = next;
    }
    if (hevc && found == 7)
        AMediaFormat_setBuffer(format, "csd-0", first, last - first);
    return found == (hevc ? 7u : 3u);
}

static int drain_surface_outputs(RemotePlayDecoder *decoder, int wait_us);

static void *surface_output_loop(void *arg) {
    RemotePlayDecoder *decoder = (RemotePlayDecoder *)arg;
    while (atomic_load_explicit(&decoder->running, memory_order_acquire)) {
        int n = drain_surface_outputs(decoder, 8000);
        if (n > 0) {
            atomic_fetch_add_explicit(&decoder->rendered_frames, n, memory_order_release);
        } else if (n < 0) {
            atomic_store_explicit(&decoder->output_error, n, memory_order_release);
            break;
        }
    }
    return NULL;
}

void remoteplay_mediacodec_free(RemotePlayDecoder *decoder) {
    if (decoder->output_thread_started) {
        atomic_store_explicit(&decoder->running, false, memory_order_release);
        pthread_join(decoder->output_thread, NULL);
    }
    AMediaCodec_stop(decoder->codec);
    AMediaCodec_delete(decoder->codec);
    free(decoder);
}

int remoteplay_mediacodec_open(const char *name, bool hevc, int width, int height,
                               const uint8_t *data, int length, ANativeWindow *surface,
                               RemotePlayDecoder **out) {
    if (width <= 0 || height <= 0 || length <= 0)
        return -EINVAL;
    AMediaFormat *format = AMediaFormat_new();
    if (!format)
        return -ENOMEM;
    if (!set_headers(format, hevc, data, length)) {
        AMediaFormat_delete(format);
        return 1;
    }
    AMediaFormat_setString(format, "mime", hevc ? "video/hevc" : "video/avc");
    AMediaFormat_setInt32(format, "width", width);
    AMediaFormat_setInt32(format, "height", height);
    AMediaFormat_setInt32(format, "low-latency", 1);
    AMediaFormat_setInt32(format, "priority", 0);
    AMediaFormat_setInt32(format, "operating-rate", 120);
    if (!surface)
        AMediaFormat_setInt32(format, "color-format", YUV420_SEMIPLANAR);
    AMediaCodec *codec = AMediaCodec_createCodecByName(name);
    if (!codec) {
        AMediaFormat_delete(format);
        return -ENODEV;
    }
    media_status_t status = AMediaCodec_configure(codec, format, surface, NULL, 0);
    AMediaFormat_delete(format);
    if (status == AMEDIA_OK)
        status = AMediaCodec_start(codec);
    if (status != AMEDIA_OK) {
        AMediaCodec_delete(codec);
        return status;
    }
    RemotePlayDecoder *decoder = calloc(1, sizeof(*decoder));
    if (!decoder) {
        AMediaCodec_delete(codec);
        return -ENOMEM;
    }
    decoder->codec = codec;
    decoder->surface_output = surface != NULL;
    atomic_init(&decoder->running, true);
    atomic_init(&decoder->output_error, 0);
    atomic_init(&decoder->rendered_frames, 0);
    if (decoder->surface_output) {
        if (pthread_create(&decoder->output_thread, NULL, surface_output_loop, decoder) == 0) {
            decoder->output_thread_started = true;
        }
    }
    *out = decoder;
    return 0;
}

static bool update_layout(RemotePlayDecoder *decoder) {
    AMediaFormat *format = AMediaCodec_getOutputFormat(decoder->codec);
    if (!format)
        return false;
    int32_t w = 0, h = 0, stride = 0, slice = 0, color = 0;
    AMediaFormat_getInt32(format, "width", &w);
    AMediaFormat_getInt32(format, "height", &h);
    AMediaFormat_getInt32(format, "stride", &stride);
    AMediaFormat_getInt32(format, "slice-height", &slice);
    AMediaFormat_getInt32(format, "color-format", &color);
    int32_t left = 0, top = 0, right = w - 1, bottom = h - 1;
    AMediaFormat_getInt32(format, "crop-left", &left);
    AMediaFormat_getInt32(format, "crop-top", &top);
    AMediaFormat_getInt32(format, "crop-right", &right);
    AMediaFormat_getInt32(format, "crop-bottom", &bottom);
    AMediaFormat_delete(format);

    // Reject invalid layouts before the frame callback reads any plane.
    if (w <= 0 || h <= 0 || w > 16384 || h > 16384 || stride > 32768 || slice > 32768 ||
        left < 0 || top < 0 || (left & 1) || (top & 1) ||
        right < left || bottom < top || right >= w || bottom >= h ||
        (color != YUV420_PLANAR && color != YUV420_SEMIPLANAR))
        return false;

    decoder->width = right - left + 1;
    decoder->height = bottom - top + 1;
    decoder->stride = stride > 0 ? stride : w;
    decoder->slice_height = slice > 0 ? slice : h;
    decoder->color = color;
    decoder->left = left;
    decoder->top = top;
    return decoder->stride >= w && decoder->slice_height >= h;
}

static int emit_frame(RemotePlayDecoder *decoder, uint8_t *bytes,
                      const AMediaCodecBufferInfo *info, void *output, FrameCallback callback) {
    if (info->size == 0 || (info->flags & AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG))
        return 0;
    // The NDK already offsets the pointer. BufferInfo.size is valid on all API levels.
    if (!bytes || info->size < 0)
        return -EINVAL;
    if (!decoder->color && !update_layout(decoder))
        return -ENOTSUP;

    int w = decoder->width, h = decoder->height;
    size_t stride = decoder->stride, slice = decoder->slice_height;
    size_t left = decoder->left, top = decoder->top;
    size_t y_size = stride * slice;
    bool planar = decoder->color == YUV420_PLANAR;
    size_t uv_stride = planar ? (stride + 1) / 2 : stride;
    size_t uv_size = uv_stride * ((slice + 1) / 2);
    size_t y_offset = top * stride + left;
    size_t uv_row_bytes = (w + 1) / 2;
    if (!planar)
        uv_row_bytes *= 2;
    size_t uv_column = planar ? left / 2 : left;
    size_t uv_offset = (top / 2) * uv_stride + uv_column;
    size_t uv_end = uv_offset + ((h - 1) / 2) * uv_stride + uv_row_bytes;
    if (left + w > stride || uv_column + uv_row_bytes > uv_stride ||
        y_offset + (h - 1) * stride + w > y_size ||
        uv_end > uv_size || y_size + (planar ? uv_size : 0) + uv_end > (size_t)info->size)
        return -EINVAL;

    uint8_t *planes[] = {bytes + y_offset, bytes + y_size + uv_offset,
                         planar ? bytes + y_size + uv_size + uv_offset : NULL};
    int strides[] = {(int)stride, (int)uv_stride, (int)uv_stride};
    callback(output, w, h, planar ? AV_PIX_FMT_YUV420P : AV_PIX_FMT_NV12, strides, planes);
    return 1;
}

static int64_t monotonic_us(RemotePlayDecoder *decoder) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) == 0) {
        int64_t us = (int64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
        if (us <= decoder->last_pts)
            us = decoder->last_pts + 1;
        decoder->last_pts = us;
        return us;
    }
    decoder->last_pts += 8333;
    return decoder->last_pts;
}

static int64_t now_monotonic_us(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) == 0)
        return (int64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
    return 0;
}

static int drain_surface_outputs(RemotePlayDecoder *decoder, int wait_us) {
    ssize_t pending_render = -1;
    for (int attempt = 0; attempt < 32; ++attempt) {
        int dequeue_wait = wait_us;
        if (pending_render >= 0) {
            dequeue_wait = 0;
            if (decoder->output_thread_started && decoder->last_render_us > 0) {
                int64_t now = now_monotonic_us();
                int64_t next_render = decoder->last_render_us + MIN_SURFACE_RENDER_INTERVAL_US;
                if (now > 0 && now < next_render) {
                    int64_t rem = next_render - now;
                    dequeue_wait = (int)(rem > MIN_SURFACE_RENDER_INTERVAL_US
                                             ? MIN_SURFACE_RENDER_INTERVAL_US
                                             : rem);
                }
            }
        }
        AMediaCodecBufferInfo info;
        ssize_t index = AMediaCodec_dequeueOutputBuffer(decoder->codec, &info, dequeue_wait);
        wait_us = 0;
        if (index == AMEDIACODEC_INFO_TRY_AGAIN_LATER) {
            if (pending_render >= 0 && decoder->output_thread_started &&
                decoder->last_render_us > 0) {
                int64_t now = now_monotonic_us();
                if (now > 0 && now < decoder->last_render_us + MIN_SURFACE_RENDER_INTERVAL_US)
                    continue;
            }
            break;
        }
        if (index == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED ||
            index == AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED)
            continue;
        if (index < 0) {
            if (pending_render >= 0)
                AMediaCodec_releaseOutputBuffer(decoder->codec, pending_render, false);
            return (int)index;
        }
        bool render = !(info.flags & (AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG |
                                     AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM));
        if (!render) {
            media_status_t status = AMediaCodec_releaseOutputBuffer(decoder->codec, index, false);
            if (status != AMEDIA_OK) {
                if (pending_render >= 0)
                    AMediaCodec_releaseOutputBuffer(decoder->codec, pending_render, false);
                return status;
            }
            continue;
        }
        // Drop superseded ready frames back to the codec pool so SurfaceView's
        // BLASTBufferQueue never overflows under KCP/4G packet bursts.
        if (pending_render >= 0) {
            media_status_t drop_status =
                AMediaCodec_releaseOutputBuffer(decoder->codec, pending_render, false);
            if (drop_status != AMEDIA_OK) {
                AMediaCodec_releaseOutputBuffer(decoder->codec, index, false);
                return drop_status;
            }
        }
        pending_render = index;
    }
    if (pending_render >= 0) {
        media_status_t status =
            AMediaCodec_releaseOutputBuffer(decoder->codec, pending_render, true);
        if (status == AMEDIA_OK) {
            int64_t now = now_monotonic_us();
            if (now > 0)
                decoder->last_render_us = now;
            return 1;
        }
        return status;
    }
    return 0;
}

static int receive_frame(RemotePlayDecoder *decoder, int wait_us,
                         void *output, FrameCallback callback) {
    if (decoder->surface_output)
        return drain_surface_outputs(decoder, wait_us);
    for (int attempt = 0; attempt < 12; ++attempt) {
        AMediaCodecBufferInfo info;
        ssize_t index = AMediaCodec_dequeueOutputBuffer(decoder->codec, &info, wait_us);
        wait_us = 0;
        if (index == AMEDIACODEC_INFO_TRY_AGAIN_LATER)
            return 0;
        if (index == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED) {
            if (!update_layout(decoder))
                return -ENOTSUP;
            continue;
        }
        if (index == AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED)
            continue;
        if (index < 0)
            return (int)index;
        uint8_t *bytes = AMediaCodec_getOutputBuffer(decoder->codec, index, NULL);
        int result = emit_frame(decoder, bytes, &info, output, callback);
        media_status_t status = AMediaCodec_releaseOutputBuffer(decoder->codec, index, false);
        if (status != AMEDIA_OK)
            return status;
        if (result != 0)
            return result;
    }
    return 0;
}

int remoteplay_mediacodec_decode(RemotePlayDecoder *decoder, const uint8_t *data,
                                 int length, void *output, FrameCallback callback) {
    if (decoder->output_thread_started) {
        int out_err = atomic_load_explicit(&decoder->output_error, memory_order_acquire);
        if (out_err < 0)
            return out_err;
        ssize_t index = AMediaCodec_dequeueInputBuffer(decoder->codec, 10000);
        for (int retry = 0; index == AMEDIACODEC_INFO_TRY_AGAIN_LATER && retry < 24; ++retry) {
            out_err = atomic_load_explicit(&decoder->output_error, memory_order_acquire);
            if (out_err < 0)
                return out_err;
            index = AMediaCodec_dequeueInputBuffer(decoder->codec, 10000);
        }
        if (index < 0)
            return (int)index;
        size_t capacity = 0;
        uint8_t *buffer = AMediaCodec_getInputBuffer(decoder->codec, index, &capacity);
        if (!buffer || length <= 0 || (size_t)length > capacity)
            return -EINVAL;
        memcpy(buffer, data, length);
        media_status_t status = AMediaCodec_queueInputBuffer(decoder->codec, index, 0, length,
                                                             monotonic_us(decoder), 0);
        if (status != AMEDIA_OK)
            return status;
        return atomic_exchange_explicit(&decoder->rendered_frames, 0, memory_order_acq_rel);
    }

    int result = 0;
    if (decoder->surface_output) {
        // Drain any pending display output before requesting an input buffer.
        int pre = drain_surface_outputs(decoder, 0);
        if (pre < 0)
            return pre;
        if (pre > 0)
            result = pre;
    }
    ssize_t index = AMediaCodec_dequeueInputBuffer(decoder->codec, 3000);
    int max_retries = decoder->surface_output ? 24 : 6;
    for (int retry = 0; index == AMEDIACODEC_INFO_TRY_AGAIN_LATER &&
         retry < max_retries; ++retry) {
        int drained = receive_frame(decoder, 4000, output, callback);
        if (drained < 0)
            return drained;
        if (drained > 0)
            result = drained;
        index = AMediaCodec_dequeueInputBuffer(decoder->codec, 10000);
    }
    if (index < 0)
        return (int)index;
    size_t capacity = 0;
    uint8_t *buffer = AMediaCodec_getInputBuffer(decoder->codec, index, &capacity);
    if (!buffer || length <= 0 || (size_t)length > capacity)
        return -EINVAL;
    memcpy(buffer, data, length);
    media_status_t status = AMediaCodec_queueInputBuffer(decoder->codec, index, 0, length,
                                                         monotonic_us(decoder), 0);
    if (status != AMEDIA_OK)
        return status;
    if (decoder->surface_output) {
        // Always drain pending outputs after queueing so surface buffers never pile up.
        int post = drain_surface_outputs(decoder, result > 0 ? 0 : 4000);
        if (post < 0)
            return post;
        return result > 0 ? result : post;
    }
    // The caller hands one image per input to the UI. Leave any extra output in
    // the codec for the next input so successive pictures do not overwrite it.
    return result > 0 ? result : receive_frame(decoder, 4000, output, callback);
}
