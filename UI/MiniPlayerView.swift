import SwiftUI
import UIKit

struct MiniPlayerView: View {
    @EnvironmentObject var audioManager: AudioEngineManager
    let isNowPlayingPresented: Bool
    let onOpenNowPlaying: () -> Void
    /// Reports the cover's on-screen frame and image for the open animation.
    let onArtworkChange: (CGRect?, Data?) -> Void

    @State private var artworkFrame: CGRect = .zero
    @State private var artworkData: Data?

    var body: some View {
        HStack(spacing: 10) {
            Button {
                // Report again on tap, in case another tab reported last.
                onArtworkChange(artworkFrame, artworkData)
                onOpenNowPlaying()
            } label: {
                HStack(spacing: 12) {
                    artwork
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .global)
                        } action: { frame in
                            artworkFrame = frame
                            onArtworkChange(frame, nil)
                        }
                        // Now Playing is showing this cover while it is open.
                        .opacity(isNowPlayingPresented ? 0 : 1)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(audioManager.currentTrack?.title ?? "Not Playing")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)

                        Text(audioManager.currentTrack?.artist ?? "Unknown Artist")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        MiniPlayerProgressBar()
                            .frame(height: 3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .foregroundStyle(.primary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 0) {
                Button {
                    audioManager.backward()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 32, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                PlaybackToggleButton(
                    isPlaying: audioManager.isPlaying,
                    iconSize: 18,
                    width: 38,
                    height: 44,
                    action: audioManager.togglePlayPauseFromUI
                )

                Button {
                    audioManager.forward()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 32, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .foregroundStyle(.primary)
            .disabled(audioManager.currentTrack == nil)
            .opacity(audioManager.currentTrack == nil ? 0.45 : 1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        // Keep the mini-player fully rendered while Now Playing is open.
        // The Now Playing layer is above it, so there is no reason to fade the
        // mini-player out. Keeping its content alive prevents the title, artist,
        // artwork and progress bar from going blank when Now Playing closes.
        .allowsHitTesting(!isNowPlayingPresented)
        .task(id: audioManager.currentTrack?.url) {
            guard let url = audioManager.currentTrack?.url else { return }
            let loaded = await ArtworkStore.shared.data(for: url)
            guard !Task.isCancelled else { return }
            artworkData = loaded
            onArtworkChange(nil, loaded)
        }
    }

    @ViewBuilder
    private var artwork: some View {
        if let track = audioManager.currentTrack {
            // The mini-player artwork remains independent from Now Playing.
            // Opening Now Playing uses one consistent bottom-to-top presentation
            // rather than a shared hero/matched-geometry transition.
            LazyArtwork(url: track.url, size: ToyakoArtworkSize.row, cornerRadius: ToyakoDesign.Metrics.artworkSmallRadius)
        } else {
            RoundedRectangle(cornerRadius: ToyakoDesign.Metrics.artworkSmallRadius, style: .continuous)
                .fill(.secondary.opacity(0.16))
                .frame(width: 44, height: 44)
                .overlay { Image(systemName: "music.note").foregroundStyle(.secondary) }
        }
    }
}

/// Isolated on purpose: this is the only part of the mini-player that
/// needs to redraw ~4x/sec while a track plays. Pulling it out of
/// MiniPlayerView means the title/artist/buttons (and anything else that
/// holds a reference to MiniPlayerView) don't get rebuilt on every tick.
private struct MiniPlayerProgressBar: View {
    @EnvironmentObject var clock: PlaybackClock

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.primary.opacity(0.11))

                Capsule()
                    .fill(ToyakoDesign.Color.accent)
                    .frame(
                        width: proxy.size.width * min(
                            max(clock.playbackProgress, 0),
                            1
                        )
                    )
            }
        }
    }
}



// Shared Play/Pause control: one state transition and accessibility contract
// across the compact player and the full Now Playing screen.
struct PlaybackToggleButton: View {
    let isPlaying: Bool
    let iconSize: CGFloat
    let width: CGFloat
    let height: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: iconSize, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .animation(.smooth(duration: 0.25), value: isPlaying)
                .frame(width: width, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
        .accessibilityAddTraits(.isButton)
    }
}
