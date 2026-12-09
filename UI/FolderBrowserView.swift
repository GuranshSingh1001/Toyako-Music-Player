import SwiftUI

@MainActor
struct FolderBrowserView: View {
    let currentURL: URL
    let rootURL: URL
    @ObservedObject var library: LocalLibrary
    @Binding var selectedURLs: Set<URL>
    let onNavigate: (URL) -> Void

    @State private var subfolders: [(url: URL, count: Int)] = []
    @State private var localTracks: [LocalTrack] = []
    @State private var isLoaded = false
    @State private var searchText = ""

    private var visibleTracks: [LocalTrack] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return localTracks }
        return localTracks.filter { track in
            track.title.localizedCaseInsensitiveContains(query) ||
            track.artist.localizedCaseInsensitiveContains(query) ||
            track.album.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        List {
            if isLoaded {
                if !subfolders.isEmpty {
                    Section(header: Text("Folders")) {
                        ForEach(subfolders, id: \.url) { folder in
                            Button {
                                onNavigate(folder.url)
                            } label: {
                                HStack {
                                    Image(systemName: "folder.fill").foregroundStyle(ToyakoDesign.Color.accent)
                                    VStack(alignment: .leading) {
                                        Text(folder.url.lastPathComponent).foregroundStyle(.primary)
                                        Text("\(folder.count) songs").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary).font(.caption)
                                }
                            }
                        }
                    }
                }

                if !localTracks.isEmpty {
                    Section(header: Text("Tracks")) {
                        Button(searchText.isEmpty ? "Select All in Folder" : "Select All Search Results") {
                            for track in visibleTracks { selectedURLs.insert(track.url.standardizedFileURL) }
                        }
                        .foregroundStyle(ToyakoDesign.Color.accent)
                        
                        ForEach(visibleTracks) { track in
                            let trackURL = track.url.standardizedFileURL
                            Button {
                                if selectedURLs.contains(trackURL) {
                                    selectedURLs.remove(trackURL)
                                } else {
                                    selectedURLs.insert(trackURL)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    LazyArtwork(url: library.artworkURL(for: track), size: 46, cornerRadius: 7)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(track.title)
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(track.artist)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        if !track.album.isEmpty && track.album != "Unknown Album" {
                                            Text(track.album)
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    Image(systemName: selectedURLs.contains(trackURL) ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundStyle(selectedURLs.contains(trackURL) ? ToyakoDesign.Color.accent : .secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search songs in this folder")
        .onAppear(perform: loadContents)
    }

    private func loadContents() {
        guard !isLoaded else { return }
        
        let currentTracks = library.tracks 
        let path = currentURL.standardizedFileURL.path
        let url = currentURL
        
        Task {
            let result = await computeFolders(tracks: currentTracks, path: path, url: url)
            self.localTracks = result.0
            self.subfolders = result.1
            self.isLoaded = true
        }
    }
    
    nonisolated private func computeFolders(tracks: [LocalTrack], path: String, url: URL) async -> ([LocalTrack], [(url: URL, count: Int)]) {
        let tracksInFolder = tracks.filter {
            $0.url.deletingLastPathComponent().standardizedFileURL.path == path
        }
        
        var folderCounts: [URL: Int] = [:]
        for track in tracks {
            let trackDir = track.url.deletingLastPathComponent().standardizedFileURL.path
            let descendantPrefix = path.hasSuffix("/") ? path : path + "/"
            if trackDir.hasPrefix(descendantPrefix) {
                let relativePath = trackDir.replacingOccurrences(of: path + "/", with: "")
                let firstComponent = relativePath.components(separatedBy: "/").first ?? ""
                if !firstComponent.isEmpty {
                    let subfolderURL = url.appendingPathComponent(firstComponent)
                    folderCounts[subfolderURL, default: 0] += 1
                }
            }
        }
        
        let sortedSubfolders = folderCounts.map { (url: $0.key, count: $0.value) }
            .sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
        
        return (tracksInFolder.sorted { $0.title < $1.title }, sortedSubfolders)
    }
}
