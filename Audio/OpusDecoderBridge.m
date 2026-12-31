#import "OpusDecoderBridge.h"
#import <opus/opusfile.h>

void *toyako_opus_open(const char *path, int32_t *errorCode) {
    int error = 0;
    OggOpusFile *file = op_open_file(path, &error);
    if (errorCode) *errorCode = (int32_t)error;
    return file;
}

int32_t toyako_opus_read_stereo(void *decoder, float *pcm, int32_t framesPerChannel) {
    if (!decoder || !pcm || framesPerChannel <= 0) return OP_EINVAL;
    return (int32_t)op_read_float_stereo((OggOpusFile *)decoder, pcm, framesPerChannel);
}

int64_t toyako_opus_total_frames(void *decoder) {
    return decoder ? (int64_t)op_pcm_total((OggOpusFile *)decoder, -1) : -1;
}

int64_t toyako_opus_tell_frames(void *decoder) {
    return decoder ? (int64_t)op_pcm_tell((OggOpusFile *)decoder) : -1;
}

int32_t toyako_opus_seek_frames(void *decoder, int64_t frame) {
    return decoder ? (int32_t)op_pcm_seek((OggOpusFile *)decoder, (ogg_int64_t)frame) : OP_EINVAL;
}

void toyako_opus_close(void *decoder) {
    if (decoder) op_free((OggOpusFile *)decoder);
}
