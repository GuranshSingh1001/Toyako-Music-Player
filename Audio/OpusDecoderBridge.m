#import "OpusDecoderBridge.h"
#import <opus/opusfile.h>

#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// Power-of-two capacity: 262,144 frames @ 48 kHz = ~5.46 seconds of stereo audio.
// Memory footprint: 2 channels * 262,144 * 4 bytes = 2.0 MB per active player.
#define TOYAKO_OPUS_RING_CAPACITY 262144U
#define TOYAKO_OPUS_RING_MASK (TOYAKO_OPUS_RING_CAPACITY - 1U)

// libopusfile recommends at least 120 ms stereo (5,760 frames * 2 = 11,520 floats).
#define TOYAKO_OPUS_SCRATCH_FLOATS 11520
#define TOYAKO_OPUS_DECODE_CHUNK_FRAMES 4096U

// Synchronously prime 500 ms before starting the engine so playback begins
// instantly with comfortable headroom while the decode thread fills the rest.
#define TOYAKO_OPUS_PRIME_FRAMES 24000U

// 5 ms micro-fade at 48 kHz to eliminate clicks on play, pause, seek, and underrun.
#define TOYAKO_OPUS_FADE_FRAMES 240.0f

// Recoverable OP_HOLE warnings are retried; bail only if a file is hopelessly corrupt.
#define TOYAKO_OPUS_MAX_CONSECUTIVE_HOLES 64

typedef struct ToyakoOpusStream {
    // Non-interleaved ring storage (written by decode thread, read by render thread).
    float *left;
    float *right;

    // Interleaved scratch buffer used exclusively by the decode thread (and open).
    float scratch[TOYAKO_OPUS_SCRATCH_FLOATS];

    // SPSC indices (monotonically increasing; masked only when indexing).
    _Atomic uint64_t write_index;
    _Atomic uint64_t read_index;

    // Position and lifecycle atomics.
    _Atomic int64_t total_frames;
    _Atomic int64_t base_frame;
    _Atomic uint64_t played_frames;
    _Atomic int32_t eof_reached;
    _Atomic int32_t finished;
    _Atomic int32_t error_code;
    _Atomic int32_t playing;
    _Atomic int32_t seeking;
    _Atomic float target_volume;
    _Atomic uint64_t underrun_count;
    int32_t source_channels;
    int32_t seekable;

    // Render-thread-only smoothing state (no synchronization needed).
    float current_volume;
    float current_fade;
    float last_left;
    float last_right;

    // Decoder handle owned exclusively by the decode thread once started.
    OggOpusFile *opus;

    // `seek_lock` is ONLY acquired with pthread_mutex_trylock on the render thread
    // (never blocks audio IO). The decode thread holds it strictly for the few
    // nanoseconds required to reset ring indices and counters during a seek.
    pthread_mutex_t seek_lock;

    // Decode thread control state (NEVER touched by the render thread).
    pthread_mutex_t wake_lock;
    pthread_cond_t wake_cond;
    pthread_t thread;
    int32_t thread_started;
    int32_t stop_requested;
    uint64_t seek_gen_requested;
    uint64_t seek_gen_applied;
    int64_t seek_frame_requested;
} ToyakoOpusStream;

static inline float toyako_clampf(float value, float min_val, float max_val) {
    if (!isfinite(value)) return min_val;
    if (value < min_val) return min_val;
    if (value > max_val) return max_val;
    return value;
}

static inline float toyako_sanitize_sample(float x) {
    return isfinite(x) ? x : 0.0f;
}

// Bit-exact for samples in [-0.99, 0.99]. Smooth C1 soft-knee strictly above
// 0.99 prevents harsh digital clipping on loud Opus masters or positive gain.
static inline float toyako_soft_clip(float x) {
    if (!isfinite(x)) return 0.0f;
    const float threshold = 0.99f;
    const float headroom = 0.01f;
    if (x > threshold) {
        float d = x - threshold;
        return threshold + headroom * (d / (d + headroom));
    }
    if (x < -threshold) {
        float d = -x - threshold;
        return -(threshold + headroom * (d / (d + headroom)));
    }
    return x;
}

static inline int64_t toyako_clamp_seek_frame(const ToyakoOpusStream *s, int64_t frame) {
    if (frame < 0) return 0;
    int64_t total = atomic_load_explicit(&s->total_frames, memory_order_relaxed);
    if (total > 0 && frame >= total) {
        // Seeking strictly past the final sample returns OP_EINVAL on some files.
        return total - 1;
    }
    return frame;
}

// Decodes up to `max_frames` stereo frames from libopusfile, looping over
// per-packet partial reads and retrying recoverable OP_HOLE warnings.
static uint32_t toyako_decode_frames(
    ToyakoOpusStream *s,
    float *out_left,
    float *out_right,
    uint32_t max_frames,
    int32_t *out_eof,
    int32_t *out_error
) {
    uint32_t written = 0;
    int32_t consecutive_holes = 0;
    *out_eof = 0;
    *out_error = 0;

    while (written < max_frames) {
        uint32_t remaining = max_frames - written;
        int32_t max_chunk_frames = (int32_t)(TOYAKO_OPUS_SCRATCH_FLOATS / 2);
        int32_t req_frames = remaining < (uint32_t)max_chunk_frames ? (int32_t)remaining : max_chunk_frames;
        // CRITICAL: libopusfile expects TOTAL float capacity, not frames per channel.
        int32_t buf_floats = req_frames * 2;

        int ret = op_read_float_stereo(s->opus, s->scratch, buf_floats);
        if (ret > 0) {
            consecutive_holes = 0;
            uint32_t n = (uint32_t)ret;
            if (n > remaining) n = remaining; // Defensive clamp.
            for (uint32_t i = 0; i < n; i++) {
                out_left[written + i] = toyako_sanitize_sample(s->scratch[i * 2]);
                out_right[written + i] = toyako_sanitize_sample(s->scratch[i * 2 + 1]);
            }
            written += n;
        } else if (ret == 0) {
            *out_eof = 1;
            break;
        } else if (ret == OP_HOLE) {
            consecutive_holes++;
            if (consecutive_holes > TOYAKO_OPUS_MAX_CONSECUTIVE_HOLES) {
                *out_error = OP_HOLE;
                break;
            }
            continue;
        } else {
            *out_error = ret;
            break;
        }
    }

    return written;
}

// Writes decoded frames into the ring buffer, splitting across wrap-around.
// Caller must ensure `space >= frame_count`.
static void toyako_decode_into_ring(
    ToyakoOpusStream *s,
    uint32_t max_frames,
    int32_t *out_eof,
    int32_t *out_error
) {
    uint64_t w = atomic_load_explicit(&s->write_index, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&s->read_index, memory_order_acquire);
    uint64_t used = (w >= r) ? (w - r) : 0;
    if (used >= TOYAKO_OPUS_RING_CAPACITY) {
        *out_eof = 0;
        *out_error = 0;
        return;
    }

    uint32_t free_frames = (uint32_t)(TOYAKO_OPUS_RING_CAPACITY - used);
    uint32_t to_decode = max_frames < free_frames ? max_frames : free_frames;

    uint32_t start = (uint32_t)(w & TOYAKO_OPUS_RING_MASK);
    uint32_t first_part = TOYAKO_OPUS_RING_CAPACITY - start;
    if (first_part > to_decode) first_part = to_decode;

    int32_t eof = 0;
    int32_t err = 0;
    uint32_t decoded = toyako_decode_frames(
        s,
        s->left + start,
        s->right + start,
        first_part,
        &eof,
        &err
    );

    if (decoded == first_part && decoded < to_decode && !eof && err == 0) {
        uint32_t second_part = to_decode - decoded;
        uint32_t decoded2 = toyako_decode_frames(
            s,
            s->left,
            s->right,
            second_part,
            &eof,
            &err
        );
        decoded += decoded2;
    }

    if (decoded > 0) {
        atomic_store_explicit(&s->write_index, w + decoded, memory_order_release);
    }

    *out_eof = eof;
    *out_error = err;
}

static void toyako_perform_seek_locked_ring(ToyakoOpusStream *s, int64_t target_frame) {
    // Wait: seek_lock is only ever trylocked by the audio thread for a few ns,
    // so acquiring it here never stalls audio and guarantees clean reset.
    pthread_mutex_lock(&s->seek_lock);
    atomic_store_explicit(&s->read_index, 0, memory_order_relaxed);
    atomic_store_explicit(&s->write_index, 0, memory_order_relaxed);
    atomic_store_explicit(&s->played_frames, 0, memory_order_relaxed);
    atomic_store_explicit(&s->base_frame, target_frame, memory_order_release);
    atomic_store_explicit(&s->eof_reached, 0, memory_order_release);
    atomic_store_explicit(&s->finished, 0, memory_order_release);
    atomic_store_explicit(&s->error_code, 0, memory_order_release);
    pthread_mutex_unlock(&s->seek_lock);
}

static void *toyako_decode_thread(void *arg) {
    ToyakoOpusStream *s = (ToyakoOpusStream *)arg;

    for (;;) {
        int32_t should_stop = 0;
        int32_t need_seek = 0;
        uint64_t seek_gen = 0;
        int64_t seek_frame = 0;

        pthread_mutex_lock(&s->wake_lock);
        should_stop = s->stop_requested;
        if (!should_stop && s->seek_gen_applied != s->seek_gen_requested) {
            need_seek = 1;
            seek_gen = s->seek_gen_requested;
            seek_frame = s->seek_frame_requested;
        }
        pthread_mutex_unlock(&s->wake_lock);

        if (should_stop) break;

        if (need_seek) {
            toyako_perform_seek_locked_ring(s, seek_frame);

            int seek_res = s->seekable ? op_pcm_seek(s->opus, (ogg_int64_t)seek_frame) : OP_EINVAL;
            if (seek_res != 0) {
                atomic_store_explicit(&s->error_code, seek_res, memory_order_release);
                atomic_store_explicit(&s->eof_reached, 1, memory_order_release);
                pthread_mutex_lock(&s->wake_lock);
                if (s->seek_gen_requested == seek_gen) {
                    s->seek_gen_applied = seek_gen;
                    atomic_store_explicit(&s->seeking, 0, memory_order_release);
                }
                pthread_mutex_unlock(&s->wake_lock);
                continue;
            }

            // Prime up to 500 ms before lifting the seeking mute flag so
            // playback resumes smoothly with comfortable headroom.
            int32_t eof = 0;
            int32_t err = 0;
            uint32_t primed = 0;
            while (primed < TOYAKO_OPUS_PRIME_FRAMES && !eof && err == 0) {
                pthread_mutex_lock(&s->wake_lock);
                int32_t aborted = s->stop_requested || (s->seek_gen_requested != seek_gen);
                pthread_mutex_unlock(&s->wake_lock);
                if (aborted) break;

                uint32_t chunk = TOYAKO_OPUS_PRIME_FRAMES - primed;
                if (chunk > TOYAKO_OPUS_DECODE_CHUNK_FRAMES) chunk = TOYAKO_OPUS_DECODE_CHUNK_FRAMES;
                toyako_decode_into_ring(s, chunk, &eof, &err);
                primed += chunk;
            }

            if (err != 0) {
                atomic_store_explicit(&s->error_code, err, memory_order_release);
                eof = 1;
            }
            if (eof) {
                atomic_store_explicit(&s->eof_reached, 1, memory_order_release);
            }

            pthread_mutex_lock(&s->wake_lock);
            if (s->seek_gen_requested == seek_gen) {
                s->seek_gen_applied = seek_gen;
                atomic_store_explicit(&s->seeking, 0, memory_order_release);
            }
            pthread_mutex_unlock(&s->wake_lock);
            continue;
        }

        int32_t is_eof = atomic_load_explicit(&s->eof_reached, memory_order_acquire);
        uint64_t w = atomic_load_explicit(&s->write_index, memory_order_relaxed);
        uint64_t r = atomic_load_explicit(&s->read_index, memory_order_acquire);
        uint64_t used = (w >= r) ? (w - r) : 0;
        uint64_t free_frames = (used < TOYAKO_OPUS_RING_CAPACITY) ? (TOYAKO_OPUS_RING_CAPACITY - used) : 0;

        if (!is_eof && free_frames >= TOYAKO_OPUS_DECODE_CHUNK_FRAMES) {
            int32_t eof = 0;
            int32_t err = 0;
            toyako_decode_into_ring(s, TOYAKO_OPUS_DECODE_CHUNK_FRAMES, &eof, &err);
            if (err != 0) {
                atomic_store_explicit(&s->error_code, err, memory_order_release);
                eof = 1;
            }
            if (eof) {
                atomic_store_explicit(&s->eof_reached, 1, memory_order_release);
            }
            continue;
        }

        // Wait cleanly: 0 wakeups when paused or at EOF, gentle 25 ms polling
        // while playing so the render thread never has to touch a mutex/condvar.
        pthread_mutex_lock(&s->wake_lock);
        if (!s->stop_requested && s->seek_gen_applied == s->seek_gen_requested) {
            int32_t is_playing = atomic_load_explicit(&s->playing, memory_order_relaxed);
            if (is_eof || !is_playing) {
                pthread_cond_wait(&s->wake_cond, &s->wake_lock);
            } else {
                struct timespec ts;
                clock_gettime(CLOCK_REALTIME, &ts);
                ts.tv_nsec += 25000000L; // 25 ms
                if (ts.tv_nsec >= 1000000000L) {
                    ts.tv_sec += 1;
                    ts.tv_nsec -= 1000000000L;
                }
                pthread_cond_timedwait(&s->wake_cond, &s->wake_lock, &ts);
            }
        }
        pthread_mutex_unlock(&s->wake_lock);
    }

    return NULL;
}

void *toyako_opus_stream_open(
    const char *path,
    int64_t initialFrame,
    float initialVolume,
    int32_t autoplay,
    int32_t *errorCode
) {
    if (errorCode) *errorCode = 0;
    if (!path || path[0] == '\0') {
        if (errorCode) *errorCode = OP_EINVAL;
        return NULL;
    }

    int err = 0;
    OggOpusFile *file = op_open_file(path, &err);
    if (!file) {
        if (errorCode) *errorCode = err;
        return NULL;
    }

    ToyakoOpusStream *s = (ToyakoOpusStream *)calloc(1, sizeof(ToyakoOpusStream));
    if (!s) {
        op_free(file);
        if (errorCode) *errorCode = OP_EFAULT;
        return NULL;
    }

    s->left = (float *)calloc(TOYAKO_OPUS_RING_CAPACITY, sizeof(float));
    s->right = (float *)calloc(TOYAKO_OPUS_RING_CAPACITY, sizeof(float));
    if (!s->left || !s->right) {
        free(s->left);
        free(s->right);
        free(s);
        op_free(file);
        if (errorCode) *errorCode = OP_EFAULT;
        return NULL;
    }

    s->opus = file;
    s->seekable = op_seekable(file) ? 1 : 0;

    const OpusHead *head = op_head(file, 0);
    s->source_channels = head ? (int32_t)head->channel_count : 2;

    ogg_int64_t raw_total = op_pcm_total(file, -1);
    int64_t total = raw_total > 0 ? (int64_t)raw_total : 0;
    atomic_init(&s->total_frames, total);

    int64_t start_frame = toyako_clamp_seek_frame(s, initialFrame);
    if (start_frame > 0) {
        if (!s->seekable) {
            free(s->left);
            free(s->right);
            free(s);
            op_free(file);
            if (errorCode) *errorCode = OP_EINVAL;
            return NULL;
        }
        int seek_res = op_pcm_seek(file, (ogg_int64_t)start_frame);
        if (seek_res != 0) {
            free(s->left);
            free(s->right);
            free(s);
            op_free(file);
            if (errorCode) *errorCode = seek_res;
            return NULL;
        }
    }

    float vol = toyako_clampf(initialVolume, 0.0f, 1.0f);
    atomic_init(&s->write_index, 0);
    atomic_init(&s->read_index, 0);
    atomic_init(&s->base_frame, start_frame);
    atomic_init(&s->played_frames, 0);
    atomic_init(&s->eof_reached, 0);
    atomic_init(&s->finished, 0);
    atomic_init(&s->error_code, 0);
    atomic_init(&s->playing, autoplay ? 1 : 0);
    atomic_init(&s->seeking, 0);
    atomic_init(&s->target_volume, vol);
    atomic_init(&s->underrun_count, 0);

    s->current_volume = vol;
    s->current_fade = 0.0f; // Fade in cleanly on first rendered sample.
    s->last_left = 0.0f;
    s->last_right = 0.0f;

    if (pthread_mutex_init(&s->seek_lock, NULL) != 0) {
        free(s->left);
        free(s->right);
        free(s);
        op_free(file);
        if (errorCode) *errorCode = OP_EFAULT;
        return NULL;
    }

    if (pthread_mutex_init(&s->wake_lock, NULL) != 0) {
        pthread_mutex_destroy(&s->seek_lock);
        free(s->left);
        free(s->right);
        free(s);
        op_free(file);
        if (errorCode) *errorCode = OP_EFAULT;
        return NULL;
    }

    if (pthread_cond_init(&s->wake_cond, NULL) != 0) {
        pthread_mutex_destroy(&s->wake_lock);
        pthread_mutex_destroy(&s->seek_lock);
        free(s->left);
        free(s->right);
        free(s);
        op_free(file);
        if (errorCode) *errorCode = OP_EFAULT;
        return NULL;
    }

    // Synchronously prime 500 ms before returning so playback starts immediately.
    int32_t eof = 0;
    int32_t decode_err = 0;
    uint32_t primed = 0;
    while (primed < TOYAKO_OPUS_PRIME_FRAMES && !eof && decode_err == 0) {
        uint32_t chunk = TOYAKO_OPUS_PRIME_FRAMES - primed;
        if (chunk > TOYAKO_OPUS_DECODE_CHUNK_FRAMES) chunk = TOYAKO_OPUS_DECODE_CHUNK_FRAMES;
        toyako_decode_into_ring(s, chunk, &eof, &decode_err);
        primed += chunk;
    }

    if (decode_err != 0) {
        atomic_store_explicit(&s->error_code, decode_err, memory_order_release);
        eof = 1;
    }
    if (eof) {
        atomic_store_explicit(&s->eof_reached, 1, memory_order_release);
    }

    return s;
}

int32_t toyako_opus_stream_start(void *stream) {
    if (!stream) return EINVAL;
    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;

    pthread_mutex_lock(&s->wake_lock);
    if (s->thread_started) {
        pthread_mutex_unlock(&s->wake_lock);
        return 0;
    }
    s->stop_requested = 0;
    int res = pthread_create(&s->thread, NULL, toyako_decode_thread, s);
    if (res == 0) {
        s->thread_started = 1;
    }
    pthread_mutex_unlock(&s->wake_lock);
    return res;
}

void toyako_opus_stream_destroy(void *stream) {
    if (!stream) return;
    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;

    int32_t should_join = 0;
    pthread_mutex_lock(&s->wake_lock);
    s->stop_requested = 1;
    should_join = s->thread_started;
    pthread_cond_signal(&s->wake_cond);
    pthread_mutex_unlock(&s->wake_lock);

    if (should_join) {
        pthread_join(s->thread, NULL);
    }

    if (s->opus) {
        op_free(s->opus);
        s->opus = NULL;
    }

    pthread_cond_destroy(&s->wake_cond);
    pthread_mutex_destroy(&s->wake_lock);
    pthread_mutex_destroy(&s->seek_lock);
    free(s->left);
    free(s->right);
    free(s);
}

int32_t toyako_opus_stream_render(
    void *stream,
    float *left,
    float *right,
    int32_t frameCount
) {
    if (!left || !right || frameCount <= 0) return 0;
    if (!stream) {
        memset(left, 0, (size_t)frameCount * sizeof(float));
        memset(right, 0, (size_t)frameCount * sizeof(float));
        return 0;
    }

    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;
    const float fade_step = 1.0f / TOYAKO_OPUS_FADE_FRAMES;
    const float vol_step = 1.0f / TOYAKO_OPUS_FADE_FRAMES;

    float target_vol = atomic_load_explicit(&s->target_volume, memory_order_relaxed);
    int32_t want_play = atomic_load_explicit(&s->playing, memory_order_acquire) &&
                        !atomic_load_explicit(&s->seeking, memory_order_acquire);

    // Non-blocking trylock: if the decode thread is resetting the ring for a seek
    // (~100 ns), smoothly ramp the last sample down to zero and return immediately.
    if (pthread_mutex_trylock(&s->seek_lock) != 0) {
        int32_t wrote_nonzero = 0;
        for (int32_t i = 0; i < frameCount; i++) {
            if (s->current_fade > 0.0f) {
                s->current_fade -= fade_step;
                if (s->current_fade < 0.0f) s->current_fade = 0.0f;
                float g = s->current_volume * s->current_fade;
                left[i] = toyako_soft_clip(s->last_left * g);
                right[i] = toyako_soft_clip(s->last_right * g);
                wrote_nonzero = 1;
            } else {
                left[i] = 0.0f;
                right[i] = 0.0f;
            }
        }
        return wrote_nonzero;
    }

    // Fast path when already faded down (paused or waiting on seek).
    if (!want_play && s->current_fade <= 0.0f) {
        pthread_mutex_unlock(&s->seek_lock);
        s->current_volume = target_vol;
        memset(left, 0, (size_t)frameCount * sizeof(float));
        memset(right, 0, (size_t)frameCount * sizeof(float));
        return 0;
    }

    uint64_t r = atomic_load_explicit(&s->read_index, memory_order_relaxed);
    uint64_t w = atomic_load_explicit(&s->write_index, memory_order_acquire);
    uint64_t consumed = 0;
    int32_t wrote_nonzero = 0;
    int32_t counted_underrun = 0;

    for (int32_t i = 0; i < frameCount; i++) {
        // Linear per-sample volume slew eliminates zipper noise when sliding volume.
        if (s->current_volume < target_vol) {
            s->current_volume += vol_step;
            if (s->current_volume > target_vol) s->current_volume = target_vol;
        } else if (s->current_volume > target_vol) {
            s->current_volume -= vol_step;
            if (s->current_volume < target_vol) s->current_volume = target_vol;
        }

        if (!want_play) {
            // Smooth 5 ms fade-out on pause/seek; keep consuming buffered samples
            // during the ramp when available so the tail is musically continuous.
            if (s->current_fade > 0.0f) {
                if (r < w) {
                    uint32_t idx = (uint32_t)(r & TOYAKO_OPUS_RING_MASK);
                    s->last_left = s->left[idx];
                    s->last_right = s->right[idx];
                    r++;
                    consumed++;
                }
                s->current_fade -= fade_step;
                if (s->current_fade < 0.0f) s->current_fade = 0.0f;
                float g = s->current_volume * s->current_fade;
                left[i] = toyako_soft_clip(s->last_left * g);
                right[i] = toyako_soft_clip(s->last_right * g);
                wrote_nonzero = 1;
            } else {
                left[i] = 0.0f;
                right[i] = 0.0f;
            }
            continue;
        }

        if (r < w) {
            uint32_t idx = (uint32_t)(r & TOYAKO_OPUS_RING_MASK);
            float sl = s->left[idx];
            float sr = s->right[idx];
            s->last_left = sl;
            s->last_right = sr;
            r++;
            consumed++;

            if (s->current_fade < 1.0f) {
                s->current_fade += fade_step;
                if (s->current_fade > 1.0f) s->current_fade = 1.0f;
            }

            float g = s->current_volume * s->current_fade;
            left[i] = toyako_soft_clip(sl * g);
            right[i] = toyako_soft_clip(sr * g);
            wrote_nonzero = 1;
        } else {
            int32_t eof = atomic_load_explicit(&s->eof_reached, memory_order_acquire);
            if (eof) {
                atomic_store_explicit(&s->finished, 1, memory_order_release);
            } else if (!counted_underrun) {
                atomic_fetch_add_explicit(&s->underrun_count, 1, memory_order_relaxed);
                counted_underrun = 1;
            }

            if (s->current_fade > 0.0f) {
                s->current_fade -= fade_step;
                if (s->current_fade < 0.0f) s->current_fade = 0.0f;
                float g = s->current_volume * s->current_fade;
                left[i] = toyako_soft_clip(s->last_left * g);
                right[i] = toyako_soft_clip(s->last_right * g);
                wrote_nonzero = 1;
            } else {
                left[i] = 0.0f;
                right[i] = 0.0f;
            }
        }
    }

    if (consumed > 0) {
        atomic_store_explicit(&s->read_index, r, memory_order_release);
        atomic_fetch_add_explicit(&s->played_frames, consumed, memory_order_relaxed);
    }

    pthread_mutex_unlock(&s->seek_lock);
    return wrote_nonzero;
}

void toyako_opus_stream_seek(void *stream, int64_t targetFrame) {
    if (!stream) return;
    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;

    int64_t clamped = toyako_clamp_seek_frame(s, targetFrame);

    pthread_mutex_lock(&s->wake_lock);
    s->seek_frame_requested = clamped;
    s->seek_gen_requested++;
    atomic_store_explicit(&s->seeking, 1, memory_order_release);
    atomic_store_explicit(&s->base_frame, clamped, memory_order_release);
    atomic_store_explicit(&s->played_frames, 0, memory_order_release);
    atomic_store_explicit(&s->eof_reached, 0, memory_order_release);
    atomic_store_explicit(&s->finished, 0, memory_order_release);
    atomic_store_explicit(&s->error_code, 0, memory_order_release);
    pthread_cond_signal(&s->wake_cond);
    pthread_mutex_unlock(&s->wake_lock);
}

void toyako_opus_stream_set_playing(void *stream, int32_t playing) {
    if (!stream) return;
    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;

    pthread_mutex_lock(&s->wake_lock);
    atomic_store_explicit(&s->playing, playing ? 1 : 0, memory_order_release);
    pthread_cond_signal(&s->wake_cond);
    pthread_mutex_unlock(&s->wake_lock);
}

int32_t toyako_opus_stream_is_playing(void *stream) {
    if (!stream) return 0;
    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;
    return atomic_load_explicit(&s->playing, memory_order_acquire);
}

void toyako_opus_stream_set_volume(void *stream, float volume) {
    if (!stream) return;
    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;
    atomic_store_explicit(&s->target_volume, toyako_clampf(volume, 0.0f, 1.0f), memory_order_relaxed);
}

int64_t toyako_opus_stream_total_frames(void *stream) {
    if (!stream) return 0;
    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;
    return atomic_load_explicit(&s->total_frames, memory_order_relaxed);
}

int64_t toyako_opus_stream_current_frame(void *stream) {
    if (!stream) return 0;
    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;

    int64_t base = atomic_load_explicit(&s->base_frame, memory_order_acquire);
    int64_t pos = base;
    if (!atomic_load_explicit(&s->seeking, memory_order_acquire)) {
        uint64_t played = atomic_load_explicit(&s->played_frames, memory_order_relaxed);
        pos = base + (int64_t)played;
    }

    int64_t total = atomic_load_explicit(&s->total_frames, memory_order_relaxed);
    if (total > 0 && pos > total) return total;
    if (pos < 0) return 0;
    return pos;
}

int32_t toyako_opus_stream_is_finished(void *stream) {
    if (!stream) return 0;
    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;
    return atomic_load_explicit(&s->finished, memory_order_acquire);
}

int32_t toyako_opus_stream_error_code(void *stream) {
    if (!stream) return 0;
    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;
    return atomic_load_explicit(&s->error_code, memory_order_acquire);
}

uint64_t toyako_opus_stream_underrun_count(void *stream) {
    if (!stream) return 0;
    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;
    return atomic_load_explicit(&s->underrun_count, memory_order_relaxed);
}

int32_t toyako_opus_stream_source_channels(void *stream) {
    if (!stream) return 0;
    ToyakoOpusStream *s = (ToyakoOpusStream *)stream;
    return s->source_channels;
}
