# Toyako: real-time Ogg Opus playback

## Playback architecture

`.opus` tracks use a dedicated `OpusStreamPlayer` powered by `libopusfile`, a
lock-free SPSC Float32 ring buffer, and `AVAudioSourceNode`:

`Ogg Opus file -> libopusfile (background pthread) -> 5.46 s Float32 stereo ring buffer -> AVAudioSourceNode -> AVAudioEngine.mainMixerNode`

- **`Audio/Opus/OpusDecoderBridge.h` / `Audio/Opus/OpusDecoderBridge.m`**
  - Owns the `libopusfile` handle and a dedicated background decode thread (`pthread`).
  - Loops over `op_read_float_stereo` using the **total float buffer size** (`frames * 2`), filling full chunks instead of stopping after a single packet.
  - Recovers cleanly from transient `OP_HOLE` warnings (capped at 64 consecutive holes) instead of truncating playback as EOF.
  - Buffers `262,144` stereo frames (~5.46 s at 48 kHz) in a power-of-two non-interleaved Float32 SPSC ring buffer (2.0 MB per active player).
  - Primes `24,000` frames (500 ms) synchronously before playback starts so audio begins immediately with headroom.
  - Performs coalescing, non-blocking seeks via `op_pcm_seek` with accurate sample-counted position reporting.
  - Real-time render callback (`toyako_opus_stream_render`) uses zero allocations, zero I/O, zero Objective-C messaging, and non-blocking `pthread_mutex_trylock` for seek resets.
  - Applies 5 ms micro-fades on play/pause/seek/underrun, linear per-sample volume smoothing, NaN/Inf sanitization, and a transparent C1 soft-knee limiter strictly above `±0.99`.
- **`Audio/Opus/OpusStreamPlayer.swift`**
  - Connects an `AVAudioSourceNode` directly to `engine.mainMixerNode` at 48 kHz stereo non-interleaved Float32 so Core Audio handles hardware sample-rate conversion automatically for any output route.
  - Captures only the raw C stream pointer in the render block (no `self` capture, no ARC traffic on the audio thread).
  - Pauses the audio engine 25 ms after fading out to save battery while paused.
  - Observes `AVAudioEngineConfigurationChange` to reconnect and restart cleanly across Bluetooth/AirPods/DAC/sample-rate switches.
  - Runs a main-queue 20 Hz monitor timer (emitting `onProgress` at 4 Hz / 0.25 s, matching `PlaybackClock`, and `onFinish`/`onFailure` promptly).
  - Guarded by `timerGeneration` and `isReconfiguring` to prevent stale timers or recursive route-change loops.
- AVPlayer remains in use for non-Opus formats.
- Existing Ogg metadata and embedded cover-art parsing in `Audio/Opus/OggOpus.swift` is retained (`isOpus` now reads only the first 64 KB).

## Dependencies

XcodeGen/Swift Package Manager dependencies:
- `sbooth/opus-binary-xcframework` 0.3.0 (libopusfile, libopus)
- `sbooth/ogg-binary-xcframework` 0.1.3 (libogg)

## Validation

The C decoder and lock-free ring buffer core are stress-tested on Linux with a
stub `opus/opusfile.h` under AddressSanitizer, UndefinedBehaviorSanitizer, and
ThreadSanitizer. Full Xcode compilation and physical iOS hardware testing
(Bluetooth/AirPods switching, seeking, pause/resume, background audio, mono,
stereo, multichannel, and track completion) still need to be run in Xcode.
