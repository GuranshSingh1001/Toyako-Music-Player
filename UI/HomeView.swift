import SwiftUI

struct HomeView: View {
    let tracks: [LocalTrack]
    let albums: [AlbumGroup]
    let artists: [ArtistGroup]
    let playlists: [Playlist]
    let recentlyPlayed: [LocalTrack]
    let library: LocalLibrary
    let onImport: () -> Void
    let onNewPlaylist: () -> Void
    let onAddSongs: (Playlist) -> Void
    let currentTrack: LocalTrack?
    let isPlaying: Bool
    let onPlayTrack: (Int) -> Void
    let onPlayTrackReplacingQueue: (Int) -> Void
    let onTogglePlayPause: () -> Void
    let onShuffleAll: () -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var recommendationSeed = UInt64.random(in: 1...UInt64.max)
    @AppStorage(ToyakoPreferences.libraryArtworkSizeKey) private var libraryArtworkSize = 180.0

    private var displayedArtworkSize: CGFloat {
        let preferredSize = CGFloat(libraryArtworkSize)
        return horizontalSizeClass == .compact ? min(preferredSize, 132) : preferredSize
    }

    private let columns = [
        GridItem(.adaptive(minimum: 150), spacing: 16)
    ]

    private var recommendedAlbums: [AlbumGroup] {
        var rng = SeededGenerator(seed: recommendationSeed)
        return Array(albums.shuffled(using: &rng).prefix(8))
    }

    private var recommendedArtists: [ArtistGroup] {
        var rng = SeededGenerator(seed: recommendationSeed &+ 17)
        return Array(artists.shuffled(using: &rng).prefix(8))
    }

    private var recommendedPlaylists: [Playlist] {
        var rng = SeededGenerator(seed: recommendationSeed &+ 31)
        return Array(playlists.shuffled(using: &rng).prefix(8))
    }

    private var recommendedTracks: [LocalTrack] {
        var rng = SeededGenerator(seed: recommendationSeed &+ 53)
        return Array(tracks.shuffled(using: &rng).prefix(12))
    }

    var body: some View {
        ZStack {
            ArtworkBleedPageBackground(
                artworkURL: currentTrack.flatMap { library.artworkURL(for: $0) }
                    ?? recentlyPlayed.first.flatMap { library.artworkURL(for: $0) }
                    ?? tracks.first.flatMap { library.artworkURL(for: $0) }
            )

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 28) {
                header
                quickActions

                if let current = currentTrack {
                    continueListening(current)
                }

                let recent = recentlyPlayed.filter { $0.id != currentTrack?.id }
                if !recent.isEmpty {
                    section("Recently Played") {
                        horizontalTracks(Array(recent.prefix(12)), preservesQueue: true)
                    }
                }

                if !recommendedAlbums.isEmpty {
                    section("Recommended Albums") {
                        horizontalAlbums(recommendedAlbums)
                    }
                }

                if !recommendedArtists.isEmpty {
                    section("Recommended Artists") {
                        horizontalArtists(recommendedArtists)
                    }
                }

                if !recommendedPlaylists.isEmpty {
                    section("For You") {
                        horizontalPlaylists(recommendedPlaylists)
                    }
                }

                if !recommendedTracks.isEmpty {
                    section("Recommended for You") {
                        horizontalTracks(recommendedTracks, preservesQueue: false)
                    }
                }

                libraryOverview
                }
                .toyakoScreenPadding()
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .animation(.snappy(duration: 0.22), value: libraryArtworkSize)
        }
        .navigationTitle("Home")
        .navigationBarTitleDisplayMode(.large)

    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Your Library")
                .font(ToyakoDesign.Typography.screenTitle)

            Text(
                tracks.isEmpty
                    ? "Import music to start building your offline library."
                    : "\(tracks.count) \(tracks.count == 1 ? "track" : "tracks") ready to play offline."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }

    private var quickActions: some View {
        HStack(spacing: 12) {
            HomeActionButton(title: "Shuffle All", systemImage: "shuffle") {
                onShuffleAll()
            }

            HomeActionButton(title: "Import", systemImage: "plus") {
                onImport()
            }

            HomeActionButton(title: "Playlist", systemImage: "text.badge.plus") {
                onNewPlaylist()
            }
        }
    }

    private func continueListening(_ track: LocalTrack) -> some View {
        section("Continue Listening") {
            Button {
                if currentTrack?.id == track.id {
                    onTogglePlayPause()
                } else if let index = tracks.firstIndex(where: { $0.id == track.id }) {
                    onPlayTrack(index)
                }
            } label: {
                HStack(spacing: 14) {
                    LazyArtwork(url: library.artworkURL(for: track), size: 68)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title)
                            .font(.headline)
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if currentTrack?.id == track.id {
                            Text(isPlaying ? "Playing now" : "Paused")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .background(.thinMaterial, in: Circle())
                }
                .padding(16)
                .background {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay {
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .stroke(.primary.opacity(0.14), lineWidth: 1)
                        }
                }
                .overlay(alignment: .trailing) {
                    LinearGradient(
                        colors: [.white.opacity(0.10), .clear, .clear],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .allowsHitTesting(false)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func section<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: ToyakoDesign.Metrics.itemSpacing) {
            ToyakoSectionHeader(title)
            content()
        }
    }

    private func horizontalTracks(
        _ items: [LocalTrack],
        preservesQueue: Bool = true
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            // These sections are intentionally small (12 items max). A regular
            // HStack avoids the repeated child measurement/prefetch work of a
            // nested LazyHStack inside the vertical LazyVStack, which makes
            // scrolling and artwork arrival noticeably more stable.
            HStack(spacing: 14) {
                ForEach(items) { track in
                    Button {
                        if let index = tracks.firstIndex(where: { $0.id == track.id }) {
                            if preservesQueue {
                                onPlayTrack(index)
                            } else {
                                onPlayTrackReplacingQueue(index)
                            }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            LazyArtwork(
                                url: library.artworkURL(for: track),
                                size: CGFloat(libraryArtworkSize)
                            )
                            .frame(width: CGFloat(libraryArtworkSize), height: CGFloat(libraryArtworkSize))
                            .toyakoArtwork()
                            Text(track.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(track.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(12)
                        .frame(width: CGFloat(libraryArtworkSize) + 24, alignment: .topLeading)
                        .toyakoCard(cornerRadius: ToyakoDesign.Metrics.cardRadius)
                        
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        // Allow the card's native press/scale highlight to extend beyond the scroll viewport.
        .scrollClipDisabled()
    }

    private func horizontalAlbums(_ items: [AlbumGroup]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(items) { album in
                    NavigationLink {
                        AlbumDetailView(album: album, library: library)
                            .navigationTitle(album.name)
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            LazyAlbumArtwork(url: album.artworkURL)
                                .frame(width: CGFloat(libraryArtworkSize), height: CGFloat(libraryArtworkSize))
                                .toyakoArtwork()
                            Text(album.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(album.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(12)
                        .frame(width: CGFloat(libraryArtworkSize) + 24, alignment: .topLeading)
                        .toyakoCard(cornerRadius: ToyakoDesign.Metrics.cardRadius)
                        
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        // Allow the card's native press/scale highlight to extend beyond the scroll viewport.
        .scrollClipDisabled()
    }

    private func horizontalArtists(_ items: [ArtistGroup]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 16) {
                ForEach(items) { artist in
                    NavigationLink {
                        ArtistDetailView(
                            artist: artist,
                            library: library
                        )
                        .navigationTitle(artist.name)
                        .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        VStack(spacing: 8) {
                            ArtistArtworkView(artistName: artist.name, size: 100)

                            Text(artist.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                        }
                        .frame(width: 110)
                            .padding(12)
                            .toyakoCard(cornerRadius: ToyakoDesign.Metrics.cardRadius)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        // Allow the card's native press/scale highlight to extend beyond the scroll viewport.
        .scrollClipDisabled()
    }

    private func horizontalPlaylists(_ items: [Playlist]) -> some View {
        // Build the lookup once per Home body evaluation. The previous
        // implementation searched the entire library for every track URL in
        // every featured playlist (O(playlists × playlistTracks × libraryTracks)).
        // Home can therefore become disproportionately expensive to reconcile
        // when its overlay is dismissed on a large library.
        let tracksByURL = Dictionary(
            uniqueKeysWithValues: tracks.map {
                ($0.url.standardizedFileURL, $0)
            }
        )

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(items) { playlist in
                    var seenPaths = Set<String>()
                    let playlistTracks = playlist.trackURLs.compactMap { playlistURL -> LocalTrack? in
                        let path = playlistURL.standardizedFileURL.path
                        guard seenPaths.insert(path).inserted else { return nil }
                        return tracksByURL[playlistURL.standardizedFileURL]
                    }

                    NavigationLink {
                        PlaylistDetailView(
                            playlist: playlist,
                            tracks: playlistTracks,
                            library: library,
                            onAddSongs: {
                                onAddSongs(playlist)
                            },
                            randomizeTrackOrder: true
                        )
                    } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            PlaylistArtwork(
                                tracks: playlistTracks,
                                playlistName: playlist.name
                            )
                            .frame(width: CGFloat(libraryArtworkSize), height: CGFloat(libraryArtworkSize))
                            .toyakoArtwork()

                            Text(playlist.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)

                            Text("\(playlistTracks.count) tracks")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .frame(width: CGFloat(libraryArtworkSize) + 24, alignment: .topLeading)
                        .toyakoCard(cornerRadius: ToyakoDesign.Metrics.cardRadius)
                        
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        // Allow the card's native press/scale highlight to extend beyond the scroll viewport.
        .scrollClipDisabled()
    }

    private var libraryOverview: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            HomeStatCard(title: "Tracks", value: tracks.count, systemImage: "music.note.list")
            HomeStatCard(title: "Albums", value: albums.count, systemImage: "square.stack")
            HomeStatCard(title: "Artists", value: artists.count, systemImage: "music.mic")
            HomeStatCard(title: "Playlists", value: playlists.count, systemImage: "rectangle.stack")
        }
    }
}


private struct HomeActionButton: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if horizontalSizeClass == .compact {
                    VStack(spacing: 6) {
                        Image(systemName: systemImage)
                            .font(.body.weight(.semibold))
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity, minHeight: 58)
                } else {
                    Label(title, systemImage: systemImage)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(ToyakoSecondaryButtonStyle())
    }
}

private struct HomeStatCard: View {
    let title: String
    let value: Int
    let systemImage: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 2) {
                Text("\(value)")
                    .font(.headline)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(13)
        .toyakoCard(cornerRadius: ToyakoDesign.Metrics.controlRadius)
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed ^ 0x9E3779B97F4A7C15
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

