import AVFoundation
import QuartzCore
import os

/// Records video and/or audio into an intermediate QuickTime movie, for MP4 and MP3 recordings.
///
/// The counterpart of `RecordingPipeline` (GIF), with the same clock contract (`CapturePipeline`).
///
/// **The intermediate movie** (always in the temporary folder, saved with `MovieExporter`):
/// - Video (screen recordings only): H.264, or HEVC for frames too large for H.264, at the
///   final bitrate, constant frame rate. ScreenCaptureKit only sends frames when the screen
///   changes; the pipeline repeats the last frame to fill every frame slot, so a static
///   screen still runs for the whole recording and the last frame lasts until Stop.
///   An unchanged frame costs a few hundred bytes.
/// - One 16-bit PCM track per audio source (computer audio: stereo; microphone: mono), each
///   starting at 0:00 and running to the end. The sources run on separate clocks, so they
///   are kept apart here and mixed once, at export.
///
/// **Time zero** is when the screen picture starts: the `begin(at:)` instant if a frame had
/// already arrived (the recorder was started early, or the screen is static), otherwise the
/// first frame after it. Audio before time zero is dropped. An audio-only recording starts the
/// same way on sound: at `begin(at:)` if a source was already delivering audio (the recorders
/// were started during the countdown), otherwise at the first audio sample after it, so the
/// recorders’ start-up time is not recorded as silence. The other source, if it starts later,
/// is padded with silence. Either way `elapsed` stays 0 until time zero.
///
/// **Sync**: every sample is placed by its host-clock timestamp, with paused time removed.
/// Audio is written sample-contiguously; when a source’s clock drifts more than 10 ms from
/// where its timestamps say it should be, silence is inserted or samples are dropped to catch
/// up. Video frames are placed on the nearest frame slot (at most half a frame off).
///
/// Threads: media arrives on the recorders’ queues, the clock is driven from the main thread,
/// and the AVAssetWriter lives on its own serial queue. Clock state sits behind `lock`;
/// writer state is touched only on `queue`.
final class MovieRecordingPipeline: CapturePipeline, @unchecked Sendable {
    enum AudioSource: CaseIterable {
        /// Computer audio from ScreenCaptureKit.
        case system
        /// The default input device, from `MicrophoneRecorder`.
        case microphone

        /// Channels stored in the intermediate movie.
        var channelCount: Int { self == .system ? 2 : 1 }
    }

    struct VideoSpec {
        var width: Int
        var height: Int
        var fps: Int
    }

    enum PipelineError: Error, LocalizedError {
        case nothingToRecord
        case cannotWrite
        var errorDescription: String? {
            switch self {
            case .nothingToRecord: return "Choose computer audio, the microphone or both to record."
            case .cannotWrite: return "The recording couldn’t be written to disk."
            }
        }
    }

    static let sampleRate = 48_000

    let url: URL
    let format: OutputFormat
    let video: VideoSpec?
    let audioSources: [AudioSource]
    private let limit: TimeInterval?

    /// Called on the main queue about 15 times a second while recording with the combined input
    /// level, 0…1 (a dB scale: 0 is −50 dBFS or quieter, 1 is full scale), the louder of the
    /// sources at each tick, with a short fall-off. It reflects what the sources hear, including
    /// during a pause and before time zero. Never called for a recording without audio.
    /// Stops after `stop()` or `discard`.
    var onLevel: ((Float) -> Void)? {
        get { meter.handler }
        set { meter.handler = newValue }
    }

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "QuickGif", category: "MovieRecordingPipeline")

    // Writer queue only.
    private let queue = DispatchQueue(label: "QuickGif.movieWriter", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor?
    /// Set once in `init`; the tracks themselves are used on `queue` only.
    private let audioTracks: [AudioSource: AudioTrackWriter]
    private var lastFrame: CVPixelBuffer?
    private var nextSlot: Int64 = 0
    /// Frames the encoder was too busy to take (logged at the end).
    private var skippedFrames = 0
    private var writerError: Error?
    private var closed = false
    private var fillTimer: DispatchSourceTimer?

    private let meter: LevelMeter

    // Guarded by `lock`.
    private let lock = NSLock()
    private var beginTime: TimeInterval?
    private var zero: TimeInterval?
    /// Completed pauses, host times, in order.
    private var pauses: [(start: TimeInterval, end: TimeInterval)] = []
    private var pauseStartedAt: TimeInterval?
    private var stopElapsed: TimeInterval?
    /// The newest frame not yet shown: from before `begin`, or from during the current pause.
    private var heldFrame: CVPixelBuffer?
    /// Audio-only: some source has delivered audio, so sound is being captured.
    private var audioArrived = false
    private var loggedResample = false

    /// `video` nil makes an audio-only recording (format `.mp3`); otherwise `.mp4`.
    /// Throws if there is nothing to record or the file cannot be created.
    init(url: URL, video: VideoSpec?, audio: AudioSources, limit: TimeInterval?) throws {
        var sources: [AudioSource] = []
        if audio.systemAudio { sources.append(.system) }
        if audio.microphone { sources.append(.microphone) }
        guard video != nil || !sources.isEmpty else { throw PipelineError.nothingToRecord }

        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        if let video {
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: VideoEncoding.outputSettings(
                width: video.width, height: video.height, fps: video.fps))
            input.expectsMediaDataInRealTime = true
            input.mediaTimeScale = CMTimeScale(video.fps * 1000)
            guard writer.canAdd(input) else { throw PipelineError.cannotWrite }
            writer.add(input)
            videoInput = input
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        } else {
            videoInput = nil
            adaptor = nil
        }
        var tracks: [AudioSource: AudioTrackWriter] = [:]
        for source in sources {
            let track = try AudioTrackWriter(channels: source.channelCount, sampleRate: Self.sampleRate)
            guard writer.canAdd(track.input) else { throw PipelineError.cannotWrite }
            writer.add(track.input)
            tracks[source] = track
        }
        audioTracks = tracks
        guard writer.startWriting() else { throw writer.error ?? PipelineError.cannotWrite }
        writer.startSession(atSourceTime: .zero)

        self.writer = writer
        self.url = url
        self.video = video
        self.audioSources = sources
        self.format = video == nil ? .mp3 : .mp4
        self.limit = limit
        self.meter = LevelMeter(sources: sources)
        if video != nil { startFillTimer() }
        if !sources.isEmpty { meter.start() }
    }

    /// A pipeline dropped without `finish` or `discard` leaves no timers running and no partial file.
    deinit {
        fillTimer?.cancel()
        meter.stop()
        if !closed {
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: Wiring

    /// Routes the recorders’ media into this pipeline. Pass nil for a recorder you do not use.
    /// For Restart, `disconnect` the old pipeline (or just connect the new one: handlers are replaced).
    func connect(screen: ScreenRecorder?, microphone: MicrophoneRecorder?) {
        if video != nil { screen?.onVideoFrame = { [weak self] in self?.appendVideo($0, at: $1) } }
        if audioSources.contains(.system) { screen?.onAudio = { [weak self] in self?.appendAudio($0, from: .system) } }
        if audioSources.contains(.microphone) {
            microphone?.onAudio = { [weak self] in self?.appendAudio($0, from: .microphone) }
        }
    }

    /// Stops routing media from these recorders (to any pipeline).
    static func disconnect(screen: ScreenRecorder?, microphone: MicrophoneRecorder?) {
        screen?.onVideoFrame = nil
        screen?.onAudio = nil
        microphone?.onAudio = nil
    }

    // MARK: Clock

    /// Media before `hostTime` is dropped (the recorders may already be running during the last
    /// second of a countdown). Until this is called, all media is dropped, except that the newest
    /// frame is kept to start the picture with.
    func begin(at hostTime: TimeInterval) {
        lock.lock()
        beginTime = hostTime
        var frameAtZero: CVPixelBuffer?
        if video == nil {
            if zero == nil, audioArrived { zero = hostTime }
        } else if zero == nil, let held = heldFrame {
            zero = hostTime
            frameAtZero = held
            heldFrame = nil
        }
        lock.unlock()
        if let frameAtZero { queue.async { [self] in writeFrame(frameAtZero, at: 0) } }
    }

    func setPaused(_ paused: Bool, now: TimeInterval) {
        lock.lock()
        var resumeFrame: (CVPixelBuffer, TimeInterval)?
        if paused {
            if pauseStartedAt == nil { pauseStartedAt = now }
        } else if let began = pauseStartedAt {
            pauses.append((began, now))
            pauseStartedAt = nil
            // Audio-only: sound arrived during a pause before time zero, so the take starts now.
            if video == nil, zero == nil, audioArrived, beginTime != nil, stopElapsed == nil {
                zero = now
            }
            // Show what the screen looked like at the end of the pause from the resume point on.
            if let held = heldFrame, beginTime != nil, stopElapsed == nil {
                if zero == nil { zero = now }
                resumeFrame = (held, unlockedTimeline(now))
                heldFrame = nil
            }
        }
        lock.unlock()
        if let resumeFrame { queue.async { [self] in writeFrame(resumeFrame.0, at: resumeFrame.1) } }
    }

    /// Recording time so far, excluding pauses; 0 until time zero.
    func elapsed(now: TimeInterval) -> TimeInterval {
        lock.withLock { unlockedElapsed(now: now) }
    }

    /// Freezes the clock and drops media after this instant. Returns the final duration.
    func stop(now: TimeInterval) -> TimeInterval {
        let elapsed = lock.withLock { () -> TimeInterval in
            var elapsed = unlockedElapsed(now: now)
            if let limit { elapsed = min(elapsed, limit) }
            stopElapsed = elapsed
            heldFrame = nil
            return elapsed
        }
        meter.stop()
        return elapsed
    }

    /// Call after the recorders have stopped delivering media. `end` is the duration `stop` returned.
    func finish(at end: TimeInterval) async -> RecordingOutcome {
        meter.stop()
        let started = lock.withLock { zero != nil }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: finishOnQueue(end: end, started: started))
            }
        }
    }

    func discard(wait: Bool) {
        lock.withLock {
            stopElapsed = 0
            heldFrame = nil
        }
        meter.stop()
        if wait {
            queue.sync { discardOnQueue() }
        } else {
            queue.async { [self] in discardOnQueue() }
        }
    }

    // MARK: Media input

    /// Video frames, from `ScreenRecorder.onVideoFrame` (any queue; frames from one queue in order).
    func appendVideo(_ pixelBuffer: CVPixelBuffer, at pts: TimeInterval) {
        guard video != nil else { return }
        lock.lock()
        guard stopElapsed == nil else { lock.unlock(); return }
        guard let begin = beginTime else {
            heldFrame = pixelBuffer
            lock.unlock()
            return
        }
        let time: TimeInterval
        if let zero {
            guard pts >= zero, !isInCompletedPause(pts) else { lock.unlock(); return }
            if let pausedAt = pauseStartedAt, pts >= pausedAt {
                heldFrame = pixelBuffer
                lock.unlock()
                return
            }
            time = unlockedTimeline(pts)
        } else if pts < begin {
            // The newest picture from before `begin` (a static screen, or a new take after Restart).
            zero = begin
            time = 0
        } else if pauseStartedAt.map({ pts >= $0 }) ?? false {
            heldFrame = pixelBuffer
            lock.unlock()
            return
        } else {
            zero = pts
            time = 0
        }
        let cap = unlockedCap()
        lock.unlock()
        guard time < cap else { return }
        queue.async { [self] in writeFrame(pixelBuffer, at: time) }
    }

    /// Audio sample buffers with host-clock timestamps, from `ScreenRecorder.onAudio` (`.system`)
    /// or `MicrophoneRecorder.onAudio` (`.microphone`). Any queue; buffers of one source in order.
    func appendAudio(_ sampleBuffer: CMSampleBuffer, from source: AudioSource) {
        guard audioTracks[source] != nil else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid,
              let (decoded, rate) = PCM.interleavedFloats(from: sampleBuffer, channels: source.channelCount)
        else { return }
        var samples = decoded
        meter.add(samples, from: source)
        if Int(rate.rounded()) != Self.sampleRate {
            let shouldLog = lock.withLock { () -> Bool in defer { loggedResample = true }; return !loggedResample }
            if shouldLog { Self.logger.notice("Resampling \(String(describing: source)) audio from \(rate) Hz") }
            samples = PCM.resample(samples, channels: source.channelCount, from: rate, to: Double(Self.sampleRate))
        }
        let channels = source.channelCount
        let frames = samples.count / channels
        let start = pts.seconds
        let pieces = lock.withLock { () -> [AudioPiece] in
            if video == nil { noteAudioArrival(at: start) }
            return activePieces(hostStart: start, duration: Double(frames) / Double(Self.sampleRate))
        }
        guard !pieces.isEmpty else { return }
        queue.async { [self] in
            guard !closed, writerError == nil, let track = audioTracks[source] else { return }
            samples.withUnsafeBufferPointer { all in
                for piece in pieces {
                    let from = min(frames, max(0, piece.offset))
                    let to = min(frames, from + piece.frames)
                    guard to > from else { continue }
                    let slice = UnsafeBufferPointer(rebasing: all[(from * channels)..<(to * channels)])
                    track.write(slice, at: piece.position)
                }
            }
            flushAudio()
            checkWriter()
        }
    }

    // MARK: Timeline (call with `lock` held)

    /// Audio-only time zero: the first sound at or after `begin`, unless paused (then the resume).
    private func noteAudioArrival(at host: TimeInterval) {
        audioArrived = true
        guard zero == nil, let begin = beginTime, stopElapsed == nil else { return }
        if let pausedAt = pauseStartedAt, max(host, begin) >= pausedAt { return }
        zero = max(begin, host)
    }

    private func isInCompletedPause(_ host: TimeInterval) -> Bool {
        pauses.contains { host >= $0.start && host < $0.end }
    }

    /// Recording time of a host instant that is not inside a pause.
    private func unlockedTimeline(_ host: TimeInterval) -> TimeInterval {
        guard let zero else { return 0 }
        var paused: TimeInterval = 0
        for pause in pauses where pause.end <= host && pause.end > zero {
            paused += pause.end - max(pause.start, zero)
        }
        return max(0, host - zero - paused)
    }

    private func unlockedElapsed(now: TimeInterval) -> TimeInterval {
        if let stopElapsed { return stopElapsed }
        guard zero != nil else { return 0 }
        return unlockedTimeline(pauseStartedAt ?? now)
    }

    /// Nothing at or after this recording time is kept.
    private func unlockedCap() -> TimeInterval {
        min(stopElapsed ?? .infinity, limit ?? .infinity)
    }

    /// The parts of an audio buffer that fall inside the recording, as sample offsets into the
    /// buffer and sample positions in the recording.
    private func activePieces(hostStart: TimeInterval, duration: TimeInterval) -> [AudioPiece] {
        guard let zero, beginTime != nil, stopElapsed != 0 else { return [] }
        let rate = Double(Self.sampleRate)
        let hostEnd = hostStart + duration
        // Recording intervals in host time: from zero to the first pause, between pauses, and
        // from the last resume on (to the current pause, if any).
        var intervals: [(start: TimeInterval, end: TimeInterval)] = []
        var cursor = zero
        for pause in pauses where pause.end > zero {
            let pauseStart = max(pause.start, zero)
            if pauseStart > cursor { intervals.append((cursor, pauseStart)) }
            cursor = max(cursor, pause.end)
        }
        intervals.append((cursor, pauseStartedAt.map { max($0, cursor) } ?? .infinity))

        let cap = unlockedCap()
        var pieces: [AudioPiece] = []
        for interval in intervals {
            let start = max(hostStart, interval.start)
            let end = min(hostEnd, interval.end)
            guard end > start else { continue }
            let timeline = unlockedTimeline(start)
            let length = min(end - start, cap - timeline)
            guard length > 0 else { continue }
            pieces.append(AudioPiece(offset: Int(((start - hostStart) * rate).rounded()),
                                     frames: Int((length * rate).rounded()),
                                     position: Int64((timeline * rate).rounded())))
        }
        return pieces
    }

    private struct AudioPiece {
        let offset: Int
        let frames: Int
        let position: Int64
    }

    // MARK: Writer queue

    /// Places a frame on its frame slot, first repeating the previous frame over any empty slots.
    /// A frame whose slot is already taken (two frames within one slot, or a late one) is not
    /// pushed later, which would shift every following frame; it becomes the picture for the
    /// next free slot instead, unless a newer frame claims that slot first.
    private func writeFrame(_ pixelBuffer: CVPixelBuffer, at time: TimeInterval) {
        guard !closed, writerError == nil, let video else { return }
        let slot = Int64((time * Double(video.fps)).rounded())
        guard slot >= nextSlot else {
            lastFrame = pixelBuffer
            return
        }
        fillFrames(upTo: slot, waiting: false)
        append(pixelBuffer, slot: slot, waiting: false)
        lastFrame = pixelBuffer
        nextSlot = slot + 1
        checkWriter()
    }

    /// Repeats the last frame on every slot before `endSlot`.
    private func fillFrames(upTo endSlot: Int64, waiting: Bool) {
        guard let lastFrame else { return }
        while nextSlot < endSlot {
            append(lastFrame, slot: nextSlot, waiting: waiting)
            nextSlot += 1
        }
    }

    /// While recording, a frame the encoder cannot take right now is skipped (the previous one
    /// stays on screen a frame longer); when finishing, it waits.
    private func append(_ pixelBuffer: CVPixelBuffer, slot: Int64, waiting: Bool) {
        guard let video, let videoInput, let adaptor, writer.status == .writing else { return }
        if !videoInput.isReadyForMoreMediaData {
            guard waiting, waitUntilReady(videoInput) else {
                skippedFrames += 1
                return
            }
        }
        let time = CMTime(value: slot * 1000, timescale: CMTimeScale(video.fps * 1000))
        if !adaptor.append(pixelBuffer, withPresentationTime: time) { checkWriter() }
    }

    private func waitUntilReady(_ input: AVAssetWriterInput, timeout: TimeInterval = 10) -> Bool {
        let deadline = CACurrentMediaTime() + timeout
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing, CACurrentMediaTime() < deadline else { return false }
            usleep(2_000)
        }
        return true
    }

    private func flushAudio(waiting: Bool = false) {
        for track in audioTracks.values {
            track.flush { input in waiting ? waitUntilReady(input) : input.isReadyForMoreMediaData }
        }
    }

    /// Keeps the frame-slot fill up with the clock while the screen is static, so the encoder
    /// never has to catch up on a long stretch at once.
    private func startFillTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.fillToClock() }
        timer.resume()
        fillTimer = timer
    }

    private func fillToClock() {
        guard !closed, writerError == nil, let video else { return }
        let (elapsed, cap) = lock.withLock { (unlockedElapsed(now: CACurrentMediaTime()), unlockedCap()) }
        // Stay behind the clock by more than the capture latency, so a late frame still finds its slot.
        let target = min(elapsed - 0.15, cap)
        guard target > 0 else { return }
        fillFrames(upTo: Int64(floor(target * Double(video.fps))), waiting: false)
        checkWriter()
    }

    private func checkWriter() {
        if writerError == nil, writer.status == .failed {
            writerError = writer.error ?? PipelineError.cannotWrite
            Self.logger.error("Writing the recording failed: \(String(describing: self.writerError), privacy: .public)")
        }
    }

    private func finishOnQueue(end: TimeInterval, started: Bool) -> RecordingOutcome {
        fillTimer?.cancel()
        fillTimer = nil
        guard !closed else { return .nothingRecorded }
        closed = true
        checkWriter()
        if let writerError {
            cancelAndRemove()
            return .failed(writerError)
        }
        guard started, end > 0, video == nil || lastFrame != nil else {
            cancelAndRemove()
            return .nothingRecorded
        }

        let rate = Double(Self.sampleRate)
        flushAudio(waiting: true)
        for track in audioTracks.values {
            track.padSilence(to: Int64((end * rate).rounded()))
        }
        flushAudio(waiting: true)
        if let video {
            // Every slot that starts before the end; the last frame then lasts until the end.
            let slots = Int64(ceil(end * Double(video.fps) - 1e-6))
            fillFrames(upTo: slots, waiting: true)
        }
        checkWriter()
        if let writerError {
            cancelAndRemove()
            return .failed(writerError)
        }
        if skippedFrames > 0 { Self.logger.notice("Skipped \(self.skippedFrames) frames the encoder was too busy for") }
        videoInput?.markAsFinished()
        for track in audioTracks.values { track.input.markAsFinished() }
        writer.endSession(atSourceTime: CMTime(seconds: end, preferredTimescale: 48_000))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        lastFrame = nil
        guard writer.status == .completed else {
            let error = writer.error ?? PipelineError.cannotWrite
            try? FileManager.default.removeItem(at: url)
            return .failed(error)
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        return .saved(SavedRecording(url: url, format: format, byteCount: size, duration: end))
    }

    private func discardOnQueue() {
        fillTimer?.cancel()
        fillTimer = nil
        guard !closed else { return }
        closed = true
        cancelAndRemove()
    }

    private func cancelAndRemove() {
        if writer.status == .writing { writer.cancelWriting() }
        lastFrame = nil
        try? FileManager.default.removeItem(at: url)
    }
}

/// One PCM audio track of the intermediate movie. Writer queue only.
///
/// Samples are written back to back; `cursor` is the next sample position. Incoming audio
/// says where it belongs (`position`), and small disagreements (clock drift, rounding) are
/// absorbed; larger ones are fixed with silence or by dropping the overlap.
private final class AudioTrackWriter {
    let input: AVAssetWriterInput
    let channels: Int
    let sampleRate: Int
    private let formatDescription: CMAudioFormatDescription
    private(set) var cursor: Int64 = 0
    private var pending: [CMSampleBuffer] = []
    private var pendingFrames = 0
    /// 10 ms: well inside a video frame, and far beyond normal timestamp jitter.
    private var tolerance: Int64 { Int64(sampleRate / 100) }

    init(channels: Int, sampleRate: Int) throws {
        self.channels = channels
        self.sampleRate = sampleRate
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(2 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(2 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 16, mReserved: 0)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size,
            layout: &layout, magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &description)
        guard status == noErr, let description else { throw MovieRecordingPipeline.PipelineError.cannotWrite }
        formatDescription = description
        let layoutData = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVChannelLayoutKey: layoutData,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ], sourceFormatHint: description)
        input.expectsMediaDataInRealTime = true
    }

    /// Writes interleaved samples that belong at sample `position` of the recording.
    func write(_ samples: UnsafeBufferPointer<Float>, at position: Int64) {
        var frames = samples.count / channels
        var skip = 0
        if position > cursor + tolerance {
            padSilence(to: position)
        } else if position < cursor - tolerance {
            skip = Int(min(Int64(frames), cursor - position))
            frames -= skip
        }
        guard frames > 0 else { return }
        enqueue(UnsafeBufferPointer(rebasing: samples[(skip * channels)...]), frames: frames)
    }

    /// Appends silence until `cursor` reaches `position`.
    func padSilence(to position: Int64) {
        while cursor < position {
            let frames = Int(min(position - cursor, Int64(sampleRate)))
            let zeros = [Float](repeating: 0, count: frames * channels)
            zeros.withUnsafeBufferPointer { enqueue($0, frames: frames) }
        }
    }

    /// Appends what the input will take now; `ready` decides whether to wait for it.
    func flush(ready: (AVAssetWriterInput) -> Bool) {
        while let first = pending.first, ready(input) {
            if !input.append(first) { return }
            pending.removeFirst()
            pendingFrames -= first.numSamples
        }
    }

    private func enqueue(_ samples: UnsafeBufferPointer<Float>, frames: Int) {
        // A stalled writer must not grow memory without bound: past a minute, drop new audio.
        guard pendingFrames < sampleRate * 60, let buffer = makeBuffer(samples, frames: frames) else {
            cursor += Int64(frames)
            return
        }
        pending.append(buffer)
        pendingFrames += frames
        cursor += Int64(frames)
    }

    private func makeBuffer(_ samples: UnsafeBufferPointer<Float>, frames: Int) -> CMSampleBuffer? {
        let count = frames * channels
        let byteCount = count * 2
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let block else { return nil }
        var status: OSStatus = noErr
        var data: UnsafeMutablePointer<CChar>?
        status = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil,
                                             dataPointerOut: &data)
        guard status == noErr, let data else { return nil }
        data.withMemoryRebound(to: Int16.self, capacity: count) { out in
            for i in 0..<count {
                out[i] = Int16(max(-32_768, min(32_767, (samples[i] * 32_768).rounded())))
            }
        }
        var buffer: CMSampleBuffer?
        status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription,
            sampleCount: frames, presentationTimeStamp: CMTime(value: cursor, timescale: CMTimeScale(sampleRate)),
            packetDescriptions: nil, sampleBufferOut: &buffer)
        return status == noErr ? buffer : nil
    }
}

/// Audio levels for the recording meter. `add` runs on the capture queues, ticks on main.
private final class LevelMeter: @unchecked Sendable {
    private let sources: [MovieRecordingPipeline.AudioSource]
    // Guarded by `lock`.
    private let lock = NSLock()
    private var sumSquares: [MovieRecordingPipeline.AudioSource: Double] = [:]
    private var counts: [MovieRecordingPipeline.AudioSource: Int] = [:]
    private var storedHandler: ((Float) -> Void)?
    private var timer: DispatchSourceTimer?
    // Main queue only.
    private var shown: Float = 0

    init(sources: [MovieRecordingPipeline.AudioSource]) {
        self.sources = sources
    }

    var handler: ((Float) -> Void)? {
        get { lock.withLock { storedHandler } }
        set { lock.withLock { storedHandler = newValue } }
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0 / 15, repeating: 1.0 / 15, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.tick() }
        lock.withLock { self.timer = timer }
        timer.resume()
    }

    func stop() {
        let timer = lock.withLock { () -> DispatchSourceTimer? in
            defer { self.timer = nil; storedHandler = nil }
            return self.timer
        }
        timer?.cancel()
    }

    func add(_ samples: [Float], from source: MovieRecordingPipeline.AudioSource) {
        var sum: Double = 0
        for s in samples { sum += Double(s * s) }
        lock.withLock {
            sumSquares[source, default: 0] += sum
            counts[source, default: 0] += samples.count
        }
    }

    private func tick() {
        let (levels, handler) = lock.withLock { () -> ([Float], ((Float) -> Void)?) in
            let levels = sources.map { source -> Float in
                guard let n = counts[source], n > 0 else { return 0 }
                let rms = (sumSquares[source, default: 0] / Double(n)).squareRoot()
                let db = 20 * log10(max(rms, 1e-9))
                return Float(min(max((db + 50) / 50, 0), 1))
            }
            sumSquares.removeAll(keepingCapacity: true)
            counts.removeAll(keepingCapacity: true)
            return (levels, storedHandler)
        }
        // Rise at once, fall gently, like a VU meter.
        shown = max(levels.max() ?? 0, shown - 0.08)
        handler?(shown)
    }
}
