import AVFoundation
import MediaPlayer
import Combine
import UIKit

// MARK: - Playback Clock

/// Publishes only the fast, continuously-changing playback position
/// (currentTime / playbackProgress), updated ~4x/sec while a track plays.
///
/// This is deliberately its own ObservableObject, separate from
/// AudioEngineManager. Any view holding `@EnvironmentObject var audioManager`
/// re-renders on EVERY @Published change on that object, even if the view
/// never reads currentTime/playbackProgress. Because dozens of views
/// (including the Home screen) hold a reference to AudioEngineManager just
/// to read currentTrack/isPlaying, keeping the position ticker on the same
/// object was invalidating and rebuilding those screens 4 times a second
/// during playback — the cause of the "unstable" Home screen. Only the
/// scrubber/progress UI (MiniPlayerView, NowPlayingView) observes this
/// clock, so everything else stays quiet while a song plays.
final class PlaybackClock: ObservableObject {
    @Published var currentTime: TimeInterval = 0.0
    @Published var playbackProgress: Double = 0.0
}

// MARK: - Lyrics Sources

struct LyricsSource: Identifiable, Equatable {
    let id: String
    let displayName: String
    let format: String
    let lyrics: [LyricLine]
}

// MARK: - Audio Engine Manager

class AudioEngineManager: ObservableObject {

    private var player: AVQueuePlayer = AVQueuePlayer()
    private var opusPlayer: OpusStreamPlayer?

    private var timeObserverToken:
        Any?

    // Invalidates callbacks already queued by AVPlayer when the item/observer changes.
    private var timeObserverGeneration: UInt = 0

    // Prevents a queued pre-seek callback from overwriting the requested position.
    private var pendingSeekTarget: TimeInterval?
    private var pendingSeekTrackID: UUID?

    private var endObserverToken:
        Any?

    private var interruptionObserverToken: NSObjectProtocol?
    private var appBackgroundObserverToken: NSObjectProtocol?
    private var appForegroundObserverToken: NSObjectProtocol?
    private var remoteCommandTargets: [(command: MPRemoteCommand, token: Any)] = []
    private var routeChangeObserverToken: NSObjectProtocol?
    private var lyricsImportObserverToken: NSObjectProtocol?
    private var wasPlayingBeforeInterruption = false

    private var lastPersistedTime:
        TimeInterval = -100

    private var didAttemptRestore =
        false



    // MARK: Published State


    @Published var currentTrack:
        LocalTrack?

    @Published var isPlaying:
        Bool = false

    /// App playback volume used by the compact Now Playing volume slider.
    /// This is AVPlayer volume, not the device's system volume.
    @Published private(set) var volume: Float = 1.0

    func setVolume(_ value: Float) {
        let clamped = min(1.0, max(0.0, value))
        volume = clamped
        player.volume = clamped
        opusPlayer?.setVolume(clamped)
    }

    /// Fast-ticking playback position, kept off this object on purpose.
    /// See PlaybackClock above. Read/write it exactly like before
    /// (`currentTime = ...`) — these are passthroughs, not new call sites.
    let clock = PlaybackClock()

    var currentTime: TimeInterval {
        get { clock.currentTime }
        set { clock.currentTime = newValue }
    }

    var playbackProgress: Double {
        get { clock.playbackProgress }
        set { clock.playbackProgress = newValue }
    }

    @Published var currentLyrics:
        [LyricLine] = []

    /// All valid lyric files found for the current track. TTML and LRC are
    /// kept as separate sources so the user can switch between them without
    /// changing the audio track.
    @Published private(set) var lyricsSources: [LyricsSource] = []

    @Published private(set) var selectedLyricsSourceID: String?

    @Published var queue:
        [LocalTrack] = []

    @Published var originalQueue:
        [LocalTrack] = []

    /// True only after the current item reached its end naturally. A paused
    /// track near time zero must resume in place, not be treated as completed.
    private var didFinishCurrentTrack = false

    @Published var queueIndex:
        Int = 0

    /// When a track is played directly from Home/Recently Played, remember
    /// where playback was in the queue so Next/Previous can return to it
    /// without modifying the queue.
    private var suspendedQueueTrackID: LocalTrack.ID?

    @Published var isShuffle:
        Bool = false

    @Published var repeatMode:
        RepeatMode = .off

    /// Small local history used by the Home screen. Artwork is intentionally
    /// not persisted, so loading it adds essentially no startup cost.
    @Published private(set) var recentlyPlayed:
        [LocalTrack] = []


    // MARK: Initialization

    init() {
        ToyakoPreferences.registerDefaults()
        loadRecentlyPlayed()
        setupRemoteControls()
        setupInterruptionHandling()
        setupRouteChangeHandling()
        setupLyricsImportHandling()
        setupApplicationLifecycleHandling()
    }


    // MARK: Player Item

    private func makePlayerItem(
        url: URL
    ) -> AVPlayerItem {

        // MP3 only estimates where a time is unless AVFoundation is asked
        // for precise timing, which puts lyrics out of sync.
        let needsPreciseTiming =
            url.pathExtension.lowercased() == "mp3"

        let asset =
            AVURLAsset(
                url: OggOpus.playableURL(for: url),
                options: [
                    AVURLAssetPreferPreciseDurationAndTimingKey:
                        needsPreciseTiming
                ]
            )

        let item =
            AVPlayerItem(
                asset: asset
            )


        return item
    }

    // MARK: - Opus Helpers

    private var isCurrentTrackOpus: Bool {
        opusPlayer != nil
    }

    private func startOpusStream(
        for track: LocalTrack,
        at position: TimeInterval,
        autoplay: Bool,
        errorContext: String
    ) {
        player.pause()
        player.replaceCurrentItem(with: nil)
        opusPlayer?.stop()

        let stream = OpusStreamPlayer()
        opusPlayer = stream
        let trackID = track.id
        let duration = track.duration

        stream.onProgress = { [weak self] seconds in
            guard let self, self.currentTrack?.id == trackID else { return }
            self.currentTime = seconds
            self.playbackProgress = duration > 0 ? min(1, seconds / duration) : 0
            self.updatePlaybackState()
            self.savePlaybackState()
        }
        stream.onFinish = { [weak self] in
            guard let self, self.currentTrack?.id == trackID else { return }
            self.handleTrackEnded()
        }
        stream.onFailure = { [weak self] message in
            guard let self, self.currentTrack?.id == trackID else { return }
            if autoplay {
                self.isPlaying = false
            }
            NSLog("Toyako Opus %@ error: %@", errorContext, message)
        }
        stream.start(url: track.url, at: position, volume: volume, autoplay: autoplay)
    }

    private func stopOpusStream() {
        opusPlayer?.stop()
        opusPlayer = nil
    }



    // MARK: - Recently Played

    private let recentlyPlayedKey = "Toyako.RecentlyPlayed.v1"
    private let recentlyPlayedLimit = 12
    private var recentlyPlayedChecksums: [String: String] = [:]
    private let recentlyPlayedPersistenceQueue = DispatchQueue(label: "Toyako.RecentlyPlayedPersistence", qos: .utility)
    // Keeps the on-screen Play/Pause button's audio calls in order, off the
    // main thread.
    private let audioControlQueue = DispatchQueue(label: "Toyako.AudioControl", qos: .userInteractive)

    private let playbackPersistenceQueue = DispatchQueue(label: "Toyako.PlaybackPersistence", qos: .utility)

    private func loadRecentlyPlayed() {
        let cache = ToyakoUnifiedCache.load()
        if let cache, !cache.recentlyPlayed.isEmpty {
            recentlyPlayed = cache.recentlyPlayed
            recentlyPlayedChecksums = cache.recentlyPlayedChecksums ?? [:]
            return
        }

        // Legacy UserDefaults migration. The next write is folded into the
        // single ToyakoCache.bin file.
        if let data = UserDefaults.standard.data(forKey: recentlyPlayedKey),
           let decoded = try? JSONDecoder().decode([LocalTrack].self, from: data) {
            recentlyPlayed = decoded
            saveRecentlyPlayedCache()
            UserDefaults.standard.removeObject(forKey: recentlyPlayedKey)
        } else if let cache {
            recentlyPlayed = cache.recentlyPlayed
            recentlyPlayedChecksums = cache.recentlyPlayedChecksums ?? [:]
        }
    }

    private func saveRecentlyPlayedCache(backfillKey: String? = nil) {
        let value = recentlyPlayed
        let liveKeys = Set(value.map { LocalLibrary.canonicalPath($0.url) })
        var checksums = recentlyPlayedChecksums
        recentlyPlayedPersistenceQueue.async { [weak self] in
            var backfilledRecord: String?
            ToyakoUnifiedCache.update { cache in
                if let existing = cache.recentlyPlayedChecksums {
                    for (path, record) in existing {
                        let canonical = LocalLibrary.canonicalPath(path)
                        if liveKeys.contains(canonical),
                           checksums[canonical] == nil,
                           checksums[path] == nil {
                            checksums[canonical] = record
                        }
                    }
                }
                if let backfillKey,
                   checksums[backfillKey] == nil,
                   let stored = cache.checksums,
                   let record = LocalLibrary.checksumRecord(forPath: backfillKey, in: stored) {
                    checksums[backfillKey] = record
                    backfilledRecord = record
                }
                cache.recentlyPlayed = value
                cache.recentlyPlayedChecksums = checksums.isEmpty ? nil : checksums
            }
            if let backfillKey, let record = backfilledRecord {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let isStillLive = self.recentlyPlayed.contains {
                        LocalLibrary.canonicalPath($0.url) == backfillKey
                    }
                    if isStillLive && self.recentlyPlayedChecksums[backfillKey] == nil {
                        self.recentlyPlayedChecksums[backfillKey] = record
                    }
                }
            }
        }
    }

    private func recordRecentlyPlayed(_ track: LocalTrack) {
        let key = LocalLibrary.canonicalPath(track.url)
        recentlyPlayed.removeAll {
            $0.id == track.id || LocalLibrary.canonicalPath($0.url) == key
        }

        recentlyPlayed.insert(track, at: 0)

        if recentlyPlayed.count > recentlyPlayedLimit {
            recentlyPlayed.removeLast(recentlyPlayed.count - recentlyPlayedLimit)
        }

        let liveKeys = Set(recentlyPlayed.map { LocalLibrary.canonicalPath($0.url) })
        recentlyPlayedChecksums = recentlyPlayedChecksums.filter {
            liveKeys.contains(LocalLibrary.canonicalPath($0.key))
        }

        saveRecentlyPlayedCache(backfillKey: key)
    }

    // MARK: - Persistent Playback / Resume

    func savePlaybackState(
        force: Bool = false
    ) {

        guard currentTrack != nil else {
            return
        }

        if !force &&
            abs(currentTime - lastPersistedTime) < 2.0 {
            return
        }

        lastPersistedTime = currentTime

        let state = ToyakoPlaybackState(
            queue: queue,
            originalQueue: originalQueue,
            queueIndex: queueIndex,
            currentTrackID: currentTrack?.id,
            position: currentTime,
            isPlaying: isPlaying,
            isShuffle: isShuffle,
            repeatMode: repeatMode
        )

        // Serialize snapshots so an older background write cannot finish
        // after a newer playback position/queue and roll it back.
        playbackPersistenceQueue.async {
            ToyakoUnifiedCache.savePlaybackState(state)
        }
    }


    /// Replaces cached queue/current-track metadata with
    /// the latest library objects.
    func synchronizeLibrary(
        _ libraryTracks: [LocalTrack],
        checksums: [String: String] = [:],
        fingerprints: [String: ToyakoFileFingerprint] = [:]
    ) {

        guard
            !libraryTracks.isEmpty
        else {
            return
        }

        let trackIndex = LocalLibrary.TrackIndex(
            tracks: libraryTracks,
            checksums: checksums,
            fingerprints: fingerprints
        )
        let historyChecksumIndex = LocalLibrary.ChecksumIndex(recentlyPlayedChecksums)
        func resolve(
            _ track: LocalTrack
        ) -> LocalTrack? {
            let key = LocalLibrary.canonicalPath(track.url)
            let stored = historyChecksumIndex.record(forPath: key)
                ?? trackIndex.checksumIndex.record(forPath: key)
            return trackIndex.resolve(track, storedChecksum: stored)
        }

        var playbackChanged = false

        if let current = currentTrack,
           let refreshed =
                resolve(current) {

            let fileLocationChanged =
                LocalLibrary.canonicalPath(current.url) != LocalLibrary.canonicalPath(refreshed.url)

            let trackChanged =
                fileLocationChanged
                ||
                current.id != refreshed.id
                ||
                current.title !=
                    refreshed.title
                ||
                current.artist !=
                    refreshed.artist
                ||
                current.album !=
                    refreshed.album
                ||
                current.duration !=
                    refreshed.duration
                ||
                current.artworkData !=
                    refreshed.artworkData

            if trackChanged {
                playbackChanged = true

                let resumePosition = currentTime
                let shouldResumePlayback = isPlaying

                currentTrack =
                    refreshed

                loadLyrics(
                    for:
                        refreshed
                )

                updateNowPlaying(
                    track:
                        refreshed
                )

                if fileLocationChanged {
                    // The old AVPlayerItem still points at the vanished path.
                    // Replace it with the recovered URL while retaining the
                    // exact playback position and paused/playing state.
                    detachTimeObserver()
                    detachEndObserver()

                    let safePosition = max(0, min(resumePosition, refreshed.duration))
                    if OggOpus.isOpus(refreshed.url) {
                        startOpusStream(
                            for: refreshed,
                            at: safePosition,
                            autoplay: shouldResumePlayback,
                            errorContext: "recovery"
                        )
                        currentTime = safePosition
                        playbackProgress = refreshed.duration > 0 ? safePosition / refreshed.duration : 0
                        isPlaying = shouldResumePlayback
                        updateNowPlaying(track: refreshed)
                    } else {
                    stopOpusStream()
                    let item = makePlayerItem(url: refreshed.url)
                    player.replaceCurrentItem(with: item)
                    player.volume = volume

                    currentTime = safePosition
                    playbackProgress = refreshed.duration > 0
                        ? safePosition / refreshed.duration
                        : 0

                    player.seek(
                        to: CMTime(seconds: safePosition, preferredTimescale: 600)
                    ) { [weak self] _ in
                        guard let self else { return }
                        if shouldResumePlayback {
                            self.player.play()
                        } else {
                            self.player.pause()
                        }
                    }

                    isPlaying = shouldResumePlayback
                    attachTimeObserver(duration: refreshed.duration)
                    endObserverToken = NotificationCenter.default.addObserver(
                        forName: .AVPlayerItemDidPlayToEndTime,
                        object: item,
                        queue: .main
                    ) { [weak self] _ in
                        self?.handleTrackEnded()
                    }
                    }
                }
            }
        }


        let refreshedQueue =
            queue.compactMap(resolve)

        let refreshedOriginal =
            originalQueue.compactMap(resolve)


        if !refreshedQueue.isEmpty {

            if refreshedQueue != queue {
                playbackChanged = true
            }
            queue =
                refreshedQueue

            let previousIndex = queueIndex
            if let currentID =
                currentTrack?.id,

               let currentIndex =
                queue.firstIndex(
                    where:
                        {
                            $0.id ==
                                currentID
                        }
                ) {

                queueIndex =
                    currentIndex

            } else if let currentURL = currentTrack?.url,
                      let currentIndex = queue.firstIndex(where: {
                          LocalLibrary.canonicalPath($0.url) == LocalLibrary.canonicalPath(currentURL)
                      }) {

                queueIndex =
                    currentIndex
            }
            if queueIndex != previousIndex {
                playbackChanged = true
            }
        }


        if !refreshedOriginal.isEmpty {

            if refreshedOriginal != originalQueue {
                playbackChanged = true
            }
            originalQueue =
                refreshedOriginal
        }

        // A temporary/incomplete filesystem scan must not erase play history.
        // Keep unresolved entries in the cache and resolve them again whenever
        // a scan or background checksum batch finishes.
        var historyChecksumsChanged = false
        var updatedHistoryChecksums = recentlyPlayedChecksums
        let refreshedHistory = recentlyPlayed.map { entry -> LocalTrack in
            guard let resolved = resolve(entry) else { return entry }
            let oldKey = LocalLibrary.canonicalPath(entry.url)
            let newKey = LocalLibrary.canonicalPath(resolved.url)
            if let record = historyChecksumIndex.record(forPath: oldKey)
                ?? trackIndex.checksumIndex.record(forPath: newKey) {
                if updatedHistoryChecksums[newKey] != record {
                    updatedHistoryChecksums[newKey] = record
                    historyChecksumsChanged = true
                }
                if oldKey != newKey, updatedHistoryChecksums.removeValue(forKey: oldKey) != nil {
                    historyChecksumsChanged = true
                }
            }
            return resolved
        }
        if refreshedHistory != recentlyPlayed || historyChecksumsChanged {
            recentlyPlayed = refreshedHistory
            recentlyPlayedChecksums = updatedHistoryChecksums
            saveRecentlyPlayedCache()
        }

        if currentTrack != nil && playbackChanged {

            savePlaybackState(
                force:
                    true
            )
        }
    }


    func restoreIfPossible(
        from libraryTracks:
            [LocalTrack],
        checksums: [String: String] = [:],
        fingerprints: [String: ToyakoFileFingerprint] = [:]
    ) {

        guard
            !didAttemptRestore,
            !libraryTracks.isEmpty
        else {
            return
        }

        let state: ToyakoPlaybackState? = {
            if let state = ToyakoUnifiedCache.loadPlaybackState() {
                return state
            }

            if let cache = ToyakoUnifiedCache.load(),
               let state = cache.playbackState {
                ToyakoUnifiedCache.savePlaybackState(state)
                return state
            }

            // One-time migration from the previous UserDefaults JSON cache.
            if let data = UserDefaults.standard.data(forKey: "Toyako.PlaybackState.v2"),
               let legacy = try? JSONDecoder().decode(ToyakoPlaybackState.self, from: data) {
                ToyakoUnifiedCache.update { cache in
                    cache.playbackState = legacy
                }
                UserDefaults.standard.removeObject(forKey: "Toyako.PlaybackState.v2")
                return legacy
            }
            return nil
        }()

        guard let state, let savedCurrentID = state.currentTrackID else {
            return
        }


        let trackIndex = LocalLibrary.TrackIndex(
            tracks: libraryTracks,
            checksums: checksums,
            fingerprints: fingerprints
        )
        let historyChecksumIndex = LocalLibrary.ChecksumIndex(recentlyPlayedChecksums)
        func resolve(
            _ saved: LocalTrack
        ) -> LocalTrack? {
            let key = LocalLibrary.canonicalPath(saved.url)
            let stored = historyChecksumIndex.record(forPath: key)
                ?? trackIndex.checksumIndex.record(forPath: key)
            return trackIndex.resolve(saved, storedChecksum: stored)
        }


        let restoredQueue =
            state.queue.compactMap(resolve)

        let restoredOriginal =
            state.originalQueue.compactMap(resolve)


        let current: LocalTrack?
        if let libraryCurrent = libraryTracks.first(where: { $0.id == savedCurrentID }) {
            current = libraryCurrent
        } else if let savedCurrent = (state.queue + state.originalQueue).first(where: { $0.id == savedCurrentID }),
                  let resolvedCurrent = resolve(savedCurrent) {
            current = resolvedCurrent
        } else {
            current = restoredQueue.first(where: { $0.id == savedCurrentID })
        }


        guard let current else {
            return
        }


        // The library can be populated asynchronously. Do not mark restore as
        // completed until the saved state has actually been decoded and its
        // current track has been resolved. Otherwise an early call made while
        // the library is empty prevents the real restore on the next update.
        didAttemptRestore =
            true


        originalQueue =
            restoredOriginal.isEmpty
            ? [current]
            : restoredOriginal

        queue =
            restoredQueue.isEmpty
            ? [current]
            : restoredQueue


        if !queue.contains(
            where:
                {
                    $0.id ==
                        current.id
                }
        ) {

            queue.insert(
                current,
                at:
                    0
            )
        }


        queueIndex =
            queue.firstIndex(
                where:
                    {
                        $0.id ==
                            current.id
                    }
            )
            ??
            min(
                max(
                    state.queueIndex,
                    0
                ),
                max(
                    queue.count - 1,
                    0
                )
            )


        isShuffle =
            state.isShuffle

        repeatMode =
            state.repeatMode

        currentTrack =
            current

        pendingSeekTarget = nil
        pendingSeekTrackID = nil

        loadLyrics(
            for:
                current
        )

        detachTimeObserver()
        detachEndObserver()



        if OggOpus.isOpus(current.url) {
            let restored = max(0, min(state.position, current.duration))
            startOpusStream(for: current, at: restored, autoplay: false, errorContext: "restore")
            currentTime = restored
            playbackProgress = current.duration > 0 ? restored / current.duration : 0
            isPlaying = false
            updateNowPlaying(track: current)
            savePlaybackState(force: true)
            return
        }

        stopOpusStream()
        let item = makePlayerItem(url: current.url)
        player.replaceCurrentItem(with: item)
        player.volume = volume


        let restoredPosition =
            max(
                0,
                min(
                    state.position,
                    current.duration
                )
            )


        player.seek(
            to:
                CMTime(
                    seconds:
                        restoredPosition,
                    preferredTimescale:
                        600
                )
        )

        currentTime =
            restoredPosition

        playbackProgress =
            current.duration > 0
            ? currentTime /
                current.duration
            : 0


        isPlaying =
            false

        player.pause()

        updateNowPlaying(
            track:
                current
        )

        attachTimeObserver(
            duration:
                current.duration
        )


        endObserverToken =
            NotificationCenter.default.addObserver(
                forName:
                    .AVPlayerItemDidPlayToEndTime,

                object:
                    item,

                queue:
                    .main

            ) { [weak self] _ in

                self?.handleTrackEnded()
            }


        savePlaybackState(
            force:
                true
        )
    }


    // MARK: - Queue

    func enqueue(
        _ tracks: [LocalTrack]
    ) {

        guard
            !tracks.isEmpty
        else {
            return
        }


        if queue.isEmpty {

            originalQueue =
                tracks

            queue =
                tracks

            queueIndex =
                0

            play(
                track:
                    tracks[0]
            )

            savePlaybackState(
                force:
                    true
            )

            return
        }


        let existingIDs =
            Set(
                queue.map(\.id)
            )

        let additions =
            tracks.filter {
                !existingIDs.contains(
                    $0.id
                )
            }

        queue.append(
            contentsOf:
                additions
        )

        originalQueue =
            queue

        savePlaybackState(
            force:
                true
        )
    }


    func playNext(
        _ track: LocalTrack
    ) {

        guard
            !queue.isEmpty
        else {

            enqueue(
                [track]
            )

            return
        }


        if queue.contains(
            where:
                {
                    $0.id ==
                        track.id
                }
        ) {
            return
        }


        let insertionIndex =
            min(
                queueIndex + 1,
                queue.count
            )

        queue.insert(
            track,
            at:
                insertionIndex
        )

        originalQueue =
            queue

        savePlaybackState(
            force:
                true
        )
    }


    func removeFromQueue(
        at offsets: IndexSet
    ) {

        let currentID =
            currentTrack?.id

        let removedCurrent =
            offsets.contains(
                queueIndex
            )

        queue.remove(
            atOffsets:
                offsets
        )


        guard
            !queue.isEmpty
        else {

            if let current =
                currentTrack {

                queue =
                    [current]

                queueIndex =
                    0

            } else {

                queueIndex =
                    0
            }

            originalQueue =
                queue

            savePlaybackState(
                force:
                    true
            )

            return
        }


        if removedCurrent,
           let currentID,
           let newIndex =
                queue.firstIndex(
                    where:
                        {
                            $0.id ==
                                currentID
                        }
                ) {

            queueIndex =
                newIndex

        } else {

            let removedBeforeCurrent =
                offsets.filter {
                    $0 < queueIndex
                }.count

            queueIndex =
                max(
                    0,
                    min(
                        queueIndex -
                            removedBeforeCurrent,
                        queue.count - 1
                    )
                )
        }


        originalQueue =
            queue

        savePlaybackState(
            force:
                true
        )
    }


    func moveQueue(
        from source: IndexSet,
        to destination: Int
    ) {

        guard
            !source.isEmpty
        else {
            return
        }

        let currentID =
            currentTrack?.id

        queue.move(
            fromOffsets:
                source,

            toOffset:
                destination
        )

        queueIndex =
            currentID.flatMap {
                id in

                queue.firstIndex {
                    $0.id == id
                }

            }
            ??
            0

        originalQueue =
            queue

        savePlaybackState(
            force:
                true
        )
    }


    func clearQueue() {

        guard
            let current =
                currentTrack
        else {

            queue.removeAll()

            originalQueue.removeAll()

            queueIndex =
                0

            savePlaybackState(
                force:
                    true
            )

            return
        }


        queue =
            [current]

        originalQueue =
            [current]

        queueIndex =
            0

        savePlaybackState(
            force:
                true
        )
    }


    func playQueuedTrack(
        at index: Int
    ) {

        guard
            queue.indices.contains(index)
        else {
            return
        }

        queueIndex =
            index

        play(
            track:
                queue[index]
        )
    }


    /// Play a track immediately without changing the queue or queue index.
    ///
    /// The first standalone play remembers the queue track that was active.
    /// Next/Previous can then resume from that queue position.
    func playStandalonePreservingQueue(_ track: LocalTrack) {
        guard !queue.isEmpty else {
            play(track: track)
            return
        }

        if suspendedQueueTrackID == nil,
           queue.indices.contains(queueIndex) {
            suspendedQueueTrackID = queue[queueIndex].id
        }

        play(track: track)
        savePlaybackState(force: true)
    }

    private func resumeQueueAfterStandalonePlay(direction: Int) -> Bool {
        guard let savedID = suspendedQueueTrackID else {
            return false
        }

        suspendedQueueTrackID = nil

        guard let savedIndex = queue.firstIndex(where: { $0.id == savedID }) else {
            // The queue may have been deliberately changed while the
            // standalone track was playing. In that case, normal navigation
            // should apply to the current queue.
            return false
        }

        let targetIndex = savedIndex + direction

        if queue.indices.contains(targetIndex) {
            queueIndex = targetIndex
            play(track: queue[targetIndex])
        } else if repeatMode == .all && !queue.isEmpty {
            queueIndex = direction > 0 ? 0 : queue.count - 1
            play(track: queue[queueIndex])
        } else {
            // No queue item in that direction: return to the saved queue
            // track rather than mutating the queue.
            queueIndex = savedIndex
            play(track: queue[savedIndex])
        }

        savePlaybackState(force: true)
        return true
    }

    func startQueue(
        tracks: [LocalTrack],
        startIndex: Int
    ) {

        guard
            !tracks.isEmpty,
            tracks.indices.contains(
                startIndex
            )
        else {
            return
        }


        originalQueue =
            tracks


        if isShuffle {

            var shuffled =
                tracks

            let selected =
                shuffled.remove(
                    at:
                        startIndex
                )

            shuffled.shuffle()

            queue =
                [selected] +
                shuffled

            queueIndex =
                0

        } else {

            queue =
                tracks

            queueIndex =
                startIndex
        }


        play(
            track:
                queue[queueIndex]
        )
    }


    // MARK: - Play

    func play(
        track:
            LocalTrack
    ) {

        // Keep the .playback session active when playback is started from a
        // queue, remote command, or after returning from the background.
        guard activateAudioSessionForPlayback() else { return }

        currentTrack =
            track
        didFinishCurrentTrack = false

        recordRecentlyPlayed(track)

        pendingSeekTarget = nil
        pendingSeekTrackID = nil

        currentTime =
            0

        playbackProgress =
            0


        loadLyrics(
            for:
                track
        )

        detachTimeObserver()
        detachEndObserver()



        if OggOpus.isOpus(track.url) {
            startOpusStream(for: track, at: 0, autoplay: true, errorContext: "playback")
            finalizeOpusPlay(track: track)
            return
        }

        stopOpusStream()
        let playerItem = makePlayerItem(url: track.url)
        player.volume = volume
        player.removeAllItems()
        player.replaceCurrentItem(with: playerItem)
        player.play()
        finalizePlay(track: track, playerItem: playerItem)
    }


    // MARK: - Finalize Playback

    private func finalizePlay(
        track:
            LocalTrack,

        playerItem:
            AVPlayerItem
    ) {

        isPlaying =
            true

        currentTime =
            0

        playbackProgress =
            0


        updateNowPlaying(
            track:
                track
        )


        attachTimeObserver(
            duration:
                track.duration
        )


        savePlaybackState(
            force:
                true
        )


        endObserverToken =
            NotificationCenter.default.addObserver(
                forName:
                    .AVPlayerItemDidPlayToEndTime,

                object:
                    playerItem,

                queue:
                    .main

            ) { [weak self] _ in

                self?.handleTrackEnded()
            }
    }


    private func finalizeOpusPlay(track: LocalTrack) {
        isPlaying = true
        currentTime = 0
        playbackProgress = 0
        updateNowPlaying(track: track)
        savePlaybackState(force: true)
    }

    // MARK: - Track Ended

    private func handleTrackEnded() {
        switch repeatMode {
        case .one:
            play(track: queue.indices.contains(queueIndex) ? queue[queueIndex] : currentTrack ?? queue.first!)

        case .all:
            forward()

        case .off:
            if queueIndex + 1 < queue.count {
                forward()
            } else {
                if isCurrentTrackOpus { opusPlayer?.pause() } else { player.pause() }
                isPlaying = false
                didFinishCurrentTrack = true
                currentTime = 0
                playbackProgress = 0
                updatePlaybackState()
            }
        }
    }


    // MARK: - Shuffle

    func toggleShuffle() {

        isShuffle.toggle()


        guard
            let current =
                currentTrack
        else {
            return
        }


        if isShuffle {

            var pool =
                originalQueue.filter {
                    $0.id != current.id
                }

            pool.shuffle()

            queue =
                [current] +
                pool

            queueIndex =
                0

        } else {

            queue =
                originalQueue

            queueIndex =
                queue.firstIndex {
                    $0.id ==
                        current.id
                }
                ??
                0
        }


        savePlaybackState(
            force:
                true
        )
    }


    // MARK: - Repeat

    func toggleRepeat() {

        switch repeatMode {

        case .off:

            repeatMode =
                .all

        case .all:

            repeatMode =
                .one

        case .one:

            repeatMode =
                .off
        }


        savePlaybackState(
            force:
                true
        )
    }


    // MARK: - Play / Pause

    func togglePlayPause() {
        // Restart only after the final item has actually ended. Do not infer
        // completion from currentTime: pausing near the start is still a pause.
        if !isPlaying, didFinishCurrentTrack {
            if !queue.isEmpty {
                if queueIndex >= queue.count - 1 {
                    queueIndex = 0
                }
                play(track: queue[queueIndex])
            } else if let currentTrack {
                play(track: currentTrack)
            }
            savePlaybackState(force: true)
            return
        }

        guard currentTrack != nil else {
            return
        }

        guard isPlaying else {
            resumePlayback()
            return
        }

        if isCurrentTrackOpus { opusPlayer?.pause() } else { player.pause() }
        isPlaying = false
        updatePlaybackState()
        savePlaybackState(force: true)
    }


    /// Used by the on-screen buttons only. Starting the audio session and the
    /// player can block for a moment, which froze the artwork animation, so
    /// the UI changes first and the audio work runs off the main thread.
    /// Headphone, lock screen and remote controls keep using the calls above.
    func togglePlayPauseFromUI() {
        // Restarting a finished track goes through the full play path.
        guard currentTrack != nil, !(didFinishCurrentTrack && !isPlaying) else {
            togglePlayPause()
            return
        }

        let shouldPlay = !isPlaying
        isPlaying = shouldPlay

        let player = self.player
        let opus = self.opusPlayer
        let isOpus = opus != nil
        audioControlQueue.async { [weak self] in
            if shouldPlay {
                let session = AVAudioSession.sharedInstance()
                do {
                    if session.category != .playback {
                        try session.setCategory(.playback, mode: .default, options: [])
                    }
                    try session.setActive(true)
                } catch {
                    print("Unable to activate the playback session: \(error)")
                    DispatchQueue.main.async { self?.isPlaying = false }
                    return
                }
                if isOpus { opus?.resume() } else { player.playImmediately(atRate: 1.0) }
            } else {
                if isOpus { opus?.pause() } else { player.pause() }
            }

            DispatchQueue.main.async {
                self?.updatePlaybackState()
                self?.savePlaybackState(force: true)
            }
        }
    }


    // MARK: - Next

    func forward() {

        if resumeQueueAfterStandalonePlay(direction: 1) {
            return
        }

        if queueIndex + 1 <
            queue.count {

            queueIndex +=
                1

            play(
                track:
                    queue[queueIndex]
            )

        } else if repeatMode ==
                    .all &&
                    !queue.isEmpty {

            queueIndex =
                0

            play(
                track:
                    queue[queueIndex]
            )
        }
    }


    // MARK: - Previous

    func backward() {

        if currentTime > 3.0 {

            seek(
                to:
                    0.0
            )

        } else if resumeQueueAfterStandalonePlay(direction: -1) {
            return

        } else if queueIndex > 0 {

            queueIndex -=
                1

            play(
                track:
                    queue[queueIndex]
            )

        } else if repeatMode ==
                    .all &&
                    !queue.isEmpty {

            queueIndex =
                queue.count - 1

            play(
                track:
                    queue[queueIndex]
            )

        } else {

            seek(
                to:
                    0.0
            )
        }
    }


    // MARK: - Seeking

    func seek(
        to time:
            TimeInterval
    ) {

        guard
            let duration =
                currentTrack?.duration,

            duration > 0
        else {
            return
        }


        let clampedTime =
            max(
                0,
                min(
                    time,
                    duration
                )
            )


        // 48 000 ticks a second keeps millisecond lyric times exact, so a
        // tapped line does not land just before its own start.
        let cmTime =
            CMTime(
                seconds:
                    clampedTime,

                preferredTimescale:
                    48_000
            )


        pendingSeekTarget = clampedTime
        pendingSeekTrackID = currentTrack?.id

        if isCurrentTrackOpus {
            opusPlayer?.seek(to: clampedTime)
            currentTime = clampedTime
            playbackProgress = clampedTime / duration
            updatePlaybackState()
            savePlaybackState(force: true)
            return
        }

        player.seek(
            to:
                cmTime,

            toleranceBefore:
                .zero,

            toleranceAfter:
                .zero
        ) { [weak self] finished in
            // A newer seek reports the older one as unfinished.
            guard finished else { return }
            DispatchQueue.main.async {
                // Without this the clock stays frozen whenever the player
                // lands more than 0.75 s away from the requested time.
                guard self?.pendingSeekTarget == clampedTime else { return }
                self?.pendingSeekTarget = nil
                self?.pendingSeekTrackID = nil
            }
        }


        currentTime =
            clampedTime

        playbackProgress =
            clampedTime /
            duration


        updatePlaybackState()

        savePlaybackState(
            force:
                true
        )
    }


    // MARK: - Lyrics

    private func loadLyrics(
        for track: LocalTrack
    ) {
        let fileManager = FileManager.default
        let audioURL = track.url.standardizedFileURL
        let directoryURL = audioURL.deletingLastPathComponent()
        let audioName = audioURL.deletingPathExtension().lastPathComponent

        var sources: [LyricsSource] = []

        // ---------------------------------------------------------
        // TTML
        //
        // Exact sidecar first: Song.m4a -> Song.ttml
        // ---------------------------------------------------------
        let exactTTMLURL = directoryURL
            .appendingPathComponent(audioName)
            .appendingPathExtension("ttml")

        var ttmlURL: URL?

        if fileManager.fileExists(atPath: exactTTMLURL.path) {
            ttmlURL = exactTTMLURL
        } else if let files = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            ttmlURL = files.first { url in
                guard url.pathExtension.lowercased() == "ttml" else { return false }
                let lyricName = url.deletingPathExtension().lastPathComponent
                return lyricName.compare(
                    audioName,
                    options: [.caseInsensitive, .diacriticInsensitive]
                ) == .orderedSame
            }
        }

        if let ttmlURL,
           let content = readLyricsFile(ttmlURL) {
            let parsed = TTMLParser.parse(content: content)
            if !parsed.isEmpty {
                sources.append(
                    LyricsSource(
                        id: "ttml",
                        displayName: "Timed Lyrics",
                        format: "TTML",
                        lyrics: parsed
                    )
                )
            }
        }

        // ---------------------------------------------------------
        // Lyricsfile (YAML): Song.lyricsfile.yml, Song.yml or .yaml
        // ---------------------------------------------------------
        let yamlNames = [".lyricsfile.yml", ".yml", ".lyricsfile.yaml", ".yaml"]
            .map { audioName + $0 }
        let siblings = (try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        for yamlName in yamlNames {
            guard let url = siblings.first(where: {
                $0.lastPathComponent.compare(
                    yamlName,
                    options: [.caseInsensitive, .diacriticInsensitive]
                ) == .orderedSame
            }),
                  let content = readLyricsFile(url) else { continue }

            let parsed = LyricsfileParser.parse(content: content)
            if !parsed.isEmpty {
                sources.append(
                    LyricsSource(
                        id: "lyricsfile",
                        displayName: "Lyricsfile",
                        format: "YAML",
                        lyrics: parsed
                    )
                )
                break
            }
        }

        // ---------------------------------------------------------
        // LRC fallback/source.
        //
        // It is now retained even when valid TTML exists, so users can
        // explicitly switch between the two available lyric versions.
        // ---------------------------------------------------------
        let lrcURL = directoryURL
            .appendingPathComponent(audioName)
            .appendingPathExtension("lrc")

        if let content = readLyricsFile(lrcURL) {
            let parsed = LRCParser.parse(content: content)
            if !parsed.isEmpty {
                sources.append(
                    LyricsSource(
                        id: "lrc",
                        displayName: "LRC Lyrics",
                        format: "LRC",
                        lyrics: parsed
                    )
                )
            }
        }

        lyricsSources = sources

        // Lyricsfile (.yml/.yaml) is the default whenever a matching one
        // is available, then TTML. The others remain available through
        // the lyric source selector.
        if let preferredFormat = sources.first(where: { $0.id == "lyricsfile" })
            ?? sources.first(where: { $0.id == "ttml" }) {
            selectedLyricsSourceID = preferredFormat.id
            currentLyrics = preferredFormat.lyrics
        } else if let preferred = sources.first(where: { $0.id == selectedLyricsSourceID }) {
            currentLyrics = preferred.lyrics
        } else if let first = sources.first {
            selectedLyricsSourceID = first.id
            currentLyrics = first.lyrics
        } else {
            selectedLyricsSourceID = nil
            currentLyrics = []
        }
    }

    /// Switches the active lyric source without reloading or interrupting
    /// playback. The Now Playing lyric view automatically re-anchors to the
    /// current playback position because currentLyrics is published.
    func selectLyricsSource(_ sourceID: String) {
        guard let source = lyricsSources.first(where: { $0.id == sourceID }) else {
            return
        }

        selectedLyricsSourceID = source.id
        currentLyrics = source.lyrics
    }

    private func readLyricsFile(
        _ url: URL
    ) -> String? {

        guard FileManager.default.fileExists(
            atPath: url.path
        ) else {
            return nil
        }

        if let content =
            try? String(
                contentsOf:
                    url,
                encoding:
                    .utf8
            ) {

            return content
        }

        if let content =
            try? String(
                contentsOf:
                    url,
                encoding:
                    .utf16
            ) {

            return content
        }

        if let content =
            try? String(
                contentsOf:
                    url,
                encoding:
                    .utf16LittleEndian
            ) {

            return content
        }

        if let content =
            try? String(
                contentsOf:
                    url,
                encoding:
                    .utf16BigEndian
            ) {

            return content
        }

        return nil
    }
    // MARK: - Time Observer

    private func detachTimeObserver() {

        // AVPlayer can already have a callback queued on the main queue.
        // Invalidate this observer before removing it so that callback cannot
        // mutate the UI state after a new item/observer is installed.
        timeObserverGeneration &+= 1

        if let token =
            timeObserverToken {

            player.removeTimeObserver(
                token
            )

            timeObserverToken =
                nil
        }
    }


    private func detachEndObserver() {

        if let token =
            endObserverToken {

            NotificationCenter.default.removeObserver(
                token
            )

            endObserverToken =
                nil
        }
    }


    private func attachTimeObserver(
        duration:
            TimeInterval
    ) {

        guard
            duration > 0,
            let observedItem = player.currentItem
        else {
            return
        }

        // Capture both the observer generation and the exact AVPlayerItem.
        // This makes stale callbacks harmless after a track change.
        timeObserverGeneration &+= 1
        let observerGeneration = timeObserverGeneration
        let observedTrackID = currentTrack?.id

        let interval =
            CMTime(
                seconds:
                    0.25,
                preferredTimescale:
                    600
            )

        timeObserverToken =
            player.addPeriodicTimeObserver(
                forInterval:
                    interval,
                queue:
                    .main
            ) { [weak self] time in

                guard
                    let self
                else {
                    return
                }

                // Ignore callbacks belonging to an old item or old observer.
                guard
                    self.timeObserverGeneration == observerGeneration,
                    self.player.currentItem === observedItem,
                    self.currentTrack?.id == observedTrackID
                else {
                    return
                }

                let seconds =
                    CMTimeGetSeconds(
                        time
                    )

                guard
                    seconds.isFinite
                else {
                    return
                }

                // A seek is published immediately by seek(). AVPlayer can then
                // deliver a callback from just before the seek completed. Ignore
                // that stale value until the player reaches the requested point.
                if let target = self.pendingSeekTarget,
                   self.pendingSeekTrackID == observedTrackID {
                    if abs(seconds - target) > 0.75 {
                        return
                    }

                    self.pendingSeekTarget = nil
                    self.pendingSeekTrackID = nil
                }

                let clampedSeconds =
                    max(
                        0,
                        min(
                            seconds,
                            duration
                        )
                    )

                self.currentTime =
                    clampedSeconds

                self.playbackProgress =
                    max(
                        0,
                        min(
                            clampedSeconds /
                                duration,
                            1
                        )
                    )

                self.savePlaybackState()
                self.updatePlaybackState()
            }
    }


    // MARK: - Remote Controls

    private func setupRemoteControls() {
        let commandCenter = MPRemoteCommandCenter.shared()

        let playTarget = commandCenter.playCommand.addTarget { [weak self] _ in
            guard let self, !self.isPlaying else { return .commandFailed }
            return self.resumePlayback() ? .success : .commandFailed
        }
        remoteCommandTargets.append((commandCenter.playCommand, playTarget))
        commandCenter.playCommand.isEnabled = true

        let pauseTarget = commandCenter.pauseCommand.addTarget { [weak self] _ in
            guard let self, self.isPlaying else { return .commandFailed }
            self.pauseFromRemote()
            return .success
        }
        remoteCommandTargets.append((commandCenter.pauseCommand, pauseTarget))
        commandCenter.pauseCommand.isEnabled = true

        // Many Bluetooth headsets send the single toggle command rather than
        // separate play/pause commands. Register it explicitly; otherwise the
        // headset button can appear to stop working while the iPad is covered
        // or locked.
        let toggleTarget = commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            guard self.currentTrack != nil else { return .commandFailed }
            self.togglePlayPause()
            return .success
        }
        remoteCommandTargets.append((commandCenter.togglePlayPauseCommand, toggleTarget))
        commandCenter.togglePlayPauseCommand.isEnabled = true

        let nextTarget = commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            self?.forward()
            return .success
        }
        remoteCommandTargets.append((commandCenter.nextTrackCommand, nextTarget))
        commandCenter.nextTrackCommand.isEnabled = true

        let previousTarget = commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            self?.backward()
            return .success
        }
        remoteCommandTargets.append((commandCenter.previousTrackCommand, previousTarget))
        commandCenter.previousTrackCommand.isEnabled = true

        commandCenter.changePlaybackPositionCommand.isEnabled = true
        let positionTarget = commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            self?.seek(to: positionEvent.positionTime)
            return .success
        }
        remoteCommandTargets.append((commandCenter.changePlaybackPositionCommand, positionTarget))
    }


    // MARK: - Audio Interruptions

    private func setupInterruptionHandling() {

        interruptionObserverToken = NotificationCenter.default.addObserver(
            forName:
                AVAudioSession.interruptionNotification,

            object:
                nil,

            queue:
                .main

        ) { [weak self] notification in

            guard
                let info =
                    notification.userInfo,

                let typeValue =
                    info[
                        AVAudioSessionInterruptionTypeKey
                    ] as? UInt,

                let type =
                    AVAudioSession.InterruptionType(
                        rawValue:
                            typeValue
                    )
            else {
                return
            }


            guard let self else { return }

            let reasonValue =
                info[AVAudioSessionInterruptionReasonKey] as? UInt
            let reason = reasonValue.flatMap {
                AVAudioSession.InterruptionReason(rawValue: $0)
            }

            if type == .began {

                // Suspension is a lifecycle event, not another app taking over audio.
                if reason == .appWasSuspended {
                    self.updatePlaybackState()
                    return
                }

                self.wasPlayingBeforeInterruption = self.isPlaying
                if self.isCurrentTrackOpus { self.opusPlayer?.pause() } else { self.player.pause() }
                self.isPlaying = false
                self.updatePlaybackState()
                self.savePlaybackState(force: true)

            } else {

                guard self.activateAudioSessionForPlayback() else { return }

                if self.wasPlayingBeforeInterruption {
                    if self.isCurrentTrackOpus { self.opusPlayer?.resume() } else { self.player.play() }
                    self.isPlaying = true
                }

                self.wasPlayingBeforeInterruption = false
                self.updatePlaybackState()
                self.savePlaybackState(force: true)
            }
        }
    }


    // MARK: - Lyrics Import

    private func setupLyricsImportHandling() {
        lyricsImportObserverToken = NotificationCenter.default.addObserver(
            forName: .toyakoLyricsImported,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, let track = self.currentTrack else { return }
            self.loadLyrics(for: track)
        }
    }


    // MARK: - Route Changes

    private func setupRouteChangeHandling() {
        // AVPlayer pauses itself when headphones disconnect. Without this,
        // isPlaying stays true and the next Play press is rejected.
        routeChangeObserverToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let value = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: value) == .oldDeviceUnavailable,
                  self.isPlaying else { return }
            self.pauseFromRemote()
        }
    }


    // MARK: - Application Lifecycle

    private func setupApplicationLifecycleHandling() {
        let center = NotificationCenter.default

        // Keep Now Playing/remote-control state coherent as a covered or
        // locked iPad moves the app out of the foreground.
        appBackgroundObserverToken = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.currentTrack != nil else { return }
            self.updatePlaybackState()
        }

        appForegroundObserverToken = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.currentTrack != nil else { return }
            // Merely foregrounding Toyako must not claim the audio session:
            // doing so would interrupt music already playing in another app.
            // The session is activated only when the user starts Toyako playback.
            self.updatePlaybackState()
        }
    }

    // MARK: - Audio Session

    // iOS can deactivate the session while the app is suspended without telling
    // us, so never assume it is still active: activate it on every Play.
    @discardableResult
    private func activateAudioSessionForPlayback() -> Bool {
        let session = AVAudioSession.sharedInstance()

        do {
            if session.category != .playback {
                try session.setCategory(.playback, mode: .default, options: [])
            }
            try session.setActive(true)
            return true
        } catch {
            print("Unable to activate the playback session: \(error)")
            return false
        }
    }

    @discardableResult
    private func resumePlayback() -> Bool {
        // A remote command can wake a suspended app only briefly. Ask for extra
        // time so it is not suspended again before audio starts.
        keepAwakeWhilePlaybackStarts()

        guard activateAudioSessionForPlayback() else { return false }

        if isCurrentTrackOpus { opusPlayer?.resume() } else { player.playImmediately(atRate: 1.0) }
        isPlaying = true
        updatePlaybackState()
        savePlaybackState(force: true)
        return true
    }

    private func keepAwakeWhilePlaybackStarts() {
        var task = UIBackgroundTaskIdentifier.invalid
        let finish = {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask(
            withName: "Toyako.ResumePlayback",
            expirationHandler: finish
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: finish)
    }


    // MARK: - Now Playing Information

    private func updateNowPlaying(
        track:
            LocalTrack
    ) {

        var info:
            [String: Any] = [

                MPMediaItemPropertyTitle:
                    track.title,

                MPMediaItemPropertyArtist:
                    track.artist,

                MPMediaItemPropertyAlbumTitle:
                    track.album,

                MPMediaItemPropertyPlaybackDuration:
                    track.duration,

                MPNowPlayingInfoPropertyElapsedPlaybackTime:
                    currentTime,

                MPNowPlayingInfoPropertyPlaybackRate:
                    isPlaying
                    ? 1.0
                    : 0.0,

                MPNowPlayingInfoPropertyDefaultPlaybackRate:
                    1.0
            ]

        // artworkData is deliberately not hydrated into LocalTrack. Artwork is
        // kept in ArtworkStore so playback cannot invalidate the entire Home
        // hierarchy. Publish metadata immediately, then load the cached/extracted
        // cover and attach it to the system Now Playing card independently.
        if let data =
            track.artworkData,
           let image =
            UIImage(data: data) {

            info[
                MPMediaItemPropertyArtwork
            ] =
                Self.makeNowPlayingArtwork(image)
        }

        MPNowPlayingInfoCenter
            .default()
            .nowPlayingInfo = info

        // Most tracks arrive with artworkData == nil by design. Pull the same
        // shared artwork cache used by the UI, without touching currentTrack or
        // the published library state. The track ID check prevents a slow cover
        // extraction from being applied after the user has moved to another song.
        guard track.artworkData == nil else { return }

        let trackID = track.id
        let url = track.url

        Task { [weak self] in
            let data = await ArtworkStore.shared.data(for: url)
            guard let data,
                  let image = UIImage(data: data) else {
                return
            }

            await MainActor.run {
                guard let self,
                      self.currentTrack?.id == trackID else {
                    return
                }

                let center =
                    MPNowPlayingInfoCenter
                        .default()

                var currentInfo =
                    center.nowPlayingInfo ?? [:]

                currentInfo[
                    MPMediaItemPropertyArtwork
                ] =
                    Self.makeNowPlayingArtwork(image)

                center.nowPlayingInfo = currentInfo
            }
        }
    }

    private static func makeNowPlayingArtwork(
        _ image: UIImage
    ) -> MPMediaItemArtwork {
        MPMediaItemArtwork(
            boundsSize: image.size
        ) { _ in
            image
        }
    }


    // MARK: - Live Now Playing Updates

    private func updatePlaybackState() {

        guard
            currentTrack != nil
        else {
            return
        }


        var info =
            MPNowPlayingInfoCenter
                .default()
                .nowPlayingInfo
            ??
            [:]


        info[
            MPNowPlayingInfoPropertyElapsedPlaybackTime
        ] =
            currentTime


        info[
            MPNowPlayingInfoPropertyPlaybackRate
        ] =
            isPlaying
            ? 1.0
            : 0.0


        info[
            MPNowPlayingInfoPropertyDefaultPlaybackRate
        ] =
            1.0


        if let duration =
            currentTrack?.duration,

           duration > 0 {

            info[
                MPMediaItemPropertyPlaybackDuration
            ] =
                duration
        }


        MPNowPlayingInfoCenter
            .default()
            .nowPlayingInfo =
            info
    }


    // MARK: - Remote Playback Helpers

    func playFromRemote() {
        guard currentTrack != nil, !isPlaying else { return }
        resumePlayback()
    }

    func pauseFromRemote() {
        guard isPlaying else { return }
        if isCurrentTrackOpus { opusPlayer?.pause() } else { player.pause() }
        isPlaying = false
        updatePlaybackState()
        savePlaybackState(force: true)
    }

    func cycleRepeatMode(to mode: RepeatMode) {
        repeatMode = mode
        savePlaybackState(force: true)
    }

    // MARK: - Deinitialization

    deinit {

        savePlaybackState(
            force:
                true
        )
        opusPlayer?.stop()

        detachTimeObserver()
        detachEndObserver()

        if let interruptionObserverToken {
            NotificationCenter.default.removeObserver(interruptionObserverToken)
        }
        if let lyricsImportObserverToken {
            NotificationCenter.default.removeObserver(lyricsImportObserverToken)
        }
        if let routeChangeObserverToken {
            NotificationCenter.default.removeObserver(routeChangeObserverToken)
        }
        if let appBackgroundObserverToken {
            NotificationCenter.default.removeObserver(appBackgroundObserverToken)
        }
        if let appForegroundObserverToken {
            NotificationCenter.default.removeObserver(appForegroundObserverToken)
        }


        for target in remoteCommandTargets {
            target.command.removeTarget(target.token)
        }
        remoteCommandTargets.removeAll()
    }
}
