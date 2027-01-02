import UniformTypeIdentifiers
import Foundation
import SwiftUI
import AVFoundation
import UIKit
import ImageIO
import CryptoKit

private struct LegacyFingerprint: Codable {
    let size: UInt64
    let modified: TimeInterval
}

@MainActor
class LocalLibrary:
    ObservableObject {

    private typealias FileFingerprint = ToyakoFileFingerprint

    @Published var tracks:
        [LocalTrack] = []

    @Published var albums:
        [AlbumGroup] = []

    @Published var artists:
        [ArtistGroup] = []

    @Published var playlists:
        [Playlist] = []

    @Published var statusMessage:
        String = "Scanning..."

    @Published private(set) var checksumCompletedCount: Int = 0
    @Published private(set) var checksumTotalCount: Int = 0
    @Published private(set) var isChecksumWorking: Bool = false
    @Published private(set) var isChecksumComplete: Bool = false
    @Published private(set) var isScanComplete: Bool = false
    @Published private(set) var checksumRevision: Int = 0
    @Published var importErrorMessage: String?

    nonisolated static let audioExtensions: Set<String> = [
        "mp3", "m4a", "mp4", "wav", "wave", "flac",
        "aac", "aiff", "aif", "alac", "caf", "opus"
    ]

    nonisolated static let lyricExtensions: Set<String> = [
        "lrc", "ttml", "yaml", "yml"
    ]

    struct ImportFailure: Sendable {
        let filename: String
        let reason: String
    }

    struct StagedImportBatch: Sendable {
        let urls: [URL]
        let stagingDirectory: URL?
        let failures: [ImportFailure]
    }

    private var cachedFingerprints: [String: FileFingerprint] = [:]
    private var cachedChecksums: [String: String] = [:]
    private var checksumTask: Task<Void, Never>?
    private var cachedParserVersion: Int = 0
    private var albumArtworkSources: [String: URL] = [:]
    private var scanTask: Task<Void, Never>?
    private let playlistPersistenceQueue = DispatchQueue(label: "Toyako.PlaylistPersistence", qos: .utility)

    private var legacyPlaylistsCacheURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("playlists_cache.json")
    }

    private var legacyTracksCacheURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("tracks_cache.bin")
    }

    private var legacyTracksJSONCacheURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("tracks_cache.json")
    }

    private var legacyIndexManifestURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("tracks_index_manifest.json")
    }

    /// User-visible music folder inside the app's Documents container.
    /// Creating this folder on launch makes it appear in Files for installed
    /// or sideloaded builds and gives LiveContainer a stable drop location.
    private var musicDirectoryURL: URL {
        FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Music", isDirectory: true)
    }

    private var artworkCacheDirectoryURL: URL {
        FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ToyakoArtwork", isDirectory: true)
    }

    init() {
        Self.ensureUserFoldersExist()
        loadUnifiedCache()

        // Never make the first rendered library screen wait for a filesystem scan.
        // The scan is intentionally deferred to the next run-loop turn and remains
        // on a utility task.
        DispatchQueue.main.async { [weak self] in
            self?.reloadFiles()
        }
    }

    deinit {
        scanTask?.cancel()
        checksumTask?.cancel()
    }

    nonisolated
    private static func ensureUserFoldersExist() {
        let fileManager = FileManager.default
        guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let music = documents.appendingPathComponent("Music", isDirectory: true)
        try? fileManager.createDirectory(at: music, withIntermediateDirectories: true)

        // iOS exposes the app's Documents container to Files when file sharing is
        // enabled, but an entirely empty Documents container can be omitted from
        // the Files UI. Keep a tiny user-visible placeholder inside Music so the
        // app folder and Music folder are present immediately after installation.
        let placeholder = music.appendingPathComponent("Drop Music Here.txt")
        if !fileManager.fileExists(atPath: placeholder.path) {
            let text = "Put your music files in this folder."
            try? text.write(to: placeholder, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Canonical Paths & Checksum Helpers

    nonisolated static func canonicalPath(_ url: URL) -> String {
        canonicalPath(url.standardizedFileURL.path)
    }

    nonisolated static func canonicalPath(_ rawPath: String) -> String {
        var path = rawPath
        if path.hasPrefix("/private/var/") {
            path = String(path.dropFirst("/private".count))
        }
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    /// Path relative to the app's `Documents/` folder when available.
    /// Survives iOS / LiveContainer sandbox container UUID changes.
    nonisolated static func documentsRelativePath(for rawPath: String) -> String? {
        let canonical = canonicalPath(rawPath)
        guard let range = canonical.range(of: "/Documents/") else { return nil }
        let relative = String(canonical[range.upperBound...])
        return relative.isEmpty ? nil : relative
    }

    /// O(1) lookup index over a `[path: "size:sha256"]` checksum dictionary.
    /// Avoids scanning the entire map on every relative-path fallback.
    nonisolated struct ChecksumIndex {
        let byCanonicalPath: [String: String]
        let byRelativePath: [String: String]

        init(_ map: [String: String]) {
            var byCanonical: [String: String] = [:]
            var byRelative: [String: String] = [:]
            byCanonical.reserveCapacity(map.count)
            byRelative.reserveCapacity(map.count)
            for (rawPath, record) in map {
                let key = LocalLibrary.canonicalPath(rawPath)
                byCanonical[key] = record
                if let rel = LocalLibrary.documentsRelativePath(for: key), byRelative[rel] == nil {
                    byRelative[rel] = record
                }
            }
            self.byCanonicalPath = byCanonical
            self.byRelativePath = byRelative
        }

        func record(forPath rawPath: String) -> String? {
            let key = LocalLibrary.canonicalPath(rawPath)
            if let direct = byCanonicalPath[key] { return direct }
            if let rel = LocalLibrary.documentsRelativePath(for: key),
               let byRel = byRelativePath[rel] {
                return byRel
            }
            return nil
        }

        func record(for url: URL) -> String? {
            record(forPath: LocalLibrary.canonicalPath(url))
        }
    }

    /// O(1) multi-key lookup index over `[LocalTrack]`.
    nonisolated struct TrackIndex {
        let byID: [UUID: LocalTrack]
        let byCanonicalPath: [String: LocalTrack]
        let byRelativePath: [String: LocalTrack]
        let byDigest: [String: [LocalTrack]]
        let byNameAndSize: [String: [LocalTrack]]
        let fingerprintsByPath: [String: ToyakoFileFingerprint]
        let checksumIndex: ChecksumIndex

        init(
            tracks: [LocalTrack],
            checksums: [String: String] = [:],
            fingerprints: [String: ToyakoFileFingerprint] = [:]
        ) {
            let cIndex = ChecksumIndex(checksums)
            var fpMap: [String: ToyakoFileFingerprint] = [:]
            fpMap.reserveCapacity(fingerprints.count)
            for (rawPath, fp) in fingerprints {
                fpMap[LocalLibrary.canonicalPath(rawPath)] = fp
            }

            var idMap: [UUID: LocalTrack] = [:]
            var pathMap: [String: LocalTrack] = [:]
            var relMap: [String: LocalTrack] = [:]
            var digestMap: [String: [LocalTrack]] = [:]
            var nameSizeMap: [String: [LocalTrack]] = [:]
            idMap.reserveCapacity(tracks.count)
            pathMap.reserveCapacity(tracks.count)
            relMap.reserveCapacity(tracks.count)

            for track in tracks {
                idMap[track.id] = track
                let key = LocalLibrary.canonicalPath(track.url)
                if pathMap[key] == nil { pathMap[key] = track }
                if let rel = LocalLibrary.documentsRelativePath(for: key), relMap[rel] == nil {
                    relMap[rel] = track
                }
                if let record = cIndex.record(forPath: key) {
                    let digest = LocalLibrary.parseChecksumRecord(record).digest
                    if !digest.isEmpty {
                        digestMap[digest, default: []].append(track)
                    }
                }
                if let fp = fpMap[key], fp.size > 0 {
                    let nameSizeKey = "\(track.url.lastPathComponent.lowercased())|\(fp.size)"
                    nameSizeMap[nameSizeKey, default: []].append(track)
                }
            }

            self.byID = idMap
            self.byCanonicalPath = pathMap
            self.byRelativePath = relMap
            self.byDigest = digestMap
            self.byNameAndSize = nameSizeMap
            self.fingerprintsByPath = fpMap
            self.checksumIndex = cIndex
        }

        func resolve(_ track: LocalTrack, storedChecksum: String? = nil) -> LocalTrack? {
            if let byID = byID[track.id] { return byID }

            let targetKey = LocalLibrary.canonicalPath(track.url)
            if let byPath = byCanonicalPath[targetKey] { return byPath }

            if let rel = LocalLibrary.documentsRelativePath(for: targetKey),
               let byRel = byRelativePath[rel] {
                return byRel
            }

            let record = storedChecksum ?? checksumIndex.record(forPath: targetKey)
            if let record {
                let digest = LocalLibrary.parseChecksumRecord(record).digest
                if !digest.isEmpty, let matching = byDigest[digest] {
                    let targetName = track.url.lastPathComponent.lowercased()
                    return matching.first { $0.url.lastPathComponent.lowercased() == targetName } ?? matching.first
                }
            }

            // Unique (filename + exact byte size) fallback ONLY when no checksum exists yet.
            if record == nil,
               let oldSize = fingerprintsByPath[targetKey]?.size,
               oldSize > 0 {
                let nameSizeKey = "\(track.url.lastPathComponent.lowercased())|\(oldSize)"
                if let matching = byNameAndSize[nameSizeKey], matching.count == 1 {
                    return matching[0]
                }
            }

            return nil
        }
    }

    nonisolated static func checksumRecord(forPath rawPath: String, in map: [String: String]) -> String? {
        if let direct = map[rawPath] { return direct }
        let canonical = canonicalPath(rawPath)
        if let match = map[canonical] { return match }
        let privateVariant = canonical.hasPrefix("/var/") ? "/private" + canonical : canonical
        if let match = map[privateVariant] { return match }
        if let relative = documentsRelativePath(for: canonical) {
            for (key, value) in map where documentsRelativePath(for: key) == relative {
                return value
            }
        }
        return nil
    }

    nonisolated static func parseChecksumRecord(_ record: String) -> (size: UInt64?, digest: String) {
        let components = record.split(separator: ":", maxSplits: 1)
        if components.count == 2, let storedSize = UInt64(components[0]) {
            return (storedSize, String(components[1]))
        }
        return (nil, record)
    }

    private func knownChecksum(for url: URL, playlist: Playlist? = nil, cachedIndex: ChecksumIndex) -> String? {
        if let playlistChecksums = playlist?.trackChecksums,
           let record = Self.checksumRecord(forPath: url.path, in: playlistChecksums) {
            return record
        }
        return cachedIndex.record(for: url)
    }

    private func playlistReferencePaths() -> Set<String> {
        var paths = Set<String>()
        for playlist in playlists {
            for url in playlist.trackURLs {
                paths.insert(Self.canonicalPath(url))
            }
        }
        return paths
    }

    private func hasUnresolvedPlaylistEntries() -> Bool {
        guard !playlists.isEmpty else { return false }
        let currentKeys = Set(tracks.map { Self.canonicalPath($0.url) })
        for playlist in playlists {
            for url in playlist.trackURLs where !currentKeys.contains(Self.canonicalPath(url)) {
                return true
            }
        }
        return false
    }

    var checksumsSnapshot: [String: String] { cachedChecksums }
    var fingerprintsSnapshot: [String: ToyakoFileFingerprint] { cachedFingerprints }

    func checksumRecord(for url: URL) -> String? {
        Self.checksumRecord(forPath: url.path, in: cachedChecksums)
    }

    /// Resolves a previously saved `LocalTrack` (e.g. from Recently Played,
    /// Queue, or Current Track) to its live entry in `libraryTracks`, even if
    /// the file moved folders, changed container UUID, or was re-indexed.
    func resolveTrack(
        _ track: LocalTrack,
        in libraryTracks: [LocalTrack]? = nil,
        storedChecksum: String? = nil
    ) -> LocalTrack? {
        Self.resolveTrack(
            track,
            in: libraryTracks ?? tracks,
            checksums: cachedChecksums,
            fingerprints: cachedFingerprints,
            storedChecksum: storedChecksum
        )
    }

    nonisolated static func resolveTrack(
        _ track: LocalTrack,
        in candidates: [LocalTrack],
        checksums: [String: String] = [:],
        fingerprints: [String: ToyakoFileFingerprint] = [:],
        storedChecksum: String? = nil
    ) -> LocalTrack? {
        guard !candidates.isEmpty else { return nil }
        return TrackIndex(
            tracks: candidates,
            checksums: checksums,
            fingerprints: fingerprints
        ).resolve(track, storedChecksum: storedChecksum)
    }

    // MARK: - Scanning

    func reloadFiles() {
        scanTask?.cancel()
        isScanComplete = false

        let cachedTracks = tracks
        let fingerprints = cachedFingerprints
        let parserVersion = cachedParserVersion
        let checksums = cachedChecksums
        var playlistChecksumsSnapshot: [String: String] = [:]
        for playlist in playlists {
            guard let stored = playlist.trackChecksums else { continue }
            for (path, record) in stored {
                playlistChecksumsSnapshot[Self.canonicalPath(path)] = record
            }
        }
        if cachedTracks.isEmpty {
            statusMessage = "Scanning..."
        }

        scanTask = Task(priority: .utility) { [weak self] in
            // Let the cached library render first. Both cache loading and
            // filesystem scanning stay completely off the main thread.
            await Task.yield()

            let unifiedCache = ToyakoUnifiedCache.load()
            var combinedChecksums = playlistChecksumsSnapshot
            if let historyChecksums = unifiedCache?.recentlyPlayedChecksums {
                for (path, record) in historyChecksums {
                    combinedChecksums[Self.canonicalPath(path)] = record
                }
            }
            for (path, record) in checksums {
                combinedChecksums[Self.canonicalPath(path)] = record
            }
            let savedPlayback = ToyakoUnifiedCache.loadPlaybackState()
                ?? unifiedCache?.playbackState
            let playbackRecoveryTracks = (savedPlayback?.queue ?? [])
                + (savedPlayback?.originalQueue ?? [])
                + (unifiedCache?.recentlyPlayed ?? [])
            let combinedIndex = ChecksumIndex(combinedChecksums)

            let scan = await Self.runIncrementalScan(
                cachedTracks: cachedTracks,
                recoveryTracks: playbackRecoveryTracks,
                cachedFingerprints: fingerprints,
                cachedChecksums: combinedChecksums,
                cachedParserVersion: parserVersion
            )

            guard let self else { return }

            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard !Task.isCancelled else { return }

                let libraryChanged = scan.tracks != cachedTracks || scan.fingerprints != fingerprints
                let recoverySourceTracks = cachedTracks + playbackRecoveryTracks

                if libraryChanged {
                    self.tracks = scan.tracks
                    self.cachedFingerprints = scan.fingerprints

                    let newURLByID = Dictionary(
                        scan.tracks.map { ($0.id, $0.url.standardizedFileURL) },
                        uniquingKeysWith: { _, newest in newest }
                    )

                    // A changed file at the same canonical path must be re-hashed.
                    let oldCanonicalFingerprints = Dictionary(
                        fingerprints.map { (Self.canonicalPath($0.key), $0.value) },
                        uniquingKeysWith: { _, newest in newest }
                    )
                    for (path, newFP) in scan.fingerprints {
                        let key = Self.canonicalPath(path)
                        if let oldFP = oldCanonicalFingerprints[key], oldFP != newFP {
                            self.cachedChecksums.removeValue(forKey: path)
                            self.cachedChecksums.removeValue(forKey: key)
                        }
                    }

                    // Move checksum records to the recovered location so future
                    // moves keep working immediately.
                    let referencedPaths = self.playlistReferencePaths()
                    var checksumMoves: [(oldPath: String, newPath: String, record: String)] = []
                    for oldTrack in recoverySourceTracks {
                        let oldPath = Self.canonicalPath(oldTrack.url)
                        guard let newURL = newURLByID[oldTrack.id] else { continue }
                        let newPath = Self.canonicalPath(newURL)
                        guard oldPath != newPath,
                              let record = combinedIndex.record(forPath: oldPath) else {
                            continue
                        }
                        self.cachedChecksums[newPath] = record
                        if !referencedPaths.contains(oldPath) {
                            self.cachedChecksums.removeValue(forKey: oldPath)
                        }
                        checksumMoves.append((oldPath, newPath, record))
                    }
                    if !checksumMoves.isEmpty {
                        ToyakoUnifiedCache.update { cache in
                            var values = cache.checksums ?? [:]
                            for move in checksumMoves {
                                values[move.newPath] = move.record
                                if !referencedPaths.contains(move.oldPath) {
                                    values.removeValue(forKey: move.oldPath)
                                }
                            }
                            cache.checksums = values
                        }
                    }

                    self.cachedParserVersion = 3
                    self.rebuildGroups()
                    self.statusMessage = "Indexed \(scan.tracks.count) tracks"
                    self.saveUnifiedCache()
                }

                // Always reconcile playlists — even on unchanged scans — so
                // previously orphaned entries or container UUID shifts self-heal.
                self.reconcilePlaylistsWithCurrentLibrary(
                    recoverySourceTracks: recoverySourceTracks,
                    oldFingerprints: fingerprints
                )

                self.scheduleMissingChecksums(prioritizing: self.unresolvedPlaylistCandidateURLs())
                self.isScanComplete = true
            }
        }
    }

    nonisolated
    private static func runIncrementalScan(
        cachedTracks: [LocalTrack],
        recoveryTracks: [LocalTrack],
        cachedFingerprints: [String: FileFingerprint],
        cachedChecksums: [String: String],
        cachedParserVersion: Int
    ) async -> (tracks: [LocalTrack], fingerprints: [String: FileFingerprint]) {
        let fileManager = FileManager.default

        guard let docs = fileManager.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else {
            return (cachedTracks, cachedFingerprints)
        }

        var files: [(url: URL, fingerprint: FileFingerprint)] = []

        guard let enumerator = fileManager.enumerator(
            at: docs,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .fileSizeKey,
                .contentModificationDateKey
            ],
            options: [
                .skipsHiddenFiles,
                .skipsPackageDescendants
            ]
        ) else {
            // An unavailable Documents directory is not an empty library.
            // Keep the last known-good snapshot rather than replacing it with
            // zero tracks and cascading that false empty state into playback.
            return (cachedTracks, cachedFingerprints)
        }

        while let url = enumerator.nextObject() as? URL {
                guard Self.audioExtensions.contains(
                    url.pathExtension.lowercased()
                ) else {
                    continue
                }

                guard let values = try? url.resourceValues(
                    forKeys: [
                        .isRegularFileKey,
                        .fileSizeKey,
                        .contentModificationDateKey
                    ]
                ),
                values.isRegularFile == true else {
                    continue
                }

                files.append(
                    (
                        url,
                        FileFingerprint(
                            size: UInt64(values.fileSize ?? 0),
                            modified:
                                values.contentModificationDate?
                                    .timeIntervalSinceReferenceDate ?? 0
                        )
                    )
                )
        }

        let currentFingerprints = Dictionary(
            files.map {
                (
                    Self.canonicalPath($0.url),
                    $0.fingerprint
                )
            },
            uniquingKeysWith: { first, _ in first }
        )

        let cachedCanonicalFingerprints = Dictionary(
            cachedFingerprints.map { (Self.canonicalPath($0.key), $0.value) },
            uniquingKeysWith: { _, newest in newest }
        )

        // Return immediately when the file set is unchanged. Don't re-hash
        // same-sized files for a stale recovery candidate on every app launch.
        let cacheNeedsMetadataRepair = cachedTracks.contains {
            $0.title.isEmpty || $0.duration <= 0
        }
        if currentFingerprints == cachedCanonicalFingerprints,
           files.count == cachedTracks.count,
           !cachedTracks.isEmpty,
           !cacheNeedsMetadataRepair {
            return (cachedTracks, currentFingerprints)
        }

        let cachedByPath = Dictionary(
            cachedTracks.map {
                (
                    Self.canonicalPath($0.url),
                    $0
                )
            },
            uniquingKeysWith: { first, _ in first }
        )

        var cachedTrackByCurrentPath = cachedByPath
        let currentPaths = Set(currentFingerprints.keys)
        var recoveryCandidatesByPath: [String: LocalTrack] = [:]
        for track in cachedTracks + recoveryTracks {
            recoveryCandidatesByPath[Self.canonicalPath(track.url)] = track
        }
        // Match tracks whose Documents/-relative path matches across container UUID changes.
        var recoveryByRelativePath: [String: LocalTrack] = [:]
        for (oldPath, track) in recoveryCandidatesByPath {
            if let rel = Self.documentsRelativePath(for: oldPath) {
                recoveryByRelativePath[rel] = track
            }
        }
        for file in files {
            let path = Self.canonicalPath(file.url)
            if cachedTrackByCurrentPath[path] == nil,
               let rel = Self.documentsRelativePath(for: path),
               let oldTrack = recoveryByRelativePath[rel] {
                cachedTrackByCurrentPath[path] = oldTrack
            }
        }

        let checksumIndex = ChecksumIndex(cachedChecksums)
        let checksumCandidates = recoveryCandidatesByPath.values.filter { track in
            let oldPath = Self.canonicalPath(track.url)
            return !currentPaths.contains(oldPath) && checksumIndex.record(forPath: oldPath) != nil
        }
        // A checksum match is one-to-one: identical audio files must not all
        // inherit the same cached track identity.
        var candidatesBySize: [UInt64: [LocalTrack]] = [:]
        var legacyCandidatesByFilename: [String: [LocalTrack]] = [:]
        for candidate in checksumCandidates {
            let oldPath = Self.canonicalPath(candidate.url)
            let record = checksumIndex.record(forPath: oldPath) ?? ""
            let parsed = Self.parseChecksumRecord(record)
            if let storedSize = parsed.size {
                candidatesBySize[storedSize, default: []].append(candidate)
            } else if let oldSize = cachedCanonicalFingerprints[oldPath]?.size {
                candidatesBySize[oldSize, default: []].append(candidate)
            } else {
                // Very old cache entries may have neither an encoded size nor
                // a retained fingerprint. A moved file normally keeps its
                // filename, so use that to avoid hashing the entire library.
                let filename = candidate.url.lastPathComponent.lowercased()
                legacyCandidatesByFilename[filename, default: []].append(candidate)
            }
        }

        // Check same-name files first. A normal folder move preserves the
        // filename, so this usually identifies the moved track immediately
        // instead of hashing every unrelated file with a coincidentally equal
        // byte size.
        let candidateFilenames = Set(
            checksumCandidates.map { $0.url.lastPathComponent.lowercased() }
        )
        let prioritizedFiles = files.sorted {
            let lhsMatchesName = candidateFilenames.contains($0.url.lastPathComponent.lowercased())
            let rhsMatchesName = candidateFilenames.contains($1.url.lastPathComponent.lowercased())
            return lhsMatchesName && !rhsMatchesName
        }

        for file in prioritizedFiles {
            let path = Self.canonicalPath(file.url)
            let filename = file.url.lastPathComponent.lowercased()
            let sizeCandidates = candidatesBySize[file.fingerprint.size] ?? []
            let filenameCandidates = legacyCandidatesByFilename[filename] ?? []
            let knownIDs = Set(sizeCandidates.map(\.id))
            let candidates = sizeCandidates + filenameCandidates.filter { !knownIDs.contains($0.id) }
            guard !candidates.isEmpty,
                  let digest = await Self.sha256(of: file.url) else {
                continue
            }

            let match = candidates.first { candidate in
                let oldPath = Self.canonicalPath(candidate.url)
                let record = checksumIndex.record(forPath: oldPath) ?? ""
                let storedDigest = Self.parseChecksumRecord(record).digest
                return !storedDigest.isEmpty && storedDigest == digest
            }
            guard let match else { continue }

            // Remove the matched identity from both lookup buckets so duplicate
            // audio files cannot claim the same historical track ID.
            candidatesBySize[file.fingerprint.size]?.removeAll { $0.id == match.id }
            legacyCandidatesByFilename[filename]?.removeAll { $0.id == match.id }

            // A previous failed scan may already have cached this file under a
            // fresh UUID. The checksum match must restore the older identity.
            cachedTrackByCurrentPath[path] = match
        }



        var result: [LocalTrack] = []
        result.reserveCapacity(files.count)

        var changed:
            [(Int, URL, LocalTrack?)] = []

        let metadataParserVersion = 3
        let needsParserMigration =
            cachedParserVersion < metadataParserVersion

        for (index, file) in files.enumerated() {
            let path =
                Self.canonicalPath(file.url)

            if let cached = cachedTrackByCurrentPath[path],
               !needsParserMigration,
               !cached.title.isEmpty,
               cached.duration > 0,
               Self.canonicalPath(cached.url) != path {

                // The checksum proves this is the same audio file at a new
                // location. Preserve its identity and metadata instead of
                // opening AVAsset and reparsing the entire file again.
                result.append(
                    LocalTrack(
                        id: cached.id,
                        url: file.url.standardizedFileURL,
                        title: cached.title,
                        artist: cached.artist,
                        album: cached.album,
                        genre: cached.genre,
                        duration: cached.duration,
                        artworkData: cached.artworkData
                    )
                )

            } else if let cached = cachedTrackByCurrentPath[path],
                      !needsParserMigration,
                      cachedCanonicalFingerprints[path] == file.fingerprint,
                      !cached.title.isEmpty,
                      cached.duration > 0 {

                result.append(cached)

            } else {

                result.append(
                    cachedTrackByCurrentPath[path]
                        ?? LocalTrack(
                            url: file.url,
                            title:
                                file.url
                                    .deletingPathExtension()
                                    .lastPathComponent
                        )
                )

                changed.append(
                    (
                        index,
                        file.url,
                        cachedTrackByCurrentPath[path]
                    )
                )
            }
        }

        if !changed.isEmpty {

            // Avoid opening hundreds of AVAssets simultaneously on large
            // libraries. A small bounded pool keeps indexing responsive and
            // generally finishes faster than unbounded I/O contention.
            func parseEntry(
                _ entry:
                    (Int, URL, LocalTrack?)
            ) async -> (Int, LocalTrack) {

                let (
                    index,
                    url,
                    cached
                ) = entry

                let parsed =
                    await Self.parseAsset(
                        at: url
                    )

                if let cached {
                    return (
                        index,
                        LocalTrack(
                            id: cached.id,
                            url: parsed.url,
                            title: parsed.title,
                            artist: parsed.artist,
                            album: parsed.album,
                            genre: parsed.genre,
                            duration: parsed.duration,
                            artworkData: nil
                        )
                    )
                }

                return (
                    index,
                    parsed
                )
            }

            let parsed =
                await withTaskGroup(
                    of: (Int, LocalTrack).self,
                    returning:
                        [Int: LocalTrack].self
                ) { group in

                    let concurrency =
                        min(
                            6,
                            changed.count
                        )

                    var next = 0

                    for _ in 0..<concurrency {
                        let entry =
                            changed[next]

                        next += 1

                        group.addTask {
                            await parseEntry(entry)
                        }
                    }

                    var values:
                        [Int: LocalTrack] = [:]

                    values.reserveCapacity(
                        changed.count
                    )

                    while let value =
                        await group.next() {

                        values[value.0] =
                            value.1

                        if next <
                            changed.count {

                            let entry =
                                changed[next]

                            next += 1

                            group.addTask {
                                await parseEntry(entry)
                            }
                        }
                    }

                    return values
                }

            for (index, track) in parsed {
                result[index] = track
            }
        }

        result.sort {
            $0.title.localizedCaseInsensitiveCompare(
                $1.title
            ) == .orderedAscending
        }

        return (
            result,
            currentFingerprints
        )
    }

    nonisolated
    private static func sha256(of url: URL) async -> String? {
        await Task.detached(priority: .background) {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            var hasher = SHA256()
            do {
                while true {
                    try Task.checkCancellation()
                    let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
                    if chunk.isEmpty { break }
                    hasher.update(data: chunk)
                }
                return hasher.finalize().map { String(format: "%02x", $0) }.joined()
            } catch {
                return nil
            }
        }.value
    }

    private func unresolvedPlaylistCandidateURLs() -> [URL] {
        let cachedIndex = ChecksumIndex(cachedChecksums)
        let currentByPath = Dictionary(
            tracks.map { (Self.canonicalPath($0.url), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let canonicalFingerprints = Dictionary(
            cachedFingerprints.map { (Self.canonicalPath($0.key), $0.value) },
            uniquingKeysWith: { _, newest in newest }
        )
        var targetSizes = Set<UInt64>()
        var targetNames = Set<String>()

        for playlist in playlists {
            for url in playlist.trackURLs {
                let key = Self.canonicalPath(url)
                guard currentByPath[key] == nil else { continue }
                targetNames.insert(url.lastPathComponent.lowercased())
                if let record = knownChecksum(for: url, playlist: playlist, cachedIndex: cachedIndex),
                   let size = Self.parseChecksumRecord(record).size {
                    targetSizes.insert(size)
                } else if let fp = canonicalFingerprints[key] {
                    targetSizes.insert(fp.size)
                }
            }
        }

        // Prioritize currently-valid playlist tracks and unresolved-move
        // candidates so playlists recover before background bulk hashing.
        let playlistPaths = playlistReferencePaths()
        var prioritized: [URL] = []
        for track in tracks {
            let key = Self.canonicalPath(track.url)
            guard cachedIndex.record(forPath: key) == nil else { continue }
            let name = track.url.lastPathComponent.lowercased()
            let size = canonicalFingerprints[key]?.size
            if playlistPaths.contains(key)
                || targetNames.contains(name)
                || (size != nil && targetSizes.contains(size!)) {
                prioritized.append(track.url)
            }
        }
        return prioritized
    }

    private func reconcilePlaylistsWithCurrentLibrary(
        recoverySourceTracks: [LocalTrack],
        oldFingerprints: [String: FileFingerprint]
    ) {
        guard !playlists.isEmpty else { return }

        let cachedIndex = ChecksumIndex(cachedChecksums)
        let tracksByPath = Dictionary(
            tracks.map { (Self.canonicalPath($0.url), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var tracksByRelativePath: [String: LocalTrack] = [:]
        for track in tracks {
            if let rel = Self.documentsRelativePath(for: track.url.path) {
                tracksByRelativePath[rel] = track
            }
        }
        let newURLByID = Dictionary(
            tracks.map { ($0.id, $0.url.standardizedFileURL) },
            uniquingKeysWith: { _, newest in newest }
        )
        let recoveryByPath = Dictionary(
            recoverySourceTracks.map { (Self.canonicalPath($0.url), $0) },
            uniquingKeysWith: { _, newest in newest }
        )

        var mergedFingerprints: [String: FileFingerprint] = [:]
        for (path, fp) in oldFingerprints {
            mergedFingerprints[Self.canonicalPath(path)] = fp
        }
        for (path, fp) in cachedFingerprints {
            mergedFingerprints[Self.canonicalPath(path)] = fp
        }

        var tracksByDigest: [String: [LocalTrack]] = [:]
        var tracksByNameAndSize: [String: [LocalTrack]] = [:]
        for track in tracks {
            let key = Self.canonicalPath(track.url)
            if let record = cachedIndex.record(forPath: key) {
                let digest = Self.parseChecksumRecord(record).digest
                if !digest.isEmpty {
                    tracksByDigest[digest, default: []].append(track)
                }
            }
            if let fp = mergedFingerprints[key], fp.size > 0 {
                let nameSizeKey = "\(track.url.lastPathComponent.lowercased())|\(fp.size)"
                tracksByNameAndSize[nameSizeKey, default: []].append(track)
            }
        }

        let livePlaylistPaths = Set(
            playlists.flatMap { $0.trackURLs.map { Self.canonicalPath($0) } }
                .filter { tracksByPath[$0] != nil }
        )

        var playlistsChanged = false
        var checksumsToPersist: [String: String] = [:]

        for playlistIndex in playlists.indices {
            let playlist = playlists[playlistIndex]
            var updatedChecksums = playlist.trackChecksums ?? [:]
            var playlistDirty = false

            // Mark entries that already point to an existing track so a moved
            // duplicate cannot accidentally steal their slot.
            var usedPaths = Set<String>()
            for url in playlist.trackURLs {
                let key = Self.canonicalPath(url)
                if tracksByPath[key] != nil {
                    usedPaths.insert(key)
                }
            }

            var newURLs: [URL] = []
            newURLs.reserveCapacity(playlist.trackURLs.count)

            for oldURL in playlist.trackURLs {
                let oldKey = Self.canonicalPath(oldURL)

                // Already valid on disk. Keep it and make sure its checksum is
                // persisted right on the playlist.
                if let existing = tracksByPath[oldKey] {
                    let normalized = existing.url.standardizedFileURL
                    let existingKey = Self.canonicalPath(normalized)
                    newURLs.append(normalized)
                    if updatedChecksums[existingKey] == nil,
                       let record = cachedIndex.record(forPath: existingKey) {
                        updatedChecksums[existingKey] = record
                        playlistDirty = true
                    }
                    if oldURL.standardizedFileURL != normalized {
                        playlistDirty = true
                    }
                    continue
                }

                // Missing path — try every safe recovery mechanism in order:
                let storedRecord = knownChecksum(for: oldURL, playlist: playlist, cachedIndex: cachedIndex)
                let storedParsed = storedRecord.map(Self.parseChecksumRecord)
                var matchedTrack: LocalTrack?

                // 1. Same Documents/-relative path (container UUID rotated).
                if let rel = Self.documentsRelativePath(for: oldKey),
                   let candidate = tracksByRelativePath[rel],
                   !usedPaths.contains(Self.canonicalPath(candidate.url)) {
                    matchedTrack = candidate
                }

                // 2. Identity preserved by runIncrementalScan.
                if matchedTrack == nil,
                   let oldTrack = recoveryByPath[oldKey],
                   let newURL = newURLByID[oldTrack.id],
                   let candidate = tracksByPath[Self.canonicalPath(newURL)],
                   !usedPaths.contains(Self.canonicalPath(candidate.url)) {
                    matchedTrack = candidate
                }

                // 3. Exact SHA-256 digest match (works even across multiple
                // scans or after an earlier scan assigned a new UUID).
                if matchedTrack == nil,
                   let digest = storedParsed?.digest,
                   !digest.isEmpty,
                   let candidates = tracksByDigest[digest] {
                    let available = candidates.filter { !usedPaths.contains(Self.canonicalPath($0.url)) }
                    let oldName = oldURL.lastPathComponent.lowercased()
                    matchedTrack =
                        available.first {
                            !livePlaylistPaths.contains(Self.canonicalPath($0.url))
                                && $0.url.lastPathComponent.lowercased() == oldName
                        }
                        ?? available.first { !livePlaylistPaths.contains(Self.canonicalPath($0.url)) }
                        ?? available.first { $0.url.lastPathComponent.lowercased() == oldName }
                        ?? available.first
                }

                // 4. Safe unique (filename + exact known size) fallback ONLY
                // when no checksum record exists yet (e.g., moved before the
                // initial background checksum finished).
                if matchedTrack == nil,
                   storedRecord == nil,
                   let oldSize = mergedFingerprints[oldKey]?.size,
                   oldSize > 0 {
                    let nameSizeKey = "\(oldURL.lastPathComponent.lowercased())|\(oldSize)"
                    let candidates = (tracksByNameAndSize[nameSizeKey] ?? [])
                        .filter { !usedPaths.contains(Self.canonicalPath($0.url)) }
                    if candidates.count == 1 {
                        matchedTrack = candidates[0]
                    }
                }

                if let matched = matchedTrack {
                    let newURL = matched.url.standardizedFileURL
                    let newKey = Self.canonicalPath(newURL)
                    usedPaths.insert(newKey)
                    newURLs.append(newURL)
                    playlistDirty = true

                    if let record = storedRecord ?? cachedIndex.record(forPath: newKey) {
                        updatedChecksums[newKey] = record
                        updatedChecksums.removeValue(forKey: oldKey)
                        cachedChecksums[newKey] = record
                        checksumsToPersist[newKey] = record
                    }
                } else {
                    // Truly missing (e.g., deleted or awaiting hash): keep the
                    // entry and its checksum so it can recover later.
                    newURLs.append(oldURL)
                }
            }

            if playlistDirty {
                playlists[playlistIndex].trackURLs = newURLs
                playlists[playlistIndex].trackChecksums = updatedChecksums.isEmpty ? nil : updatedChecksums
                playlistsChanged = true
            }
        }

        if !checksumsToPersist.isEmpty {
            ToyakoUnifiedCache.update { cache in
                var values = cache.checksums ?? [:]
                values.merge(checksumsToPersist) { _, new in new }
                cache.checksums = values
            }
        }
        if playlistsChanged {
            savePlaylists()
        }
    }

    private func scheduleMissingChecksums(prioritizing: [URL] = []) {
        let snapshot = tracks
        let cachedIndex = ChecksumIndex(cachedChecksums)
        let fingerprints = cachedFingerprints
        let prioritySet = Set(prioritizing.map { Self.canonicalPath($0) })
        let missing = snapshot
            .filter { cachedIndex.record(forPath: Self.canonicalPath($0.url)) == nil }
            .sorted { lhs, rhs in
                let lhsPriority = prioritySet.contains(Self.canonicalPath(lhs.url))
                let rhsPriority = prioritySet.contains(Self.canonicalPath(rhs.url))
                return lhsPriority && !rhsPriority
            }
        let priorityCount = missing.reduce(0) { count, track in
            count + (prioritySet.contains(Self.canonicalPath(track.url)) ? 1 : 0)
        }

        checksumTask?.cancel()
        checksumTotalCount = snapshot.count
        checksumCompletedCount = snapshot.count - missing.count
        isChecksumComplete = !snapshot.isEmpty && missing.isEmpty
        isChecksumWorking = !missing.isEmpty

        guard !missing.isEmpty else { return }

        let bulkFlushBatchSize = 25

        checksumTask = Task.detached(priority: .background) { [weak self] in
            var pendingAdditions: [String: String] = [:]
            var completed = snapshot.count - missing.count
            var processedCount = 0

            func flushAdditions(_ batch: [String: String], notifySync: Bool) async {
                guard !batch.isEmpty else { return }
                ToyakoUnifiedCache.update { cache in
                    var values = cache.checksums ?? [:]
                    values.merge(batch) { _, new in new }
                    cache.checksums = values
                }
                guard let self else { return }
                await MainActor.run {
                    let currentCanonicalKeys = Set(self.cachedFingerprints.keys.map { Self.canonicalPath($0) })
                    var validBatch: [String: String] = [:]
                    for (path, record) in batch where currentCanonicalKeys.contains(Self.canonicalPath(path)) {
                        validBatch[Self.canonicalPath(path)] = record
                    }
                    self.cachedChecksums.merge(validBatch) { _, new in new }
                    if !validBatch.isEmpty {
                        self.backfillPlaylistChecksums(from: validBatch)
                        if self.hasUnresolvedPlaylistEntries() {
                            self.reconcilePlaylistsWithCurrentLibrary(
                                recoverySourceTracks: [],
                                oldFingerprints: [:]
                            )
                        }
                        if notifySync {
                            self.checksumRevision &+= 1
                        }
                    }
                }
            }

            for track in missing {
                if Task.isCancelled {
                    // Never throw away hashes we already finished computing.
                    await flushAdditions(pendingAdditions, notifySync: false)
                    return
                }
                let path = Self.canonicalPath(track.url)
                if let fingerprint = fingerprints[path] ?? fingerprints[track.url.standardizedFileURL.path],
                   let digest = await Self.sha256(of: track.url) {
                    pendingAdditions[path] = "\(fingerprint.size):\(digest)"
                    completed += 1
                }
                processedCount += 1

                let currentCompleted = completed
                await MainActor.run {
                    guard let self else { return }
                    self.checksumCompletedCount = currentCompleted
                }

                // Flush right as the prioritized playlist/unresolved block
                // completes, then every 25 tracks for bulk background hashing.
                let finishedPriorityBlock = priorityCount > 0 && processedCount == priorityCount
                if finishedPriorityBlock || pendingAdditions.count >= bulkFlushBatchSize {
                    let batch = pendingAdditions
                    pendingAdditions.removeAll(keepingCapacity: true)
                    await flushAdditions(batch, notifySync: finishedPriorityBlock)
                }
            }

            await flushAdditions(pendingAdditions, notifySync: true)

            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard let self else { return }
                self.isChecksumWorking = false
                self.isChecksumComplete = self.checksumCompletedCount == self.checksumTotalCount
                self.checksumRevision &+= 1
            }
        }
    }

    private func backfillPlaylistChecksums(from newChecksums: [String: String]) {
        var changed = false
        for index in playlists.indices {
            var map = playlists[index].trackChecksums ?? [:]
            var playlistDirty = false
            for url in playlists[index].trackURLs {
                let key = Self.canonicalPath(url)
                if map[key] == nil, let record = newChecksums[key] {
                    map[key] = record
                    playlistDirty = true
                }
            }
            if playlistDirty {
                playlists[index].trackChecksums = map
                changed = true
            }
        }
        if changed {
            savePlaylists()
        }
    }

    nonisolated
    private static func parseAsset(
        at url: URL
    ) async -> LocalTrack {

        // AVFoundation cannot read Ogg, so .opus tags are parsed directly.
        if OggOpus.isOpus(url) {
            let info = OggOpus.info(for: url)
            func tag(_ key: String, or fallback: String) -> String {
                guard let value = info?.tags[key], !value.isEmpty else { return fallback }
                return value
            }
            return LocalTrack(
                url: url,
                title: tag("title", or: url.deletingPathExtension().lastPathComponent),
                artist: tag("artist", or: tag("albumartist", or: "Unknown Artist")),
                album: tag("album", or: "Unknown Album"),
                genre: tag("genre", or: "Unknown Genre"),
                duration: info?.duration ?? 0,
                artworkData: nil
            )
        }

        // Indexing deliberately reads only text metadata + duration.
        // Album artwork is hydrated separately after the library is usable;
        // decoding/downsampling cover images must never be on the critical path.
        let asset =
            AVURLAsset(
                url: url,
                options: [
                    AVURLAssetPreferPreciseDurationAndTimingKey:
                        false
                ]
            )

        async let durationValue =
            asset.load(.duration)

        // Read the complete metadata collection, not only AVFoundation's
        // normalized common metadata. Some FLAC/Vorbis files expose TITLE,
        // ARTIST and ALBUM only in their container-specific metadata.
        async let metadataValue =
            asset.load(.metadata)

        async let commonMetadataValue =
            asset.load(.commonMetadata)

        let durationSeconds =
            (try? await durationValue)?.seconds ?? 0

        let duration =
            durationSeconds.isFinite
                ? max(0, durationSeconds)
                : 0

        let metadata =
            (try? await metadataValue) ?? []

        let commonMetadata =
            (try? await commonMetadataValue) ?? []

        // Prefer the complete metadata set and append common metadata as a
        // fallback. This covers FLAC/Vorbis comments as well as MP3/MP4/iTunes
        // metadata without changing the existing parser behavior.
        let allMetadata =
            metadata + commonMetadata

        var title =
            url
                .deletingPathExtension()
                .lastPathComponent

        var artist =
            "Unknown Artist"

        var album =
            "Unknown Album"

        var genre =
            "Unknown Genre"

        // Match common keys as well as container-specific identifiers.
        // Artwork is intentionally excluded here; see hydrateArtwork().
        for item in allMetadata {

            let keys =
                metadataKeys(
                    for: item
                )

            if matchesMetadataKey(
                keys,
                aliases: [
                    "title",
                    "tit2",
                    "©nam"
                ]
            ),
            let value =
                await metadataStringValue(item),
            !value.isEmpty {

                title = value

            } else if matchesMetadataKey(
                keys,
                aliases: [
                    "artist",
                    "albumartist",
                    "album artist",
                    "tpe1",
                    "tpe2",
                    "©art",
                    "aart"
                ]
            ),
            let value =
                await metadataStringValue(item),
            !value.isEmpty {

                artist = value

            } else if matchesMetadataKey(
                keys,
                aliases: [
                    "album",
                    "albumname",
                    "talb",
                    "©alb"
                ]
            ),
            let value =
                await metadataStringValue(item),
            !value.isEmpty {

                album = value

            } else if matchesMetadataKey(
                keys,
                aliases: [
                    "genre",
                    "type",
                    "tcon",
                    "©gen"
                ]
            ),
            let value =
                await metadataStringValue(item),
            !value.isEmpty {

                genre = value
            }
        }

        return LocalTrack(
            url: url,
            title: title,
            artist: artist,
            album: album,
            genre: genre,
            duration: duration,
            artworkData: nil
        )
    }

    nonisolated
    private static func metadataKeys(
        for item: AVMetadataItem
    ) -> [String] {

        var keys: [String] = []

        if let commonKey =
            item.commonKey?.rawValue {

            keys.append(
                commonKey
            )
        }

        if let identifier =
            item.identifier?.rawValue {

            keys.append(
                identifier
            )
        }

        if let rawKey =
            item.key as? String {

            keys.append(
                rawKey
            )
        }

        // Some container-specific keys are bridged as non-String Foundation
        // objects. String(describing:) still gives us a useful identifier for
        // matching names such as TITLE / ARTIST / ALBUM.
        if let rawKey =
            item.key {

            keys.append(
                String(
                    describing:
                        rawKey
                )
            )
        }

        return Array(
            Set(
                keys.map {
                    $0
                        .trimmingCharacters(
                            in:
                                .whitespacesAndNewlines
                        )
                        .lowercased()
                }
            )
        )
    }

    nonisolated
    private static func matchesMetadataKey(
        _ keys: [String],
        aliases: [String]
    ) -> Bool {

        keys.contains { key in

            aliases.contains { alias in

                key == alias
                    || key.hasSuffix(
                        "/" + alias
                    )
                    || key.hasSuffix(
                        "." + alias
                    )
                    || key.contains(alias)
            }
        }
    }

    nonisolated
    private static func metadataStringValue(
        _ item: AVMetadataItem
    ) async -> String? {

        if let value =
            try? await item.load(.stringValue),
           !value
            .trimmingCharacters(
                in:
                    .whitespacesAndNewlines
            )
            .isEmpty {

            return value
                .trimmingCharacters(
                    in:
                        .whitespacesAndNewlines
                )
        }

        if let value =
            try? await item.load(.value) {

            if let string =
                value as? String,
               !string
                .trimmingCharacters(
                    in:
                        .whitespacesAndNewlines
                )
                .isEmpty {

                return string
                    .trimmingCharacters(
                        in:
                            .whitespacesAndNewlines
                    )
            }

            if let number =
                value as? NSNumber {

                return number.stringValue
            }
        }

        return nil
    }

    nonisolated
    private static func metadataDataValue(
        _ item: AVMetadataItem
    ) async -> Data? {

        if let data =
            try? await item.load(.dataValue) {

            return data
        }

        if let value =
            try? await item.load(.value),
           let data =
            value as? Data {

            return data
        }

        return nil
    }

    /// Warm the shared artwork cache for the currently playing track without
    /// mutating the published library. This prevents playback artwork from
    /// invalidating Home/Albums/Artists while still making the cover available.
    func refreshArtwork(
        for track: LocalTrack
    ) {

        let url =
            track.url

        Task(priority: .utility) {
            _ = await ArtworkStore.shared.data(
                for: url
            )
        }
    }

    // MARK: - Groups

    private static func albumArtworkKey(
        name: String,
        artist: String
    ) -> String {

        let normalizedName =
            name
                .trimmingCharacters(
                    in:
                        .whitespacesAndNewlines
                )
                .lowercased()

        let normalizedArtist =
            artist
                .trimmingCharacters(
                    in:
                        .whitespacesAndNewlines
                )
                .lowercased()

        return normalizedName
            + "\u{1F}"
            + normalizedArtist
    }

    /// Returns the canonical artwork source for an album. Every track in an
    /// album uses the same source as the album card, so the two can never show
    /// different embedded covers merely because individual files have slightly
    /// different artwork metadata.
    func artworkURL(
        for track: LocalTrack
    ) -> URL {

        albumArtworkSources[
            Self.albumArtworkKey(
                name: track.album,
                artist: track.artist
            )
        ] ?? track.url
    }

    private func rebuildGroups() {

        let albumDictionary =
            Dictionary(
                grouping:
                    tracks,
                by: {

                    let album =
                        $0.album
                            .trimmingCharacters(
                                in:
                                    .whitespacesAndNewlines
                            )
                            .lowercased()

                    let artist =
                        $0.artist
                            .trimmingCharacters(
                                in:
                                    .whitespacesAndNewlines
                            )
                            .lowercased()

                    return
                        "\(album)_\(artist)"
                }
            )

        albums =
            albumDictionary
                .map {
                    _,
                    trackList in

                    let name =
                        trackList.first {
                            $0.album
                                != "Unknown Album"
                        }?
                        .album
                        ??
                        "Unknown Album"

                    let artist =
                        trackList.first {
                            $0.artist
                                != "Unknown Artist"
                        }?
                        .artist
                        ??
                        "Unknown Artist"

                    return AlbumGroup(
                        name: name,
                        artist: artist,
                        artworkURL:
                            trackList.first?.url,
                        tracks: trackList
                    )
                }
                .sorted {

                    $0.name
                        .localizedCaseInsensitiveCompare(
                            $1.name
                        )
                        ==
                        .orderedAscending
                }

        albumArtworkSources =
            Dictionary(
                uniqueKeysWithValues:
                    albumDictionary.compactMap {
                        _,
                        trackList in

                        guard let source =
                            trackList.first?.url
                        else {
                            return nil
                        }

                        let name =
                            trackList.first?.album
                            ??
                            "Unknown Album"

                        let artist =
                            trackList.first?.artist
                            ??
                            "Unknown Artist"

                        return (
                            Self.albumArtworkKey(
                                name: name,
                                artist: artist
                            ),
                            source
                        )
                    }
            )

        // Split common multi-artist metadata so a track such as
        // "Aki Toyosaki, Yoko Hikasa, Satomi Sato" appears under each
        // individual artist instead of creating one combined artist.
        var artistDictionary: [String: [LocalTrack]] = [:]
        var artistDisplayNames: [String: String] = [:]

        for track in tracks {
            let names = Self.splitArtistNames(track.artist)
            for name in names {
                let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = displayName.lowercased()
                guard !key.isEmpty, key != "unknown artist" else { continue }
                artistDictionary[key, default: []].append(track)
                artistDisplayNames[key] = displayName
            }
        }

        artists =
            artistDictionary
                .map { key, trackList in
                    ArtistGroup(
                        name: artistDisplayNames[key] ?? key,
                        tracks: trackList
                    )
                }
                .sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
    }

    // MARK: - Import

    /// Claims picked files synchronously before `UIDocumentPickerDelegate`
    /// returns so iOS cannot purge temporary `Inbox` copies before the async
    /// import task runs. Original files outside the app's temp/`Inbox` folder
    /// are always copied (never moved) using `NSFileCoordinator`.
    nonisolated static func stageImportedURLs(_ urls: [URL]) -> StagedImportBatch {
        guard !urls.isEmpty else {
            return StagedImportBatch(urls: [], stagingDirectory: nil, failures: [])
        }

        let fileManager = FileManager.default
        let stagingDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("ToyakoImport-\(UUID().uuidString)", isDirectory: true)

        var stagedURLs: [URL] = []
        var failures: [ImportFailure] = []

        do {
            try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        } catch {
            let reason = error.localizedDescription
            failures = urls.map { ImportFailure(filename: $0.lastPathComponent, reason: reason) }
            return StagedImportBatch(urls: [], stagingDirectory: nil, failures: failures)
        }

        for sourceURL in urls {
            // Put each file in its own UUID subdirectory so identically named
            // files picked from different folders never overwrite each other.
            let slotDirectory = stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let stagedURL = slotDirectory.appendingPathComponent(sourceURL.lastPathComponent)

            do {
                try copyFileWithCoordination(
                    from: sourceURL,
                    to: stagedURL,
                    preferMoveIfTemporary: true,
                    fileManager: fileManager
                )
                stagedURLs.append(stagedURL)
            } catch {
                try? fileManager.removeItem(at: slotDirectory)
                print("Toyako import staging failed for \(sourceURL.lastPathComponent): \(error)")
                failures.append(
                    ImportFailure(
                        filename: sourceURL.lastPathComponent,
                        reason: error.localizedDescription
                    )
                )
            }
        }

        return StagedImportBatch(
            urls: stagedURLs,
            stagingDirectory: stagedURLs.isEmpty ? nil : stagingDirectory,
            failures: failures
        )
    }

    func importExternalURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        importExternalURLs(
            StagedImportBatch(urls: urls, stagingDirectory: nil, failures: [])
        )
    }

    func importExternalURLs(_ batch: StagedImportBatch) {
        guard !batch.urls.isEmpty || !batch.failures.isEmpty else {
            return
        }

        importErrorMessage = nil

        if batch.urls.isEmpty {
            if let stagingDirectory = batch.stagingDirectory {
                try? FileManager.default.removeItem(at: stagingDirectory)
            }
            importErrorMessage = Self.formatImportError(importedCount: 0, failures: batch.failures)
            return
        }

        statusMessage = "Importing..."

        Task {
            let result = await performImport(batch: batch)

            if result.importedCount > 0 {
                self.reloadFiles()
            }

            // Show newly imported lyrics for the song already playing.
            if result.importedLyrics {
                NotificationCenter.default.post(name: .toyakoLyricsImported, object: nil)
            }

            if result.importedCount > 0 {
                self.statusMessage =
                    "Imported \(result.importedCount) "
                    + (result.importedCount == 1 ? "file" : "files")
            }

            if !result.failures.isEmpty {
                self.importErrorMessage = Self.formatImportError(
                    importedCount: result.importedCount,
                    failures: result.failures
                )
            }
        }
    }

    nonisolated
    private static func formatImportError(
        importedCount: Int,
        failures: [ImportFailure]
    ) -> String {
        let preview = failures.prefix(5).map { "\($0.filename): \($0.reason)" }.joined(separator: "\n")
        let remaining = failures.count > 5 ? "\n…and \(failures.count - 5) more." : ""
        let header = importedCount > 0
            ? "Imported \(importedCount) file\(importedCount == 1 ? "" : "s"), but \(failures.count) failed:"
            : "Could not import \(failures.count) file\(failures.count == 1 ? "" : "s"):"
        return "\(header)\n\n\(preview)\(remaining)"
    }

    nonisolated
    private func performImport(
        batch: StagedImportBatch
    ) async -> (importedCount: Int, importedLyrics: Bool, failures: [ImportFailure]) {
        defer {
            if let stagingDirectory = batch.stagingDirectory {
                try? FileManager.default.removeItem(at: stagingDirectory)
            }
        }

        let fileManager = FileManager.default
        var failures = batch.failures

        guard let documents = fileManager.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else {
            let extra = batch.urls.map {
                ImportFailure(filename: $0.lastPathComponent, reason: "Documents directory unavailable.")
            }
            return (0, false, failures + extra)
        }

        let musicDirectory = documents.appendingPathComponent("Music", isDirectory: true)
        do {
            try fileManager.createDirectory(at: musicDirectory, withIntermediateDirectories: true)
        } catch {
            let extra = batch.urls.map {
                ImportFailure(filename: $0.lastPathComponent, reason: error.localizedDescription)
            }
            return (0, false, failures + extra)
        }

        var importedCount = 0
        var importedLyrics = false

        // Songs first, so lyrics picked in the same batch can find them.
        let orderedURLs =
            batch.urls.filter { !isLyricsFile($0) }
            + batch.urls.filter { isLyricsFile($0) }

        for sourceURL in orderedURLs {
            if isLyricsFile(sourceURL) {
                do {
                    try importLyrics(sourceURL, into: musicDirectory, fileManager: fileManager)
                    importedCount += 1
                    importedLyrics = true
                } catch {
                    print("Toyako lyrics import failed for \(sourceURL.lastPathComponent): \(error)")
                    failures.append(
                        ImportFailure(
                            filename: sourceURL.lastPathComponent,
                            reason: error.localizedDescription
                        )
                    )
                }
                continue
            }

            let destination = uniqueDestinationURL(
                for: sourceURL,
                in: musicDirectory,
                fileManager: fileManager
            )

            do {
                try Self.copyFileWithCoordination(
                    from: sourceURL,
                    to: destination,
                    preferMoveIfTemporary: true,
                    fileManager: fileManager
                )
                importedCount += 1
            } catch {
                try? fileManager.removeItem(at: destination)
                print("Toyako audio import failed for \(sourceURL.lastPathComponent): \(error)")
                failures.append(
                    ImportFailure(
                        filename: sourceURL.lastPathComponent,
                        reason: error.localizedDescription
                    )
                )
            }
        }

        return (importedCount, importedLyrics, failures)
    }

    nonisolated
    private static func isTemporaryInboxURL(_ url: URL) -> Bool {
        let resolvedPath = url.resolvingSymlinksInPath().path
        var tempPath = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        if !tempPath.hasSuffix("/") {
            tempPath.append("/")
        }
        return resolvedPath.hasPrefix(tempPath) || resolvedPath.contains("/Inbox/")
    }

    nonisolated
    private static func copyFileWithCoordination(
        from sourceURL: URL,
        to destinationURL: URL,
        preferMoveIfTemporary: Bool,
        fileManager: FileManager = .default
    ) throws {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let parent = destinationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)

        if preferMoveIfTemporary && isTemporaryInboxURL(sourceURL),
           !fileManager.fileExists(atPath: destinationURL.path) {
            do {
                try fileManager.moveItem(at: sourceURL, to: destinationURL)
                return
            } catch {
                // Fall back to coordinated copy below.
            }
        }

        var coordinationError: NSError?
        var copyError: Error?

        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordinationError) { coordinatedURL in
            do {
                if fileManager.fileExists(atPath: destinationURL.path) {
                    // Replace atomically via temp file so existing lyrics aren't lost on error.
                    try streamCopy(from: coordinatedURL, to: destinationURL)
                } else {
                    do {
                        try fileManager.copyItem(at: coordinatedURL, to: destinationURL)
                    } catch {
                        try? fileManager.removeItem(at: destinationURL)
                        try streamCopy(from: coordinatedURL, to: destinationURL)
                    }
                }
            } catch {
                copyError = error
            }
        }

        if let error = copyError ?? coordinationError {
            if isTemporaryInboxURL(sourceURL) {
                if fileManager.fileExists(atPath: destinationURL.path) {
                    try streamCopy(from: sourceURL, to: destinationURL)
                    return
                }
                do {
                    try fileManager.copyItem(at: sourceURL, to: destinationURL)
                    return
                } catch {
                    try? fileManager.removeItem(at: destinationURL)
                    try streamCopy(from: sourceURL, to: destinationURL)
                    return
                }
            }
            throw error
        }
    }

    nonisolated
    private static func streamCopy(from sourceURL: URL, to destinationURL: URL) throws {
        let fileManager = FileManager.default
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }

        let parent = destinationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)

        let tempURL = parent.appendingPathComponent(".toyako-import-\(UUID().uuidString).tmp")
        guard fileManager.createFile(atPath: tempURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: tempURL.path])
        }
        defer { try? fileManager.removeItem(at: tempURL) }

        let writer = try FileHandle(forWritingTo: tempURL)
        do {
            var reachedEOF = false
            while !reachedEOF {
                try autoreleasepool {
                    let chunk = try reader.read(upToCount: 1024 * 1024) ?? Data()
                    if chunk.isEmpty {
                        reachedEOF = true
                        return
                    }
                    try writer.write(contentsOf: chunk)
                }
            }
            try writer.close()
        } catch {
            try? writer.close()
            throw error
        }

        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }
        try fileManager.moveItem(at: tempURL, to: destinationURL)
    }

    nonisolated
    private func isLyricsFile(_ url: URL) -> Bool {
        Self.lyricExtensions.contains(url.pathExtension.lowercased())
    }

    /// Lyrics are matched to a song by file name, so they go next to the
    /// song (even in a subfolder) and replace older lyrics instead of being
    /// renamed to "Song 2.lrc".
    nonisolated
    private func importLyrics(
        _ source: URL,
        into musicDirectory: URL,
        fileManager: FileManager
    ) throws {
        var name = source.deletingPathExtension().lastPathComponent
        // "Song.lyricsfile.yaml" belongs to "Song".
        var suffix = source.pathExtension.lowercased()
        if ["yaml", "yml"].contains(suffix), name.lowercased().hasSuffix(".lyricsfile") {
            name = String(name.dropLast(".lyricsfile".count))
            suffix = "lyricsfile." + suffix
        }
        var destination = musicDirectory.appendingPathComponent(name)

        if let enumerator = fileManager.enumerator(
            at: musicDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            while let url = enumerator.nextObject() as? URL {
                let songName = url.deletingPathExtension().lastPathComponent
                guard Self.audioExtensions.contains(url.pathExtension.lowercased())
                        || OggOpus.isOpus(url)
                        || UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true,
                      songName.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                else { continue }

                destination = url.deletingPathExtension()
                break
            }
        }

        destination.appendPathExtension(suffix)

        try Self.copyFileWithCoordination(
            from: source,
            to: destination,
            preferMoveIfTemporary: true,
            fileManager: fileManager
        )
    }

    nonisolated
    private func uniqueDestinationURL(
        for source:
            URL,
        in directory:
            URL,
        fileManager:
            FileManager
    ) -> URL {

        let base =
            source
                .deletingPathExtension()
                .lastPathComponent

        let ext =
            source
                .pathExtension

        var candidate =
            directory
                .appendingPathComponent(
                    source.lastPathComponent
                )

        var number =
            2

        while fileManager.fileExists(
            atPath:
                candidate.path
        ) {

            let filename =
                ext.isEmpty
                ? "\(base) \(number)"
                : "\(base) \(number).\(ext)"

            candidate =
                directory
                    .appendingPathComponent(
                        filename
                    )

            number += 1
        }

        return candidate
    }

    // MARK: - Playlists

    func createPlaylist(
        name:
            String
    ) {

        let playlist =
            Playlist(
                name:
                    name,
                trackURLs:
                    []
            )

        playlists.append(
            playlist
        )

        savePlaylists()
    }

    func addTracksToPlaylist(
        playlistID:
            UUID,
        trackURLs:
            [URL]
    ) {

        guard let index =
            playlists.firstIndex(
                where:
                    {
                        $0.id ==
                            playlistID
                    }
            )
        else {
            return
        }

        // Compare canonical paths: equivalent file URLs may have /var vs
        // /private/var representations, and raw equality can duplicate songs.
        var existingPaths = Set(
            playlists[index].trackURLs.map { Self.canonicalPath($0) }
        )
        var checksumMap = playlists[index].trackChecksums ?? [:]
        let cachedIndex = ChecksumIndex(cachedChecksums)
        var needsHash: [URL] = []

        for url in trackURLs {
            let normalizedURL = url.standardizedFileURL
            let key = Self.canonicalPath(normalizedURL)
            guard existingPaths.insert(key).inserted else { continue }
            playlists[index].trackURLs.append(normalizedURL)
            if let record = cachedIndex.record(forPath: key) {
                checksumMap[key] = record
            } else {
                needsHash.append(normalizedURL)
            }
        }

        playlists[index].trackChecksums = checksumMap.isEmpty ? nil : checksumMap
        savePlaylists()
        if !needsHash.isEmpty {
            scheduleMissingChecksums(prioritizing: needsHash)
        }
    }

    /// Replaces a playlist's contents with the exact selection from the song picker.
    /// Existing songs keep their order; newly selected songs follow library order.
    func setPlaylistTracks(
        playlistID: UUID,
        trackURLs: [URL]
    ) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else {
            return
        }

        let selectedByPath = Dictionary(
            trackURLs.map { (Self.canonicalPath($0), $0.standardizedFileURL) },
            uniquingKeysWith: { first, _ in first }
        )
        let selectedPaths = Set(selectedByPath.keys)
        let cachedIndex = ChecksumIndex(cachedChecksums)
        let existingIndex = ChecksumIndex(playlists[index].trackChecksums ?? [:])
        var updatedChecksums: [String: String] = [:]
        var result: [URL] = []
        var includedPaths = Set<String>()
        var needsHash: [URL] = []

        func appendIfSelected(_ url: URL) {
            let normalizedURL = url.standardizedFileURL
            let key = Self.canonicalPath(normalizedURL)
            guard selectedPaths.contains(key),
                  includedPaths.insert(key).inserted else {
                return
            }
            result.append(normalizedURL)
            if let record = cachedIndex.record(forPath: key)
                ?? existingIndex.record(forPath: key) {
                updatedChecksums[key] = record
            } else {
                needsHash.append(normalizedURL)
            }
        }

        for url in playlists[index].trackURLs {
            appendIfSelected(url)
        }

        for track in tracks {
            appendIfSelected(track.url)
        }

        for path in selectedByPath.keys.sorted() {
            if let url = selectedByPath[path] {
                appendIfSelected(url)
            }
        }

        playlists[index].trackURLs = result
        playlists[index].trackChecksums = updatedChecksums.isEmpty ? nil : updatedChecksums
        savePlaylists()
        if !needsHash.isEmpty {
            scheduleMissingChecksums(prioritizing: needsHash)
        }
    }

    func removeTrackFromPlaylist(
        playlistID:
            UUID,
        trackURL:
            URL
    ) {

        guard let index =
            playlists.firstIndex(
                where:
                    {
                        $0.id ==
                            playlistID
                    }
            )
        else {
            return
        }

        let targetKey = Self.canonicalPath(trackURL)
        playlists[index]
            .trackURLs
            .removeAll {
                Self.canonicalPath($0) == targetKey
            }
        playlists[index].trackChecksums?.removeValue(forKey: targetKey)
        if playlists[index].trackChecksums?.isEmpty == true {
            playlists[index].trackChecksums = nil
        }

        savePlaylists()
    }

    func deletePlaylist(
        id: UUID
    ) {
        playlists.removeAll { $0.id == id }
        savePlaylists()
    }

    func renamePlaylist(
        id:
            UUID,
        newName:
            String
    ) {

        guard let index =
            playlists.firstIndex(
                where:
                    {
                        $0.id == id
                    }
            )
        else {
            return
        }

        playlists[index].name =
            newName

        savePlaylists()
    }

    private func savePlaylists() {

        let value =
            playlists

        // Keep playlist snapshots in submission order. Detached tasks could
        // acquire the cache lock out of order and write an older selection last.
        playlistPersistenceQueue.async {
            ToyakoUnifiedCache.update { cache in
                cache.playlists = value
            }
        }
    }

    // MARK: - Unified Binary Cache

    private static func splitArtistNames(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "unknown artist" else {
            return []
        }

        // Metadata commonly uses commas, semicolons, slashes, ampersands, or
        // explicit featuring markers for collaborations. Treat these as artist
        // separators so each collaborator gets their own artist entry and artwork.
        var value = trimmed
        value = value.replacingOccurrences(of: #"\s+(?:feat\.?|ft\.?|featuring)\s+"#, with: ",", options: .regularExpression)
        value = value.replacingOccurrences(of: "；", with: ";")
        value = value.replacingOccurrences(of: "、", with: ",")
        value = value.replacingOccurrences(of: " / ", with: ",")
        value = value.replacingOccurrences(of: ";", with: ",")
        value = value.replacingOccurrences(of: "&", with: ",")
        value = value.replacingOccurrences(of: "＆", with: ",")

        let parts = value.split(separator: ",", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return parts.isEmpty ? [trimmed] : parts
    }

    private func saveUnifiedCache() {

        let currentTracks =
            tracks

        let fingerprints =
            cachedFingerprints

        let parserVersion =
            cachedParserVersion

        Task.detached(
            priority:
                .utility
        ) {

            // Playlists and recently-played history have their own writers.
            // Do not copy those arrays into this snapshot: this scan may have
            // captured an older value and could otherwise overwrite a playlist
            // that was created/edited while the filesystem scan was running.
            ToyakoUnifiedCache.update {
                cache in

                cache.tracks =
                    currentTracks

                cache.fingerprints =
                    fingerprints

                cache.metadataParserVersion =
                    parserVersion
            }
        }
    }

    private func loadUnifiedCache() {

        if let cache =
            ToyakoUnifiedCache.load() {

            tracks =
                cache.tracks

            cachedFingerprints =
                cache.fingerprints

            cachedChecksums = cache.checksums ?? [:]

            playlists =
                cache.playlists

            cachedParserVersion =
                cache.metadataParserVersion

            statusMessage =
                "Indexed \(cache.tracks.count) tracks"

            // The unified cache is authoritative. Remove obsolete cache files
            // left by older Toyako builds after the first successful migration.
            for url in [
                legacyTracksCacheURL,
                legacyTracksJSONCacheURL,
                legacyIndexManifestURL,
                legacyPlaylistsCacheURL
            ] {

                try? FileManager.default
                    .removeItem(
                        at:
                            url
                    )
            }

            DispatchQueue.main.async {
                [weak self] in

                self?.rebuildGroups()
            }

            return
        }

        // One-time migration from all previous cache formats into ToyakoCache.bin.
        var migratedTracks:
            [LocalTrack] = []

        var migratedFingerprints:
            [String: FileFingerprint] = [:]

        var migratedPlaylists:
            [Playlist] = []

        if let data =
            try? Data(
                contentsOf:
                    legacyTracksCacheURL
            ),
           let decoded =
            Self.decodeBinaryCache(data) {

            migratedTracks =
                decoded.tracks

            migratedFingerprints =
                decoded.fingerprints

        } else if let data =
                    try? Data(
                        contentsOf:
                            legacyTracksJSONCacheURL
                    ),
                  let decoded =
                    try? JSONDecoder()
                        .decode(
                            [LocalTrack].self,
                            from:
                                data
                        ) {

            migratedTracks =
                decoded

            if let manifestData =
                try? Data(
                    contentsOf:
                        legacyIndexManifestURL
                ),
               let manifest =
                try? JSONDecoder()
                    .decode(
                        [String: LegacyFingerprint].self,
                        from:
                            manifestData
                    ) {

                migratedFingerprints =
                    manifest.mapValues {
                        FileFingerprint(
                            size:
                                $0.size,
                            modified:
                                $0.modified
                        )
                    }
            }
        }

        if let data =
            try? Data(
                contentsOf:
                    legacyPlaylistsCacheURL
            ),
           let decoded =
            try? JSONDecoder()
                .decode(
                    [Playlist].self,
                    from:
                        data
                ) {

            migratedPlaylists =
                decoded
        }

        guard
            !migratedTracks.isEmpty
                || !migratedPlaylists.isEmpty
        else {
            return
        }

        tracks =
            migratedTracks

        cachedFingerprints =
            migratedFingerprints

        playlists =
            migratedPlaylists

        cachedParserVersion =
            3

        statusMessage =
            "Indexed \(tracks.count) tracks"

        ToyakoUnifiedCache.update {
            cache in

            cache.tracks =
                migratedTracks

            cache.fingerprints =
                migratedFingerprints

            cache.playlists =
                migratedPlaylists

            cache.metadataParserVersion =
                3
        }

        for url in [
            legacyTracksCacheURL,
            legacyTracksJSONCacheURL,
            legacyIndexManifestURL,
            legacyPlaylistsCacheURL
        ] {

            try? FileManager.default
                .removeItem(
                    at:
                        url
                )
        }

        DispatchQueue.main.async {
            [weak self] in

            self?.rebuildGroups()
        }
    }

    nonisolated
    private static func encodeBinaryCache(
        tracks:
            [LocalTrack],
        fingerprints:
            [String: FileFingerprint]
    ) -> Data? {

        var data =
            Data()

        data.append(
            contentsOf:
                [
                    0x54,
                    0x4F,
                    0x59,
                    0x41,
                    0x4B,
                    0x4F,
                    0x42,
                    0x31
                ]
        )

        // TOYAKOB1
        append(
            UInt32(1),
            to:
                &data
        )

        append(
            UInt32(tracks.count),
            to:
                &data
        )

        for track in tracks {

            let path =
                track.url
                    .standardizedFileURL
                    .path

            let fingerprint =
                fingerprints[path]
                ??
                FileFingerprint(
                    size:
                        0,
                    modified:
                        0
                )

            appendUUID(
                track.id,
                to:
                    &data
            )

            appendString(
                path,
                to:
                    &data
            )

            appendString(
                track.title,
                to:
                    &data
            )

            appendString(
                track.artist,
                to:
                    &data
            )

            appendString(
                track.album,
                to:
                    &data
            )

            appendString(
                track.genre,
                to:
                    &data
            )

            append(
                track.duration,
                to:
                    &data
            )

            append(
                fingerprint.size,
                to:
                    &data
            )

            append(
                fingerprint.modified,
                to:
                    &data
            )
        }

        return data
    }

    nonisolated
    private static func decodeBinaryCache(
        _ data:
            Data
    ) -> (
        tracks:
            [LocalTrack],
        fingerprints:
            [String: FileFingerprint]
    )? {

        var reader =
            BinaryReader(
                data:
                    data
            )

        guard
            let magic =
                reader.readBytes(
                    count:
                        8
                ),
            magic ==
                [
                    0x54,
                    0x4F,
                    0x59,
                    0x41,
                    0x4B,
                    0x4F,
                    0x42,
                    0x31
                ],
            reader.readUInt32() == 1,
            let count =
                reader.readUInt32()
        else {
            return nil
        }

        var tracks:
            [LocalTrack] = []

        var fingerprints:
            [String: FileFingerprint] = [:]

        tracks.reserveCapacity(
            Int(count)
        )

        for _ in 0..<count {

            guard
                let id =
                    reader.readUUID(),
                let path =
                    reader.readString(),
                let title =
                    reader.readString(),
                let artist =
                    reader.readString(),
                let album =
                    reader.readString(),
                let genre =
                    reader.readString(),
                let duration =
                    reader.readDouble(),
                let size =
                    reader.readUInt64(),
                let modified =
                    reader.readDouble()
            else {
                return nil
            }

            let url =
                URL(
                    fileURLWithPath:
                        path
                )

            tracks.append(
                LocalTrack(
                    id:
                        id,
                    url:
                        url,
                    title:
                        title,
                    artist:
                        artist,
                    album:
                        album,
                    genre:
                        genre,
                    duration:
                        duration,
                    artworkData:
                        nil
                )
            )

            fingerprints[
                url
                    .standardizedFileURL
                    .path
            ] =
                FileFingerprint(
                    size:
                        size,
                    modified:
                        modified
                )
        }

        return (
            tracks,
            fingerprints
        )
    }

    nonisolated
    private static func append<T: FixedWidthInteger>(
        _ value:
            T,
        to data:
            inout Data
    ) {

        var little =
            value.littleEndian

        withUnsafeBytes(
            of:
                &little
        ) {

            data.append(
                contentsOf:
                    $0
            )
        }
    }

    nonisolated
    private static func append(
        _ value:
            Double,
        to data:
            inout Data
    ) {

        var bits =
            value.bitPattern.littleEndian

        withUnsafeBytes(
            of:
                &bits
        ) {

            data.append(
                contentsOf:
                    $0
            )
        }
    }

    nonisolated
    private static func appendUUID(
        _ uuid:
            UUID,
        to data:
            inout Data
    ) {

        var uuid =
            uuid

        withUnsafeBytes(
            of:
                &uuid
        ) {

            data.append(
                contentsOf:
                    $0
            )
        }
    }

    nonisolated
    private static func appendString(
        _ value:
            String,
        to data:
            inout Data
    ) {

        let bytes =
            Array(
                value.utf8
            )

        append(
            UInt32(bytes.count),
            to:
                &data
        )

        data.append(
            contentsOf:
                bytes
        )
    }

    private struct BinaryReader {

        let data:
            Data

        var offset:
            Int = 0

        mutating func readBytes(
            count:
                Int
        ) -> [UInt8]? {

            guard
                count >= 0,
                offset + count <=
                    data.count
            else {
                return nil
            }

            let result =
                Array(
                    data[
                        offset..<(offset + count)
                    ]
                )

            offset +=
                count

            return result
        }

        mutating func readUInt32()
            -> UInt32? {

            guard
                let bytes =
                    readBytes(
                        count:
                            4
                    )
            else {
                return nil
            }

            return bytes.withUnsafeBytes {
                $0.loadUnaligned(
                    as:
                        UInt32.self
                )
                .littleEndian
            }
        }

        mutating func readUInt64()
            -> UInt64? {

            guard
                let bytes =
                    readBytes(
                        count:
                            8
                    )
            else {
                return nil
            }

            return bytes.withUnsafeBytes {
                $0.loadUnaligned(
                    as:
                        UInt64.self
                )
                .littleEndian
            }
        }

        mutating func readDouble()
            -> Double? {

            guard
                let bits =
                    readUInt64()
            else {
                return nil
            }

            return Double(
                bitPattern:
                    bits
            )
        }

        mutating func readUUID()
            -> UUID? {

            guard
                let bytes =
                    readBytes(
                        count:
                            16
                    )
            else {
                return nil
            }

            return UUID(
                uuid: (
                    bytes[0],
                    bytes[1],
                    bytes[2],
                    bytes[3],
                    bytes[4],
                    bytes[5],
                    bytes[6],
                    bytes[7],
                    bytes[8],
                    bytes[9],
                    bytes[10],
                    bytes[11],
                    bytes[12],
                    bytes[13],
                    bytes[14],
                    bytes[15]
                )
            )
        }

        mutating func readString()
            -> String? {

            guard
                let count =
                    readUInt32(),
                count <=
                    UInt32(
                        data.count - offset
                    ),
                let bytes =
                    readBytes(
                        count:
                            Int(count)
                    )
            else {
                return nil
            }

            return String(
                bytes:
                    bytes,
                encoding:
                    .utf8
            )
        }
    }
}

extension Notification.Name {
    static let toyakoLyricsImported = Notification.Name("Toyako.LyricsImported")
}
