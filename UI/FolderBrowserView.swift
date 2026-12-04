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
                        Button("Select All in Folder") {
                            for track in localTracks { selectedURLs.insert(track.url) }
                        }
                        .foregroundStyle(ToyakoDesign.Color.accent)
                        
                        ForEach(localTracks) { track in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(track.title).lineLimit(1)
                                    Text(track.artist).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selectedURLs.contains(track.url) {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(ToyakoDesign.Color.accent)
                                } else {
                                    Image(systemName: "circle").foregroundStyle(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if selectedURLs.contains(track.url) {
                                    selectedURLs.remove(track.url)
                                } else {
                                    selectedURLs.insert(track.url)
                                }
                            }
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .onAppear(perform: loadContents)
    }

    private func loadContents() {
        guard !isLoaded else { return }
        
        let currentTracks = library.tracks
        let path = currentURL.standardizedFileURL.path
        let rootPath = rootURL.standardizedFileURL.path
        let url = currentURL

        guard path == rootPath || path.hasPrefix(rootPath + "/") else {
            localTracks = []
            subfolders = []
            isLoaded = true
            return
        }

        Task {
            let result = await computeFolders(
                tracks: currentTracks,
                path: path,
                rootPath: rootPath,
                url: url
            )
            guard !Task.isCancelled else { return }
            self.localTracks = result.0
            self.subfolders = result.1
            self.isLoaded = true
        }
    }
    
    nonisolated private func computeFolders(
        tracks: [LocalTrack],
        path: String,
        rootPath: String,
        url: URL
    ) async -> ([LocalTrack], [(url: URL, count: Int)]) {
        guard path == rootPath || path.hasPrefix(rootPath + "/") else {
            return ([], [])
        }

        let tracksInFolder = tracks.filter {
            $0.url.deletingLastPathComponent().standardizedFileURL.path == path
        }

        var folderCounts: [URL: Int] = [:]
        let descendantPrefix = path.hasSuffix("/") ? path : path + "/"
        for track in tracks {
            let trackDir = track.url.deletingLastPathComponent().standardizedFileURL.path
            // Require a path-component boundary so /Music/A cannot match
            // /Music/Artist Extras.
            guard trackDir.hasPrefix(descendantPrefix), trackDir != path else { continue }
            let relativePath = String(trackDir.dropFirst(descendantPrefix.count))
            let firstComponent = relativePath.components(separatedBy: "/").first ?? ""
            guard !firstComponent.isEmpty else { continue }
            let subfolderURL = url.appendingPathComponent(firstComponent)
            folderCounts[subfolderURL, default: 0] += 1
        }

        let sortedSubfolders = folderCounts.map { (url: $0.key, count: $0.value) }
            .sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }

        return (tracksInFolder.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }, sortedSubfolders)
    }    }
}
