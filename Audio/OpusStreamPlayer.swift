import AVFoundation
import Foundation

/// Incremental Ogg Opus decoder/player.
///
/// libopusfile reads Ogg pages and decodes Opus packets on a background queue.
/// PCM is decoded off the audio thread in 500 ms chunks. Playback primes with
/// ~1 second, then queues up to ~4 seconds ahead. The complete track is never
/// expanded into a temporary PCM/M4A file.
final class OpusStreamPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48_000,
        channels: 2,
        interleaved: false
    )!

    private let decodeQueue = DispatchQueue(label: "Toyako.OpusStreamDecoder", qos: .userInitiated)
    private let stateLock = NSLock()
    private var decoder: UnsafeMutableRawPointer?
    private var duration: TimeInterval = 0
    private var basePosition: TimeInterval = 0
    private var isEOF = false
    private var pendingBuffers = 0
    // Invalidates completion callbacks from buffers that were queued before a seek.
    private var playbackGeneration: UInt64 = 0
    private var isStopped = false
    private var progressTimer: Timer?

    var onProgress: ((TimeInterval) -> Void)?
    var onFinish: (() -> Void)?
    var onFailure: ((String) -> Void)?

    // 500 ms PCM chunks. Eight queued chunks provide a 4-second target buffer.
    private let chunkFrames = 24_000
    private let initialBufferCount = 2 // Start after ~1 second is ready.
    private let targetBufferCount = 8 // Refill toward 4 seconds ahead.

    init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    deinit { stop() }

    func start(url: URL, at position: TimeInterval = 0, volume: Float = 1, autoplay: Bool = true) {
        stop()
        stateLock.lock()
        isStopped = false
        playbackGeneration &+= 1
        stateLock.unlock()

        decodeQueue.async { [weak self] in
            guard let self else { return }
            var error: Int32 = 0
            let handle = url.path.withCString { toyako_opus_open($0, &error) }
            guard let handle else {
                DispatchQueue.main.async { self.onFailure?("libopusfile could not open this Ogg Opus file (error \(error)).") }
                return
            }

            self.stateLock.lock()
            self.decoder = handle
            let totalFrames = toyako_opus_total_frames(handle)
            self.duration = totalFrames > 0 ? Double(totalFrames) / 48_000.0 : 0
            self.basePosition = max(0, position)
            self.isEOF = false
            self.pendingBuffers = 0
            self.stateLock.unlock()

            if position > 0 {
                let seekResult = toyako_opus_seek_frames(handle, Int64(position * 48_000))
                guard seekResult == 0 else {
                    self.fail("Could not seek in this Opus file (error \(seekResult)).")
                    return
                }
            }

            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
                try AVAudioSession.sharedInstance().setActive(true)
                try self.engine.start()
                self.node.volume = volume
                // Prime one second first so startup is responsive, then fill the
                // remaining queue toward four seconds while playback proceeds.
                self.scheduleNext(count: self.initialBufferCount)
                if autoplay { self.node.play() }
                self.scheduleNext(count: self.targetBufferCount - self.initialBufferCount)
                DispatchQueue.main.async {
                    self.progressTimer?.invalidate()
                    self.progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                        guard let self else { return }
                        self.onProgress?(self.currentTime)
                    }
                }
            } catch {
                self.fail("Could not start audio output: \(error.localizedDescription)")
            }
        }
    }

    func pause() {
        node.pause()
        progressTimer?.invalidate()
        progressTimer = nil
    }

    func resume() {
        guard !isStopped else { return }
        if !engine.isRunning {
            do { try engine.start() } catch {
                onFailure?(error.localizedDescription)
                return
            }
        }
        node.play()
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.onProgress?(self.currentTime)
        }
    }

    func seek(to seconds: TimeInterval) {
        let target = max(0, min(seconds, duration > 0 ? duration : seconds))
        let shouldResume = node.isPlaying
        node.stop()
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            guard let handle = self.decoder, !self.isStopped else {
                self.stateLock.unlock()
                return
            }
            self.isEOF = false
            self.pendingBuffers = 0
            self.playbackGeneration &+= 1
            self.basePosition = target
            self.stateLock.unlock()

            let result = toyako_opus_seek_frames(handle, Int64(target * 48_000))
            guard result == 0 else {
                self.fail("Could not seek in this Opus file (error \(result)).")
                return
            }
            self.node.reset()
            // A seek primes only ~1 second before resuming; the remaining
            // chunks are queued immediately afterward to restore the 4s target.
            self.scheduleNext(count: self.initialBufferCount)
            if shouldResume { self.node.play() }
            self.scheduleNext(count: self.targetBufferCount - self.initialBufferCount)
        }
    }

    func setVolume(_ value: Float) { node.volume = min(1, max(0, value)) }

    var currentTime: TimeInterval {
        guard let renderTime = node.lastRenderTime,
              let playerTime = node.playerTime(forNodeTime: renderTime),
              playerTime.sampleRate > 0 else { return basePosition }
        return min(duration > 0 ? duration : .greatestFiniteMagnitude,
                   basePosition + Double(playerTime.sampleTime) / playerTime.sampleRate)
    }

    func stop() {
        progressTimer?.invalidate()
        progressTimer = nil
        node.stop()
        engine.stop()
        decodeQueue.sync {
            stateLock.lock()
            isStopped = true
            playbackGeneration &+= 1
            if let decoder { toyako_opus_close(decoder) }
            decoder = nil
            pendingBuffers = 0
            isEOF = true
            stateLock.unlock()
        }
    }

    private func scheduleNext(count: Int = 1) {
        guard count > 0 else { return }
        for _ in 0..<count {
            stateLock.lock()
            guard let handle = decoder, !isStopped, !isEOF else {
                stateLock.unlock()
                return
            }
            let bufferGeneration = playbackGeneration
            stateLock.unlock()

            let interleaved = UnsafeMutablePointer<Float>.allocate(capacity: chunkFrames * 2)
            let decoded = toyako_opus_read_stereo(handle, interleaved, Int32(chunkFrames))
            if decoded <= 0 {
                interleaved.deallocate()
                stateLock.lock()
                isEOF = true
                let shouldFinish = pendingBuffers == 0
                stateLock.unlock()
                if shouldFinish { finish() }
                return
            }

            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(decoded)),
                  let channels = buffer.floatChannelData else {
                interleaved.deallocate()
                fail("Could not allocate an audio buffer.")
                return
            }
            buffer.frameLength = AVAudioFrameCount(decoded)
            for frame in 0..<Int(decoded) {
                channels[0][frame] = interleaved[frame * 2]
                channels[1][frame] = interleaved[frame * 2 + 1]
            }
            interleaved.deallocate()

            stateLock.lock()
            pendingBuffers += 1
            stateLock.unlock()

            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                guard let self else { return }
                self.decodeQueue.async {
                    self.stateLock.lock()
                    // A seek/stop may have invalidated this buffer while its
                    // completion callback was in flight. Never let an old
                    // callback alter the new queue's accounting or refill it.
                    guard self.playbackGeneration == bufferGeneration else {
                        self.stateLock.unlock()
                        return
                    }
                    self.pendingBuffers -= 1
                    let finished = self.isEOF && self.pendingBuffers == 0
                    self.stateLock.unlock()
                    if finished { self.finish() }
                    else { self.scheduleNext() }
                }
            }
        }
    }

    private func finish() {
        DispatchQueue.main.async {
            self.progressTimer?.invalidate()
            self.progressTimer = nil
            self.onFinish?()
        }
    }

    private func fail(_ message: String) {
        // This can be called from decodeQueue. Stop on main so stop() can
        // safely drain the decoder queue without synchronously re-entering it.
        DispatchQueue.main.async {
            self.stop()
            self.onFailure?(message)
        }
    }
}
