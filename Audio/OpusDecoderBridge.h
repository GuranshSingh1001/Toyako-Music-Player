#ifndef TOYAKO_OPUS_DECODER_BRIDGE_H
#define TOYAKO_OPUS_DECODER_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void *toyako_opus_open(const char *path, int32_t *errorCode);
int32_t toyako_opus_read_stereo(void *decoder, float *pcm, int32_t framesPerChannel);
int64_t toyako_opus_total_frames(void *decoder);
int64_t toyako_opus_tell_frames(void *decoder);
int32_t toyako_opus_seek_frames(void *decoder, int64_t frame);
void toyako_opus_close(void *decoder);

#ifdef __cplusplus
}
#endif
#endif
