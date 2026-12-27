#define MA_NO_DECODING
#define MA_NO_ENCODING
#define MA_NO_RESOURCE_MANAGER
#define MA_NO_NODE_GRAPH
#define MA_NO_ENGINE
#define MA_NO_GENERATION
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"

typedef struct {
    ma_device device;
    ma_pcm_rb queue;
    ma_atomic_bool32 overrun;
    ma_atomic_bool32 interrupted;
    int open;
} audio_stream;

ma_uint32 audio_read(audio_stream *stream, ma_int16 *output, ma_uint32 count) {
    ma_uint32 done = 0;
    while (done < count) {
        ma_uint32 frames = count - done;
        void *buffer;
        if (ma_pcm_rb_acquire_read(&stream->queue, &frames, &buffer) != MA_SUCCESS || !frames) break;
        memcpy(output + done, buffer, frames * sizeof(*output));
        ma_pcm_rb_commit_read(&stream->queue, frames);
        done += frames;
    }
    return done;
}

ma_uint32 audio_write(audio_stream *stream, const ma_int16 *input, ma_uint32 count) {
    ma_uint32 done = 0;
    while (done < count) {
        ma_uint32 frames = count - done;
        void *buffer;
        if (ma_pcm_rb_acquire_write(&stream->queue, &frames, &buffer) != MA_SUCCESS || !frames) break;
        memcpy(buffer, input + done, frames * sizeof(*input));
        ma_pcm_rb_commit_write(&stream->queue, frames);
        done += frames;
    }
    return done;
}

static void transfer(ma_device *device, void *output, const void *input, ma_uint32 count) {
    audio_stream *stream = device->pUserData;
    if (input) {
        if (audio_write(stream, input, count) != count) ma_atomic_bool32_set(&stream->overrun, MA_TRUE);
    } else {
        audio_read(stream, output, count);
    }
}

ma_uint32 audio_queued(audio_stream *stream) {
    return ma_pcm_rb_available_read(&stream->queue);
}

static void device_changed(const ma_device_notification *event) {
    if (event->type == ma_device_notification_type_interruption_began) {
        audio_stream *stream = event->pDevice->pUserData;
        ma_atomic_bool32_set(&stream->interrupted, MA_TRUE);
    }
}

int audio_status(audio_stream *stream) {
    if (stream->open && ma_atomic_bool32_get(&stream->interrupted)) return 0;
    if (ma_atomic_bool32_get(&stream->overrun)) return -1;
    return !stream->open || ma_device_get_state(&stream->device) == ma_device_state_started;
}

void audio_stop(audio_stream *stream) {
    if (stream->open) ma_device_uninit(&stream->device);
    stream->open = 0;
}

void audio_free(audio_stream *stream) {
    audio_stop(stream);
    ma_pcm_rb_uninit(&stream->queue);
    free(stream);
}

audio_stream *audio_open(int capture, int silent, ma_uint32 rate) {
    audio_stream *stream = calloc(1, sizeof(*stream));
    if (!stream) return NULL;
    if (ma_pcm_rb_init(ma_format_s16, 1, rate, NULL, NULL, &stream->queue) != MA_SUCCESS) {
        free(stream);
        return NULL;
    }
    ma_device_config config = ma_device_config_init(capture ? ma_device_type_capture : ma_device_type_playback);
    config.sampleRate = rate;
    config.capture.format = config.playback.format = ma_format_s16;
    config.capture.channels = config.playback.channels = 1;
    config.pUserData = stream;
    config.dataCallback = transfer;
    config.notificationCallback = device_changed;
    ma_context_config context = ma_context_config_init();
#ifdef MA_APPLE_MOBILE
    context.coreaudio.sessionCategory = capture ? ma_ios_session_category_record : ma_ios_session_category_playback;
#endif
    ma_backend backend = ma_backend_null;
    if (ma_device_init_ex(silent ? &backend : NULL, silent ? 1 : 0, &context, &config, &stream->device) != MA_SUCCESS) {
        audio_free(stream);
        return NULL;
    }
    stream->open = 1;
    if ((!silent && stream->device.pContext->backend == ma_backend_null) || ma_device_start(&stream->device) != MA_SUCCESS) {
        audio_free(stream);
        return NULL;
    }
    return stream;
}
