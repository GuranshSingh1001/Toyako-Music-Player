# Toyako engineering hardening

**Branch:** `hardening/ipad-engine-security-reliability`  
**Base:** `main` at `53b765cc6b587b0ec985ccee5ad37173e8c573f3`  
**Scope:** iPadOS reliability, local-library consistency, remote-control security, and regression-test infrastructure.

This branch is deliberately incremental. It does not redesign Toyako or change the README.

## Changes in this branch

### Remote-control service

- Added a high-entropy, per-session bearer token. The token is generated when the local remote starts and invalidated when it stops.
- The private remote URL is shown in Settings, with a warning to treat it like a password.
- Protected `/api/*` endpoints; the browser stores the token in session storage and sends it as a bearer header.
- Kept artwork usable by the browser with a token-bearing artwork URL, since HTML image requests cannot attach an Authorization header.
- Removed wildcard CORS and added response security headers.
- Reworked request reading to accumulate split TCP segments, parse Content-Length, enforce a 256 KB request ceiling, and reject Transfer-Encoding.
- Limited the listener to eight concurrent clients and closes stalled one-request connections after 15 seconds.
- Validated command inputs and acknowledged commands only after the main-queue operation has run.
- Moved reads of observable playback state onto the main queue.
- Added an authorized lyrics endpoint. The browser now downloads lyric payloads only when the track or lyric source changes instead of retransmitting all lyrics every playback-state poll.
- Moved audio-format inspection off the networking/UI request path and cached the result by track ID.

**Security limitation:** the web remote still uses HTTP on the local network, not TLS. The bearer token is therefore not encrypted in transit. Enable it only on a trusted private network, and turn it off when finished. This branch is not a substitute for a TLS-backed remote-access design.

### Playback and queue consistency

- Corrected queue-index handling when the currently playing queue item is removed, so Next advances to the item now occupying that position rather than skipping it.
- Kept canonical queue order separate from shuffled playback order during enqueue and Play Next operations.
- Preserved the active queue anchor during reordering and shuffle changes.
- Reset stale standalone-playback context when a completely new queue is started.
- Replaced the repeat-one force unwrap with safe current-track handling.
- Made library synchronization handle an empty completed scan and clear stale player, lyrics, queue, and Now Playing state when the current file has disappeared.
- Added AVPlayerItem status observation and a user-visible playback-failure alert.
- Serialized playback-state and recently-played cache writes to prevent detached writes from completing out of order.

### Library, metadata, and file handling

- Made empty-library scans display “No music found”.
- Added cancellation checks while enumerating library files and preserve the last known-good library if the enumerator cannot be created.
- Serialized playlist-cache writes.
- Changed album grouping and SwiftUI IDs to collision-resistant composite keys.
- Avoided treating every ampersand as an artist separator.
- Filtered LRC metadata headers, applied the LRC offset tag, and rejected invalid second fields.
- Removed a force unwrap for the Documents directory.
- Extended the import picker to accept LRC and TTML sidecars together with audio files, preserving their sibling filenames in the app's Music folder.
- Constrained folder-browser navigation to the configured root and fixed sibling-folder prefix matching.

### iPad presentation and artwork caching

- Scaled compact Now Playing spacing and artwork sizing for shorter Stage Manager windows; the system-volume slider is omitted in very short windows where it would force the controls below the viewport.
- Added memory and disk budgets for downloaded artist artwork and made its disk-cache filenames URL-safe.
- Added a 256 MB disk budget to the embedded album-artwork cache, which already used a 64 MB in-memory LRU.
- Bound fuzzy-search edit-distance work to the configured similarity threshold to avoid full-matrix work for obvious non-matches.

### Test/build infrastructure

- Added a dedicated `ToyakoTests` XCTest target.
- Added regression tests for LRC metadata filtering, offset handling, invalid timestamps, TTML parsing, album identity collisions, queue-removal indexing, and fuzzy-search ordering.
- Added an XcodeGen shared scheme for the app and test target.
- Added CI compilation of the app and XCTest bundle for the generic iOS Simulator SDK before the existing unsigned IPA archive step.
- Corrected the XcodeGen asset-catalog source declaration so the catalog is included in the resources build phase.

## Validation status

GitHub Actions on the hosted macOS 15 runner reported that CoreSimulator was unavailable ("Unable to connect to simulator") when attempting to discover an iPad simulator. The CI workflow therefore compiles the XCTest bundle for the generic iOS Simulator destination rather than claiming to execute the tests on a simulator.

A successful `build-for-testing` step verifies compilation of the app and test bundle, but does **not** execute the test methods. The test suite still needs execution on an available iPad simulator or a development Mac with a working CoreSimulator runtime.

Physical-device checks remain necessary for:
- Playback interruption/resume, Bluetooth controls, lock-screen controls, and real audio decode failures.
- Removing the currently playing track and exercising Next/Previous under shuffle and repeat.
- Deleting or moving files while a queue is active.
- Importing audio with adjacent LRC/TTML files.
- Remote authorization, token revocation, HTTP body fragmentation, and browser artwork on a trusted LAN.
- Portrait, landscape, Split View, and short Stage Manager window layouts.

## Deliberately not changed

- `README.md` was not modified.
- `main` was not modified or merged.
- No new product features or UI redesign were introduced.
