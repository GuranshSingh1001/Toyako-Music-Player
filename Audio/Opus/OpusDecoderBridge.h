#ifndef TOYAKO_OPUS_DECODER_BRIDGE_H
#define TOYAKO_OPUS_DECODER_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque streaming Ogg Opus decoder backed by libopusfile and a lock-free
/// single-producer/single-consumer Float32 stereo ring buffer.
///
/// The C header intentionally exposes only opaque pointers and scalar types
/// (no C11 `_Atomic` fields) so Swift's Clang importer handles it cleanly on
/// every toolchain version.
void *toyako_opus_stream_open(
    const char *path,
    int64_t initialFrame,
    float initialVolume,
    int32_t autoplay,
    int32_t *errorCode
);

/// Starts the background decode thread (idempotent).
/// Returns 0 on success or a POSIX error code on failure.
int32_t toyako_opus_stream_start(void *stream);

/// Destroys the stream, joins its decode thread, and frees all resources.
/// Callers must ensure the audio render node is stopped before calling this.
void toyako_opus_stream_destroy(void *stream);

/// Real-time safe render function intended for AVAudioSourceNode's render block.
/// Writes non-interleaved 48 kHz Float32 stereo samples to `left` and `right`.
/// Returns 1 if any non-zero audio sample was written, or 0 for pure silence.
///
/// Never allocates, never performs I/O, never logs, and never blocks.
int32_t toyako_opus_stream_render(
    void *stream,
    float *left,
    float *right,
    int32_t frameCount
);

/// Coalescing, non-blocking seek request executed on the decode thread.
/// Safe to call from any thread.
void toyako_opus_stream_seek(void *stream, int64_t targetFrame);

/// Sets desired playback state (1 = playing, 0 = paused). The render thread
/// applies a 5 ms micro-fade on transitions to prevent clicks and pops.
void toyako_opus_stream_set_playing(void *stream, int32_t playing);

/// Returns the desired playback state (1 = playing, 0 = paused).
int32_t toyako_opus_stream_is_playing(void *stream);

/// Sets smoothed output volume in [0.0, 1.0]. Safe to call from any thread.
void toyako_opus_stream_set_volume(void *stream, float volume);

/// Returns total track length in 48 kHz PCM frames, or 0 if unknown.
int64_t toyako_opus_stream_total_frames(void *stream);

/// Returns sample-accurate current playback position in 48 kHz PCM frames.
int64_t toyako_opus_stream_current_frame(void *stream);

/// Returns 1 once EOF has been reached and every buffered sample has rendered.
int32_t toyako_opus_stream_is_finished(void *stream);

/// Returns 0 if healthy, or a negative libopusfile error code on fatal error.
int32_t toyako_opus_stream_error_code(void *stream);

/// Returns how many audio render callbacks experienced a buffer underrun.
uint64_t toyako_opus_stream_underrun_count(void *stream);

/// Returns the native decoded channel count from the initial OpusHead (1, 2, ...).
int32_t toyako_opus_stream_source_channels(void *stream);

#ifdef __cplusplus
}
#endif

#endif
