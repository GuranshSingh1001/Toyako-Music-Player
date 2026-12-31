import AVFoundation
import Foundation

/// Production streaming Ogg Opus player.
///
/// Architecture:
///   Ogg Opus file
///     -> libopusfile (background pthread, full-chunk reads + OP_HOLE recovery)
///     -> 5.46 s lock-free SPSC Float32 stereo ring buffer (C11 atomics)
///     -> AVAudioSourceNode render callback (zero allocations, zero blocking)
///     -> AVAudioEngine.mainMixerNode (automatic hardware SRC for any route)
///
/// Eliminates the buffer-scheduling underruns, per-chunk allocations, OP_HOLE
/// truncation, zipper noise, click/pop transitions, and route-change glitches
/// of the previous AVAudioPlayerNode buffer-callback implementation.
final class OpusStreamPlayer {
    private static let sampleRate: Double = 48_000.0
    private static let monitorInterval: TimeInterval = 0.05 // 20 Hz finish/error check
    private static let progressEmitEveryTicks = 5           // 4 Hz UI progress updates (0.25 s)
    private static let pauseFadeDelay: TimeInterval = 0.025 // Let 5 ms fade-out settle cleanly

    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: 2,
        interleaved: false
    )!

    private let controlQueue = DispatchQueue(label: "Toyako.OpusControl", qos: .userInitiated)
    private let controlQueueKey = DispatchSpecificKey<Bool>()

    // Guards `stream` pointer validity so O(1) atomic calls (`currentTime`,
    // `seek`, `setVolume`, `pause`, `resume`) can never race with destroy.
    // Never acquired on the real-time audio render thread.
    private let streamLock = NSLock()
    private var activeStream: UnsafeMutableRawPointer?
    private var lastKnownPosition: TimeInterval = 0
    private var currentVolume: Float = 1.0
    private var duration: TimeInterval = 0

    // Owned and mutated exclusively on `controlQueue`.
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var generation: UInt64 = 0
    private var isStopped = true
    private var shouldBePlaying = false
    private var isReconfiguring = false
    private var didEmitFinish = false
    private var didEmitFailure = false
    private var pendingPauseWorkItem: DispatchWorkItem?
    private var configChangeObserver: NSObjectProtocol?

    // Guards timer start/stop ordering across queues so a delayed main-queue
    // start can never resurrect a timer after pause() or stop().
    private let timerLock = NSLock()
    private var timerGeneration: UInt64 = 0

    // Owned and mutated exclusively on the main queue.
    private var monitorTimer: Timer?
    private var monitorTickCount = 0

    var onProgress: ((TimeInterval) -> Void)?
    var onFinish: (() -> Void)?
    var onFailure: ((String) -> Void)?

    init() {
        controlQueue.setSpecific(key: controlQueueKey, value: true)
        engine.mainMixerNode.outputVolume = 1.0
        installConfigurationChangeObserver()
    }

    deinit {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        stop()
    }

    // MARK: - Public API

    func start(url: URL, at position: TimeInterval = 0, volume: Float = 1, autoplay: Bool = true) {
        let clampedVolume = min(1, max(0, volume))
        let requestedPosition = max(0, position)

        let expectedGeneration: UInt64 = performOnControlQueueSync {
            stopInternal()
            isStopped = false
            shouldBePlaying = autoplay
            didEmitFinish = false
            didEmitFailure = false
            currentVolume = clampedVolume
            generation &+= 1
            streamLock.lock()
            lastKnownPosition = requestedPosition
            streamLock.unlock()
            return generation
        }

        controlQueue.async { [weak self] in
            guard let self, self.generation == expectedGeneration, !self.isStopped else { return }

            let initialFrame = Int64((requestedPosition * Self.sampleRate).rounded())
            var openError: Int32 = 0
            let handle = url.path.withCString { pathPtr in
                toyako_opus_stream_open(
                    pathPtr,
                    initialFrame,
                    clampedVolume,
                    autoplay ? 1 : 0,
                    &openError
                )
            }

            guard let handle else {
                guard self.generation == expectedGeneration, !self.isStopped else { return }
                self.isStopped = true
                self.shouldBePlaying = false
                let message = "libopusfile could not open this Ogg Opus file (\(Self.describeOpusError(openError)))."
                DispatchQueue.main.async {
                    guard !self.didEmitFailure else { return }
                    self.didEmitFailure = true
                    self.onFailure?(message)
                }
                return
            }

            guard self.generation == expectedGeneration, !self.isStopped else {
                toyako_opus_stream_destroy(handle)
                return
            }

            let totalFrames = toyako_opus_stream_total_frames(handle)
            let totalDuration = totalFrames > 0 ? Double(totalFrames) / Self.sampleRate : 0
            let actualFrame = toyako_opus_stream_current_frame(handle)
            let actualSeconds = Double(actualFrame) / Self.sampleRate

            let startThreadResult = toyako_opus_stream_start(handle)
            if startThreadResult != 0 {
                toyako_opus_stream_destroy(handle)
                self.isStopped = true
                self.shouldBePlaying = false
                let message = "Could not start Opus decoder thread (POSIX error \(startThreadResult))."
                DispatchQueue.main.async {
                    guard !self.didEmitFailure else { return }
                    self.didEmitFailure = true
                    self.onFailure?(message)
                }
                return
            }

            self.streamLock.lock()
            self.activeStream = handle
            self.duration = totalDuration
            self.lastKnownPosition = actualSeconds
            self.streamLock.unlock()

            self.attachSourceNode(for: handle)

            guard self.ensureAudioSessionActive() else {
                self.failOnControlQueue("Could not activate audio playback session.")
                return
            }

            if autoplay {
                do {
                    try self.startEngineIfNeeded()
                } catch {
                    self.failOnControlQueue("Could not start audio output: \(error.localizedDescription)")
                    return
                }
                self.startMonitorTimer(for: expectedGeneration)
            }
        }
    }

    func pause() {
        performOnControlQueueAsync { [weak self] in
            guard let self, !self.isStopped else { return }
            self.shouldBePlaying = false
            self.pendingPauseWorkItem?.cancel()

            self.streamLock.lock()
            if let handle = self.activeStream {
                toyako_opus_stream_set_playing(handle, 0)
                self.lastKnownPosition = Double(toyako_opus_stream_current_frame(handle)) / Self.sampleRate
            }
            self.streamLock.unlock()

            self.stopMonitorTimer()

            // Let the 5 ms render-thread fade-out settle before pausing the engine
            // so pausing never clicks and the audio hardware sleeps when idle.
            let capturedGeneration = self.generation
            let work = DispatchWorkItem { [weak self] in
                guard let self,
                      self.generation == capturedGeneration,
                      !self.isStopped,
                      !self.shouldBePlaying else { return }
                self.engine.pause()
            }
            self.pendingPauseWorkItem = work
            self.controlQueue.asyncAfter(deadline: .now() + Self.pauseFadeDelay, execute: work)
        }
    }

    func resume() {
        performOnControlQueueAsync { [weak self] in
            guard let self, !self.isStopped else { return }
            self.pendingPauseWorkItem?.cancel()
            self.pendingPauseWorkItem = nil
            self.shouldBePlaying = true

            guard self.ensureAudioSessionActive() else {
                self.shouldBePlaying = false
                self.failOnControlQueue("Could not activate audio playback session.")
                return
            }

            self.streamLock.lock()
            let handle = self.activeStream
            let alreadyFinished = handle.map { toyako_opus_stream_is_finished($0) != 0 } ?? true
            if let handle, !alreadyFinished {
                toyako_opus_stream_set_playing(handle, 1)
            }
            self.streamLock.unlock()

            guard handle != nil else { return }

            do {
                try self.startEngineIfNeeded()
            } catch {
                self.shouldBePlaying = false
                self.streamLock.lock()
                if let active = self.activeStream {
                    toyako_opus_stream_set_playing(active, 0)
                }
                self.streamLock.unlock()
                self.failOnControlQueue("Could not resume audio output: \(error.localizedDescription)")
                return
            }

            self.startMonitorTimer(for: self.generation)
        }
    }

    func seek(to seconds: TimeInterval) {
        let clamped: TimeInterval
        streamLock.lock()
        let maxDuration = duration
        let target = max(0, maxDuration > 0 ? min(seconds, maxDuration) : seconds)
        clamped = target
        lastKnownPosition = target
        if let handle = activeStream {
            let targetFrame = Int64((target * Self.sampleRate).rounded())
            toyako_opus_stream_seek(handle, targetFrame)
        }
        streamLock.unlock()

        performOnControlQueueAsync { [weak self] in
            guard let self, !self.isStopped else { return }
            self.didEmitFinish = false
            self.didEmitFailure = false
            if self.shouldBePlaying {
                self.startMonitorTimer(for: self.generation)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isStopped else { return }
                self.onProgress?(clamped)
            }
        }
    }

    func setVolume(_ value: Float) {
        let clamped = min(1, max(0, value))
        streamLock.lock()
        currentVolume = clamped
        if let handle = activeStream {
            toyako_opus_stream_set_volume(handle, clamped)
        }
        streamLock.unlock()
    }

    var currentTime: TimeInterval {
        streamLock.lock()
        defer { streamLock.unlock() }
        if let handle = activeStream {
            let frames = toyako_opus_stream_current_frame(handle)
            let seconds = Double(frames) / Self.sampleRate
            let value = duration > 0 ? min(duration, max(0, seconds)) : max(0, seconds)
            lastKnownPosition = value
            return value
        }
        return lastKnownPosition
    }

    func stop() {
        stopMonitorTimer()
        performOnControlQueueSync {
            stopInternal()
        }
    }

    // MARK: - Internal Engine Management (controlQueue only)

    private func stopInternal() {
        pendingPauseWorkItem?.cancel()
        pendingPauseWorkItem = nil
        isStopped = true
        shouldBePlaying = false
        generation &+= 1

        // Remove pointer from lock-protected slot BEFORE stopping/destroying so
        // concurrent getters/setters immediately stop touching it.
        streamLock.lock()
        let handleToDestroy = activeStream
        if let handleToDestroy {
            lastKnownPosition = Double(toyako_opus_stream_current_frame(handleToDestroy)) / Self.sampleRate
        }
        activeStream = nil
        streamLock.unlock()

        if let handleToDestroy {
            toyako_opus_stream_set_playing(handleToDestroy, 0)
        }

        // Stopping the engine synchronously guarantees no render callback is executing
        // before we detach the node and destroy the underlying C stream.
        engine.stop()
        if let node = sourceNode {
            engine.detach(node)
            sourceNode = nil
        }

        if let handleToDestroy {
            toyako_opus_stream_destroy(handleToDestroy)
        }
    }

    private func attachSourceNode(for handle: UnsafeMutableRawPointer) {
        let wasReconfiguring = isReconfiguring
        isReconfiguring = true
        defer { isReconfiguring = wasReconfiguring }

        if let existing = sourceNode {
            engine.stop()
            engine.detach(existing)
            sourceNode = nil
        }

        // Capture ONLY the raw C pointer — never `self`.
        // This guarantees zero ARC traffic, zero retain cycles, and zero locks
        // inside Core Audio's real-time IO render callback.
        let rawStream = handle
        let node = AVAudioSourceNode(format: format) { isSilence, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let requiredBytes = Int(frameCount) * MemoryLayout<Float>.size

            guard abl.count >= 2,
                  let leftData = abl[0].mData,
                  let rightData = abl[1].mData,
                  Int(abl[0].mDataByteSize) >= requiredBytes,
                  Int(abl[1].mDataByteSize) >= requiredBytes else {
                for index in 0..<abl.count {
                    if let data = abl[index].mData {
                        memset(data, 0, Int(abl[index].mDataByteSize))
                    }
                }
                isSilence.pointee = true
                return noErr
            }

            let left = leftData.assumingMemoryBound(to: Float.self)
            let right = rightData.assumingMemoryBound(to: Float.self)
            let wroteAudio = toyako_opus_stream_render(rawStream, left, right, Int32(frameCount))
            isSilence.pointee = ObjCBool(wroteAudio == 0)
            return noErr
        }

        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 1.0
        sourceNode = node
    }

    private func startEngineIfNeeded() throws {
        if engine.isRunning { return }
        let wasReconfiguring = isReconfiguring
        isReconfiguring = true
        defer { isReconfiguring = wasReconfiguring }
        if sourceNode == nil {
            streamLock.lock()
            let handle = activeStream
            streamLock.unlock()
            if let handle {
                attachSourceNode(for: handle)
            }
        }
        engine.prepare()
        try engine.start()
    }

    private func ensureAudioSessionActive() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback {
                try session.setCategory(.playback, mode: .default, options: [])
            }
            try session.setActive(true)
            return true
        } catch {
            NSLog("Toyako Opus audio session error: %@", error.localizedDescription)
            return false
        }
    }

    private func installConfigurationChangeObserver() {
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.controlQueue.async { [weak self] in
                self?.handleConfigurationChange()
            }
        }
    }

    private func handleConfigurationChange() {
        // Hardware route or sample-rate changed (AirPods, Bluetooth A2DP/HFP,
        // USB DAC, CarPlay). Reconnect cleanly and resume if playback is active.
        guard !isStopped, shouldBePlaying, !isReconfiguring else { return }

        streamLock.lock()
        let handle = activeStream
        streamLock.unlock()
        guard let handle else { return }

        isReconfiguring = true
        defer { isReconfiguring = false }

        do {
            if !engine.isRunning {
                // Reconnecting ensures the graph renegotiates cleanly if the
                // hardware sample rate or channel layout changed.
                attachSourceNode(for: handle)
                engine.prepare()
                try engine.start()
            }
        } catch {
            NSLog("Toyako Opus engine restart after config change failed: %@", error.localizedDescription)
        }
    }

    private func failOnControlQueue(_ message: String) {
        let shouldEmit = !didEmitFailure
        didEmitFailure = true
        stopInternal()
        stopMonitorTimer()
        if shouldEmit {
            DispatchQueue.main.async { [weak self] in
                self?.onFailure?(message)
            }
        }
    }

    // MARK: - Progress, Error & Completion Monitor (Main Queue)

    private func startMonitorTimer(for expectedGeneration: UInt64) {
        timerLock.lock()
        timerGeneration &+= 1
        let capturedTimerGeneration = timerGeneration
        timerLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.timerLock.lock()
            let isCurrent = self.timerGeneration == capturedTimerGeneration
            self.timerLock.unlock()
            guard isCurrent else { return }

            self.monitorTimer?.invalidate()
            self.monitorTickCount = 0
            self.monitorTimer = Timer.scheduledTimer(
                withTimeInterval: Self.monitorInterval,
                repeats: true
            ) { [weak self] _ in
                self?.handleMonitorTick(expectedGeneration: expectedGeneration)
            }
        }
    }

    private func stopMonitorTimer() {
        timerLock.lock()
        timerGeneration &+= 1
        timerLock.unlock()

        if Thread.isMainThread {
            monitorTimer?.invalidate()
            monitorTimer = nil
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.monitorTimer?.invalidate()
                self?.monitorTimer = nil
            }
        }
    }

    private func handleMonitorTick(expectedGeneration: UInt64) {
        let snapshot: (isValid: Bool, position: TimeInterval, total: TimeInterval, isFinished: Bool, errorCode: Int32) = {
            streamLock.lock()
            defer { streamLock.unlock() }
            guard let handle = activeStream else {
                return (false, lastKnownPosition, duration, false, 0)
            }
            let posFrames = toyako_opus_stream_current_frame(handle)
            let seconds = Double(posFrames) / Self.sampleRate
            let clamped = duration > 0 ? min(duration, max(0, seconds)) : max(0, seconds)
            lastKnownPosition = clamped
            let finished = toyako_opus_stream_is_finished(handle) != 0
            let err = toyako_opus_stream_error_code(handle)
            return (true, clamped, duration, finished, err)
        }()

        guard snapshot.isValid else {
            monitorTimer?.invalidate()
            monitorTimer = nil
            return
        }

        if snapshot.errorCode != 0 {
            monitorTimer?.invalidate()
            monitorTimer = nil
            let message = "Opus decode error (\(Self.describeOpusError(snapshot.errorCode)))."
            performOnControlQueueAsync { [weak self] in
                guard let self, self.generation == expectedGeneration, !self.isStopped else { return }
                self.failOnControlQueue(message)
            }
            return
        }

        if snapshot.isFinished {
            monitorTimer?.invalidate()
            monitorTimer = nil
            let finalTime = snapshot.total > 0 ? snapshot.total : snapshot.position
            let shouldFinish = performOnControlQueueSync { () -> Bool in
                guard self.generation == expectedGeneration, !self.isStopped, !self.didEmitFinish else {
                    return false
                }
                self.didEmitFinish = true
                self.shouldBePlaying = false
                return true
            }
            if shouldFinish {
                onProgress?(finalTime)
                onFinish?()
            }
            return
        }

        monitorTickCount &+= 1
        if monitorTickCount >= Self.progressEmitEveryTicks {
            monitorTickCount = 0
            onProgress?(snapshot.position)
        }
    }

    // MARK: - Queue Helpers

    private func performOnControlQueueSync<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: controlQueueKey) == true {
            return work()
        }
        return controlQueue.sync(execute: work)
    }

    private func performOnControlQueueAsync(_ work: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: controlQueueKey) == true {
            work()
        } else {
            controlQueue.async(execute: work)
        }
    }

    private static func describeOpusError(_ code: Int32) -> String {
        switch code {
        case -1: return "OP_FALSE"
        case -2: return "OP_EOF"
        case -3: return "OP_HOLE"
        case -128: return "OP_EREAD"
        case -129: return "OP_EFAULT"
        case -130: return "OP_EIMPL"
        case -131: return "OP_EINVAL"
        case -132: return "OP_ENOTFORMAT"
        case -133: return "OP_EBADHEADER"
        case -134: return "OP_EVERSION"
        case -136: return "OP_EBADPACKET"
        case -137: return "OP_EBADLINK"
        case -138: return "OP_ENOSEEK"
        case -139: return "OP_EBADTIMESTAMP"
        default: return "error \(code)"
        }
    }
}
