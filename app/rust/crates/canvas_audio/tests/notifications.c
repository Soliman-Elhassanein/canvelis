#define MA_ENABLE_ONLY_SPECIFIC_BACKENDS
#define MA_ENABLE_NULL
#include "../device.c"
#include <assert.h>

int main(void) {
    audio_stream *stream = audio_open(1, 1, 48000);
    assert(stream && audio_status(stream) == 1);
    ma_device__on_notification_rerouted(&stream->device);
    assert(audio_status(stream) == 1);
    for (int i = 0; i < 200 && audio_queued(stream) < 960; i++) ma_sleep(5);
    ma_uint32 before = audio_queued(stream);
    assert(before >= 960);
    ma_device__on_notification(ma_device_notification_init(&stream->device, ma_device_notification_type_interruption_began));
    assert(audio_status(stream) == 0);
    audio_stop(stream);
    ma_int16 samples[48000];
    assert(audio_read(stream, samples, 48000) >= before);
    audio_free(stream);
    return 0;
}
