#include <opus.h>
#include <ogg/ogg.h>

OpusEncoder *take_encoder(void) {
    int error;
    OpusEncoder *enc = opus_encoder_create(48000, 1, OPUS_APPLICATION_AUDIO, &error);
    if (!enc) return NULL;
    if (opus_encoder_ctl(enc, OPUS_SET_BITRATE(24000)) ||
        opus_encoder_ctl(enc, OPUS_SET_VBR(0)) ||
        opus_encoder_ctl(enc, OPUS_SET_COMPLEXITY(5))) {
        opus_encoder_destroy(enc);
        return NULL;
    }
    return enc;
}

void take_checksum(unsigned char *bytes, int header, int body) {
    ogg_page page = {bytes, header, bytes + header, body};
    ogg_page_checksum_set(&page);
}
