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

    // MARK: - Scanning

    func reloadFiles() {
        scanTask?.cancel()
        isScanComplete = false

        let cachedTracks = tracks
        let fingerprints = cachedFingerprints
        let parserVersion = cachedParserVersion
        let checksums = cachedChecksums
        let savedPlayback = ToyakoUnifiedCache.loadPlaybackState()
            ?? ToyakoUnifiedCache.load()?.playbackState
        let playbackRecoveryTracks = (savedPlayback?.queue ?? [])
            + (savedPlayback?.originalQueue ?? [])
        if cachedTracks.isEmpty {
            statusMessage = "Scanning..."
        }

        scanTask = Task(priority: .utility) { [weak self] in
            // Let the cached library render first. The filesystem scan never
            // blocks the first SwiftUI frame.
            await Task.yield()

            let scan = await Self.runIncrementalScan(
                cachedTracks: cachedTracks,
                recoveryTracks: playbackRecoveryTracks,
                cachedFingerprints: fingerprints,
                cachedChecksums: checksums,
                cachedParserVersion: parserVersion
            )

            guard let self else { return }

            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard !Task.isCancelled else { return }

                let libraryChanged = scan.tracks != cachedTracks || scan.fingerprints != fingerprints

                if libraryChanged {
                    self.tracks = scan.tracks
                    self.cachedFingerprints = scan.fingerprints

                    // Keep playlists pointed at a moved file when its checksum
                    // matched a previously indexed track with the same identity.
                    let newURLByID = Dictionary(
                        scan.tracks.map { ($0.id, $0.url.standardizedFileURL) },
                        uniquingKeysWith: { _, newest in newest }
                    )
                    // Playback snapshots can retain the last known identity
                    // even if an earlier failed recovery already replaced the
                    // library's cached row with a new UUID at the moved path.
                    let recoverySourceTracks = cachedTracks + playbackRecoveryTracks

                    // A changed file at the same path must be re-hashed.
                    for path in scan.fingerprints.keys where fingerprints[path] != scan.fingerprints[path] {
                        self.cachedChecksums.removeValue(forKey: path)
                    }

                    // Move the checksum record after invalidation so it is
                    // retained at the recovered location for future moves.
                    var checksumMoves: [(oldPath: String, newPath: String)] = []
                    for oldTrack in recoverySourceTracks {
                        let oldPath = oldTrack.url.standardizedFileURL.path
                        guard let newURL = newURLByID[oldTrack.id] else { continue }
                        let newPath = newURL.standardizedFileURL.path
                        guard oldPath != newPath,
                              let record = self.cachedChecksums.removeValue(forKey: oldPath) else {
                            continue
                        }
                        self.cachedChecksums[newPath] = record
                        checksumMoves.append((oldPath, newPath))
                    }
                    if !checksumMoves.isEmpty {
                        ToyakoUnifiedCache.update { cache in
                            var values = cache.checksums ?? [:]
                            for move in checksumMoves {
                                if let record = values.removeValue(forKey: move.oldPath) {
                                    values[move.newPath] = record
                                }
                            }
                            cache.checksums = values
                        }
                    }

                    var playlistsChanged = false
                    for playlistIndex in self.playlists.indices {
                        let remapped = self.playlists[playlistIndex].trackURLs.map { oldURL in
                            guard let oldTrack = recoverySourceTracks.first(where: {
                                $0.url.standardizedFileURL == oldURL.standardizedFileURL
                            }), let newURL = newURLByID[oldTrack.id] else { return oldURL }
                            if newURL != oldURL.standardizedFileURL { playlistsChanged = true }
                            return newURL
                        }
                        self.playlists[playlistIndex].trackURLs = remapped
                    }
                    if playlistsChanged { self.savePlaylists() }

                    self.cachedParserVersion = 3
                    self.rebuildGroups()
                    self.statusMessage = "Indexed \(scan.tracks.count) tracks"
                    self.saveUnifiedCache()
                }
                self.scheduleMissingChecksums()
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

        let audioExtensions: Set<String> = [
            "mp3", "m4a", "mp4", "wav", "wave", "flac",
            "aac", "aiff", "aif", "alac", "caf", "opus"
        ]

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
                guard audioExtensions.contains(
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
            uniqueKeysWithValues: files.map {
                (
                    $0.url.standardizedFileURL.path,
                    $0.fingerprint
                )
            }
        )

        // Return immediately when the file set is unchanged. Don't re-hash
        // same-sized files for a stale recovery candidate on every app launch.
        let cacheNeedsMetadataRepair = cachedTracks.contains {
            $0.title.isEmpty || $0.duration <= 0
        }
        if currentFingerprints == cachedFingerprints,
           files.count == cachedTracks.count,
           !cachedTracks.isEmpty,
           !cacheNeedsMetadataRepair {
            return (cachedTracks, cachedFingerprints)
        }

        let cachedByPath = Dictionary(
            uniqueKeysWithValues: cachedTracks.map {
                (
                    $0.url.standardizedFileURL.path,
                    $0
                )
            }
        )

        var cachedTrackByCurrentPath = cachedByPath
        let currentPaths = Set(currentFingerprints.keys)
        var recoveryCandidatesByPath: [String: LocalTrack] = [:]
        for track in cachedTracks + recoveryTracks {
            recoveryCandidatesByPath[track.url.standardizedFileURL.path] = track
        }
        let checksumCandidates = recoveryCandidatesByPath.values.filter { track in
            let oldPath = track.url.standardizedFileURL.path
            return !currentPaths.contains(oldPath) && cachedChecksums[oldPath] != nil
        }
        // A checksum match is one-to-one: identical audio files must not all
        // inherit the same cached track identity.
        var candidatesBySize: [UInt64: [LocalTrack]] = [:]
        var legacyCandidatesByFilename: [String: [LocalTrack]] = [:]
        for candidate in checksumCandidates {
            let oldPath = candidate.url.standardizedFileURL.path
            let record = cachedChecksums[oldPath] ?? ""
            let components = record.split(separator: ":", maxSplits: 1)
            if components.count == 2, let storedSize = UInt64(components[0]) {
                candidatesBySize[storedSize, default: []].append(candidate)
            } else if let oldSize = cachedFingerprints[oldPath]?.size {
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
            let path = file.url.standardizedFileURL.path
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
                let oldPath = candidate.url.standardizedFileURL.path
                let record = cachedChecksums[oldPath] ?? ""
                let components = record.split(separator: ":", maxSplits: 1)
                let storedDigest = components.count == 2
                    ? String(components[1])
                    : record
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
                file.url.standardizedFileURL.path

            if let cached = cachedTrackByCurrentPath[path],
               !needsParserMigration,
               !cached.title.isEmpty,
               cached.duration > 0,
               cached.url.standardizedFileURL.path != path {

                // The checksum proves this is the same audio file at a new
                // location. Preserve its identity and metadata instead of
                // opening AVAsset and reparsing the entire file again.
                result.append(
                    LocalTrack(
                        id: cached.id,
                        url: file.url,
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
                      cachedFingerprints[path] == file.fingerprint,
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

    private func scheduleMissingChecksums() {
        let snapshot = tracks
        let known = cachedChecksums
        let fingerprints = cachedFingerprints
        let missing = snapshot.filter { known[$0.url.standardizedFileURL.path] == nil }

        checksumTask?.cancel()
        checksumTotalCount = snapshot.count
        checksumCompletedCount = snapshot.count - missing.count
        isChecksumComplete = !snapshot.isEmpty && missing.isEmpty
        isChecksumWorking = !missing.isEmpty

        guard !missing.isEmpty else { return }

        checksumTask = Task.detached(priority: .background) { [weak self] in
            var additions: [String: String] = [:]
            var completed = snapshot.count - missing.count

            for track in missing {
                if Task.isCancelled { return }
                let path = track.url.standardizedFileURL.path
                if let fingerprint = fingerprints[path],
                   let digest = await Self.sha256(of: track.url) {
                    additions[path] = "\(fingerprint.size):\(digest)"
                    completed += 1
                }

                let currentCompleted = completed
                await MainActor.run {
                    guard let self else { return }
                    self.checksumCompletedCount = currentCompleted
                }
            }

            guard !Task.isCancelled else { return }

            if !additions.isEmpty {
                ToyakoUnifiedCache.update { cache in
                    var values = cache.checksums ?? [:]
                    values.merge(additions) { _, new in new }
                    cache.checksums = values
                }
            }

            await MainActor.run {
                guard let self else { return }
                self.cachedChecksums.merge(additions) { _, new in new }
                self.isChecksumWorking = false
                self.isChecksumComplete = self.checksumCompletedCount == self.checksumTotalCount
            }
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

    func importExternalURLs(
        _ urls:
            [URL]
    ) {

        guard !urls.isEmpty
        else {
            return
        }

        statusMessage =
            "Importing..."

        Task {

            let importedCount =
                await performImport(
                    urls:
                        urls
                )

            self.reloadFiles()

            // Show newly imported lyrics for the song already playing.
            if urls.contains(where: { self.isLyricsFile($0) }) {
                NotificationCenter.default.post(name: .toyakoLyricsImported, object: nil)
            }

            if importedCount > 0 {

                self.statusMessage =
                    "Imported \(importedCount) "
                    + (
                        importedCount == 1
                        ? "file"
                        : "files"
                    )
            }
        }
    }

    nonisolated
    private func performImport(
        urls:
            [URL]
    ) async -> Int {

        let fileManager =
            FileManager.default

        guard let documents =
            fileManager.urls(
                for:
                    .documentDirectory,
                in:
                    .userDomainMask
            ).first
        else {
            return 0
        }

        let musicDirectory = documents.appendingPathComponent("Music", isDirectory: true)
        try? fileManager.createDirectory(at: musicDirectory, withIntermediateDirectories: true)

        var importedCount =
            0

        // Songs first, so lyrics picked in the same batch can find them.
        let orderedURLs =
            urls.filter { !isLyricsFile($0) }
            + urls.filter { isLyricsFile($0) }

        for sourceURL in orderedURLs {

            let accessing =
                sourceURL
                    .startAccessingSecurityScopedResource()

            defer {

                if accessing {

                    sourceURL
                        .stopAccessingSecurityScopedResource()
                }
            }

            if isLyricsFile(sourceURL) {
                if importLyrics(sourceURL, into: musicDirectory, fileManager: fileManager) {
                    importedCount += 1
                }
                continue
            }

            do {

                let destination =
                    uniqueDestinationURL(
                        for:
                            sourceURL,
                        in:
                            musicDirectory,
                        fileManager:
                            fileManager
                    )

                try fileManager.copyItem(
                    at:
                        sourceURL,
                    to:
                        destination
                )

                importedCount += 1

            } catch {

                // Try a second path for providers that
                // return a temporary URL.
                do {

                    let data =
                        try Data(
                            contentsOf:
                                sourceURL
                        )

                    let destination =
                        uniqueDestinationURL(
                            for:
                                sourceURL,
                            in:
                                musicDirectory,
                            fileManager:
                                fileManager
                        )

                    try data.write(
                        to:
                            destination,
                        options:
                            .atomic
                    )

                    importedCount += 1

                } catch {
                    continue
                }
            }
        }

        return importedCount
    }

    nonisolated
    private func isLyricsFile(_ url: URL) -> Bool {
        ["lrc", "ttml", "yaml", "yml"].contains(url.pathExtension.lowercased())
    }

    /// Lyrics are matched to a song by file name, so they go next to the
    /// song (even in a subfolder) and replace older lyrics instead of being
    /// renamed to "Song 2.lrc".
    nonisolated
    private func importLyrics(
        _ source: URL,
        into musicDirectory: URL,
        fileManager: FileManager
    ) -> Bool {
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
                guard OggOpus.isOpus(url) || UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true,
                      songName.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                else { continue }

                destination = url.deletingPathExtension()
                break
            }
        }

        destination.appendPathExtension(suffix)

        do {
            let data = try Data(contentsOf: source)
            try data.write(to: destination, options: .atomic)
            return true
        } catch {
            return false
        }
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

        // Compare normalized paths: equivalent file URLs may have
        // different representations, and raw URL equality can append a song twice.
        var existingPaths = Set(
            playlists[index].trackURLs.map { $0.standardizedFileURL.path }
        )

        for url in trackURLs {
            let normalizedURL = url.standardizedFileURL
            guard existingPaths.insert(normalizedURL.path).inserted else { continue }
            playlists[index].trackURLs.append(normalizedURL)
        }

        savePlaylists()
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
            trackURLs.map { ($0.standardizedFileURL.path, $0.standardizedFileURL) },
            uniquingKeysWith: { first, _ in first }
        )
        let selectedPaths = Set(selectedByPath.keys)
        var result: [URL] = []
        var includedPaths = Set<String>()

        for url in playlists[index].trackURLs {
            let normalizedURL = url.standardizedFileURL
            guard selectedPaths.contains(normalizedURL.path),
                  includedPaths.insert(normalizedURL.path).inserted else {
                continue
            }
            result.append(normalizedURL)
        }

        for track in tracks {
            let normalizedURL = track.url.standardizedFileURL
            guard selectedPaths.contains(normalizedURL.path),
                  includedPaths.insert(normalizedURL.path).inserted else {
                continue
            }
            result.append(normalizedURL)
        }

        for path in selectedByPath.keys.sorted() {
            guard includedPaths.insert(path).inserted,
                  let url = selectedByPath[path] else {
                continue
            }
            result.append(url)
        }

        playlists[index].trackURLs = result
        savePlaylists()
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

        playlists[index]
            .trackURLs
            .removeAll {
                $0 == trackURL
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
