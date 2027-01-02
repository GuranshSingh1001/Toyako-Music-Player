import SwiftUI

struct AllPlaylistsGridView: View {
    let playlists: [Playlist]
    let library: LocalLibrary

    var onAddSongs: (Playlist) -> Void
    var onRename: (Playlist) -> Void

    @EnvironmentObject private var audioManager: AudioEngineManager
    @AppStorage(ToyakoPreferences.libraryArtworkSizeKey) private var libraryArtworkSize = 180.0
    @State private var playlistPendingDeletion: Playlist?

    private let columns = [
        GridItem(.adaptive(minimum: ToyakoDevice.isPhone ? 150 : 180), spacing: 18)
    ]

    private var bleedArtworkURL: URL? {
        audioManager.currentTrack.flatMap { library.artworkURL(for: $0) }
            ?? playlists
                .first
                .flatMap { playlist in
                    let playlistKeys = Set(playlist.trackURLs.map { LocalLibrary.canonicalPath($0) })
                    return library.tracks.first { playlistKeys.contains(LocalLibrary.canonicalPath($0.url)) }
                }
                .flatMap { library.artworkURL(for: $0) }
    }

    var body: some View {
        ZStack {
            ArtworkBleedPageBackground(artworkURL: bleedArtworkURL)

            GeometryReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    CenteredLibraryGrid(
                    items: playlists,
                    availableWidth: proxy.size.width - (ToyakoDesign.Metrics.screenHorizontal * 2),
                    minimumItemWidth: CGFloat(libraryArtworkSize) + 24,
                    rowSpacing: 24,
                    columnSpacing: 18
                ) { playlist in
                    let playlistPaths = Set(playlist.trackURLs.map { LocalLibrary.canonicalPath($0) })
                    let playlistTracks = library.tracks.filter {
                        playlistPaths.contains(LocalLibrary.canonicalPath($0.url))
                    }

                    NavigationLink {
                        PlaylistDetailView(
                            playlist: playlist,
                            tracks: playlistTracks,
                            library: library,
                            onAddSongs: { onAddSongs(playlist) }
                        )
                    } label: {
                        PlaylistCard(
                            playlist: playlist,
                            tracks: playlistTracks,
                            artworkSize: CGFloat(libraryArtworkSize)
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button {
                            onAddSongs(playlist)
                        } label: {
                            Label("Add Songs", systemImage: "plus")
                        }

                        Button {
                            onRename(playlist)
                        } label: {
                            Label("Edit Name", systemImage: "pencil")
                        }

                        Button(role: .destructive) {
                            playlistPendingDeletion = playlist
                        } label: {
                            Label("Delete Playlist", systemImage: "trash")
                        }
                    }
                }
                .padding(.horizontal, ToyakoDesign.Metrics.screenHorizontal)
                .padding(.top, ToyakoDesign.Metrics.screenTop)
                .padding(.bottom, ToyakoDesign.Metrics.screenBottom + 24)
            }
                .toyakoScrollBounceBasedOnSize(axes: .vertical)
                .animation(.toyakoSnappy(duration: 0.22), value: libraryArtworkSize)
            }
        }
        .confirmationDialog(
            "Delete Playlist?",
            isPresented: Binding(
                get: { playlistPendingDeletion != nil },
                set: { if !$0 { playlistPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Playlist", role: .destructive) {
                guard let playlist = playlistPendingDeletion else { return }
                library.deletePlaylist(id: playlist.id)
                playlistPendingDeletion = nil
            }
            Button("Cancel", role: .cancel) {
                playlistPendingDeletion = nil
            }
        } message: {
            if let playlist = playlistPendingDeletion {
                Text("“\(playlist.name)” and its playlist entry will be deleted. Your music files will not be removed.")
            }
        }
    }
}

// MARK: - Playlist Card

private struct PlaylistCard: View {
    let playlist: Playlist
    let tracks: [LocalTrack]
    let artworkSize: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            PlaylistArtwork(
                tracks: tracks,
                playlistName: playlist.name
            )
            .frame(
                width: artworkSize,
                height: artworkSize
            )
            .clipShape(
                RoundedRectangle(
                    cornerRadius: ToyakoDesign.Metrics.artworkSmallRadius,
                    style: .continuous
                )
            )

            Text(playlist.name)
                .font(.headline)
                .lineLimit(1)

            Text(
                "\(tracks.count) " + (tracks.count == 1 ? "Song" : "Tracks")
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)

            HStack(spacing: 6) {
                Text("Playlist")
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(formatPlaylistDuration)
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .frame(width: artworkSize + 24, alignment: .leading)
        .toyakoCard(cornerRadius: ToyakoDesign.Metrics.cardRadius)
    }

    private var formatPlaylistDuration: String {
        let seconds = max(0, Int(tracks.reduce(0) { $0 + $1.duration }.rounded()))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

// MARK: - Playlist Artwork

struct PlaylistArtwork: View {
    let tracks: [LocalTrack]
    let playlistName: String

    private var urls: [URL] {
        Array(tracks.prefix(4)).map(\.url)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width / 2
            let height = proxy.size.height / 2

            if urls.isEmpty {
                emptyArtwork
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        tile(index: 0, width: width, height: height)
                        tile(index: 1, width: width, height: height)
                    }
                    HStack(spacing: 0) {
                        tile(index: 2, width: width, height: height)
                        tile(index: 3, width: width, height: height)
                    }
                }
            }
        }
    }

    private func tile(index: Int, width: CGFloat, height: CGFloat) -> some View {
        LazyArtwork(
            url: urls[index % urls.count],
            size: max(width, height),
            cornerRadius: 0
        )
        .frame(width: width, height: height)
        .clipped()
    }

    private var emptyArtwork: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(.thinMaterial)
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 38, weight: .medium))
                    Text(playlistName)
                        .font(.caption.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
                .foregroundStyle(.secondary)
            }
    }
}


// MARK: - Playlist Detail

struct PlaylistDetailView: View {
    let playlist: Playlist
    let tracks: [LocalTrack]
    @ObservedObject var library: LocalLibrary
    let onAddSongs: () -> Void
    var randomizeTrackOrder: Bool = false

    @EnvironmentObject private var audioManager: AudioEngineManager
    @State private var searchText = ""
    @State private var sortOption: PlaylistTrackSort = .title
    @State private var sortAscending = true
    @State private var homeShuffleSeed = UInt64.random(in: 1...UInt64.max)

    private enum PlaylistTrackSort: String, CaseIterable, Identifiable {
        case title = "Title"
        case artist = "Artist"
        case album = "Album"
        case duration = "Duration"

        var id: String { rawValue }
    }

    private var sortOptionStorageKey: String { "Toyako.Playlist.SortCriterion.\(playlist.id.uuidString)" }
    private var sortDirectionStorageKey: String { "Toyako.Playlist.SortAscending.\(playlist.id.uuidString)" }

    private var currentPlaylist: Playlist {
        library.playlists.first(where: { $0.id == playlist.id }) ?? playlist
    }

    private var currentTracks: [LocalTrack] {
        let tracksByPath = Dictionary(
            library.tracks.map { (LocalLibrary.canonicalPath($0.url), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var seen = Set<String>()
        let orderedTracks: [LocalTrack] = currentPlaylist.trackURLs.compactMap { url -> LocalTrack? in
            let path = LocalLibrary.canonicalPath(url)
            guard seen.insert(path).inserted else { return nil }
            return tracksByPath[path]
        }

        guard randomizeTrackOrder else { return orderedTracks }
        var generator = PlaylistDetailSeededGenerator(seed: homeShuffleSeed)
        return orderedTracks.shuffled(using: &generator)
    }

    private var filteredTracks: [LocalTrack] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchingTracks = currentTracks.filter { track in
            guard !query.isEmpty else { return true }
            return track.title.localizedCaseInsensitiveContains(query) ||
                track.artist.localizedCaseInsensitiveContains(query) ||
                track.album.localizedCaseInsensitiveContains(query)
        }

        if randomizeTrackOrder {
            return matchingTracks
        }

        let sortedTracks: [LocalTrack]
        switch sortOption {
        case .title:
            sortedTracks = matchingTracks.sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case .artist:
            sortedTracks = matchingTracks.sorted {
                let comparison = $0.artist.localizedStandardCompare($1.artist)
                return comparison == .orderedSame
                    ? $0.title.localizedStandardCompare($1.title) == .orderedAscending
                    : comparison == .orderedAscending
            }
        case .album:
            sortedTracks = matchingTracks.sorted {
                let comparison = $0.album.localizedStandardCompare($1.album)
                return comparison == .orderedSame
                    ? $0.title.localizedStandardCompare($1.title) == .orderedAscending
                    : comparison == .orderedAscending
            }
        case .duration:
            sortedTracks = matchingTracks.sorted { $0.duration < $1.duration }
        }
        return sortAscending ? sortedTracks : Array(sortedTracks.reversed())
    }

    // Use the exact same artwork-selection rule as the Playlists page so the
    // bleed does not visually change when navigating into a playlist.
    private var bleedArtworkURL: URL? {
        audioManager.currentTrack.flatMap { library.artworkURL(for: $0) }
            ?? currentTracks.first.flatMap { library.artworkURL(for: $0) }
    }

    var body: some View {
        ZStack {
            ArtworkBleedPageBackground(artworkURL: bleedArtworkURL)

            SongListView(
                tracks: filteredTracks,
                allTracks: currentTracks,
                library: library,
                playlistID: playlist.id,
                headerView: AnyView(
                    PlaylistHeaderView(
                        playlist: currentPlaylist,
                        tracks: filteredTracks,
                        library: library,
                        onAddSongs: onAddSongs
                    )
                )
            )
        }
        .navigationTitle(currentPlaylist.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !randomizeTrackOrder {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Sort By", selection: $sortOption) {
                            ForEach(PlaylistTrackSort.allCases) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        Divider()
                        Picker("Order", selection: $sortAscending) {
                            Text("Ascending").tag(true)
                            Text("Descending").tag(false)
                        }
                    } label: {
                        Label("Sort", systemImage: "arrow.up.arrow.down")
                    }
                }
            }
        }
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: "Search songs"
        )
        .onAppear {
            if let saved = UserDefaults.standard.string(forKey: sortOptionStorageKey),
               let option = PlaylistTrackSort(rawValue: saved) {
                sortOption = option
            }
            sortAscending = UserDefaults.standard.object(forKey: sortDirectionStorageKey) as? Bool ?? true
        }
        .onChange(of: sortOption) { newValue in
            UserDefaults.standard.set(newValue.rawValue, forKey: sortOptionStorageKey)
        }
        .onChange(of: sortAscending) { newValue in
            UserDefaults.standard.set(newValue, forKey: sortDirectionStorageKey)
        }
    }
}


private struct PlaylistDetailSeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed ^ 0x9E3779B97F4A7C15
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        return value ^ (value >> 31)
    }
}
