# Toyako: real-time Ogg Opus playback

## Playback implementation

`.opus` tracks now use a dedicated `OpusStreamPlayer` rather than AVPlayer's
container support or a pre-decoding cache.

Pipeline:

`Ogg Opus file -> libopusfile (libogg demux + libopus decode) -> short Float32 PCM chunks -> AVAudioPlayerNode`

- `libopusfile` reads Ogg pages and decodes packets incrementally.
- The decoder reads at most 120 ms of PCM per chunk.
- Four chunks are pre-buffered; subsequent chunks are decoded as playback consumes them.
- Seeking uses `op_pcm_seek`, which handles Ogg granule positioning and decoder preroll.
- PCM is sent directly to AVAudioEngine; no intermediate CAF or M4A is written.
- AVPlayer remains in use for non-Opus formats.
- Existing Ogg metadata and embedded cover-art parsing is retained.

## Dependencies

XcodeGen/Swift Package Manager dependencies:
- `sbooth/opus-binary-xcframework` 0.3.0 (libopusfile, libopus)
- `sbooth/ogg-binary-xcframework` 0.1.3 (libogg)

The Opus XCFramework documents iOS 14+ support and requires the Ogg XCFramework
as a separate dependency. The app deployment target is iOS 18.

## Build validation

This environment cannot run Xcode, resolve Apple XCFrameworks, or test audio
hardware. Open the project through XcodeGen, resolve packages, build on a
physical iOS device, and test mono/stereo, seeking, pause/resume, background
audio, and track completion before shipping.
