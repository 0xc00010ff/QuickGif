import AVFoundation
import os

/// Saves a finished MP4 or MP3 recording (an intermediate movie from `MovieRecordingPipeline`)
/// to its destination, optionally keeping only part of it. The movie counterpart of `GIFTrimmer.save`.
///
/// - MP4: the video, plus all audio tracks mixed into one stereo AAC track (160 kbit/s), with
///   the index at the front (fast start, plays while downloading). When the start is kept, the
///   video is copied as is (fast, no quality loss; an end trim cuts after any frame because
///   the recording has no B-frames). A trimmed start re-encodes the video at the recording’s
///   settings so the cut is frame-accurate everywhere, not just in players that honour edit lists.
/// - MP3: all audio tracks mixed to stereo, 48 kHz, 192 kbit/s CBR.
enum MovieExporter {
    enum ExportError: Error, LocalizedError {
        case unreadable
        case noVideo
        case noAudio
        case unsupportedFormat
        case cannotWrite

        var errorDescription: String? {
            switch self {
            case .unreadable: return "The recording could not be read."
            case .noVideo: return "The recording has no video."
            case .noAudio: return "The recording has no sound."
            case .unsupportedFormat: return "This recording can’t be saved in that format."
            case .cannotWrite: return "The file couldn’t be written."
            }
        }
    }

    static let aacBitrate = 160_000
    static let mp3Bitrate = 192

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "QuickGif", category: "MovieExporter")

    /// Writes `source` as `format` to `destination` (or the next free name beside it) and removes
    /// `source`. `range` is the part to keep, in seconds from the start of the recording; nil
    /// keeps everything. Synchronous: call it from a background task. `progress` (0…1) may be
    /// called on any thread. On failure nothing is left at the destination and `source` is kept.
    static func save(_ source: URL, to destination: URL, format: OutputFormat,
                     keeping range: ClosedRange<TimeInterval>? = nil,
                     progress: ((Double) -> Void)? = nil) throws -> SavedRecording {
        guard format == .mp4 || format == .mp3 else { throw ExportError.unsupportedFormat }
        let fm = FileManager.default
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let info = try blocking { () async throws -> (CMTime, [AVAssetTrack], [AVAssetTrack]) in
            (try await asset.load(.duration),
             try await asset.loadTracks(withMediaType: .video),
             try await asset.loadTracks(withMediaType: .audio))
        }
        let (duration, videoTracks, audioTracks) = info

        // The kept range, on a 48 kHz grid (exact for audio; well under a frame for video).
        let total = max(0, duration.seconds)
        var lower = min(max(range?.lowerBound ?? 0, 0), total)
        // A start within half a 60 fps frame of 0 is 0: the video is then copied, not re-encoded.
        if lower < 0.008 { lower = 0 }
        let upper = min(max(range?.upperBound ?? total, lower), total)
        let start = CMTime(value: CMTimeValue((lower * 48_000).rounded()), timescale: 48_000)
        let end = CMTime(value: CMTimeValue((upper * 48_000).rounded()), timescale: 48_000)
        let kept = CMTimeRange(start: start, end: end)
        guard kept.duration.seconds > 0 else { throw ExportError.unreadable }

        // Encode next to the destination (same volume), then move into place in one step.
        let folder = destination.deletingLastPathComponent()
        let scratch = (try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                   appropriateFor: folder, create: true))
            ?? fm.temporaryDirectory.appendingPathComponent("QuickGif-\(UUID().uuidString)")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let output = scratch.appendingPathComponent(destination.lastPathComponent)

        switch format {
        case .mp4:
            guard let video = videoTracks.first else { throw ExportError.noVideo }
            try writeMP4(asset: asset, video: video, audio: audioTracks, range: kept, to: output, progress: progress)
        default:
            guard !audioTracks.isEmpty else { throw ExportError.noAudio }
            try writeMP3(asset: asset, audio: audioTracks, range: kept, to: output, progress: progress)
        }

        let saved = destination.deduplicated()
        try fm.moveItem(at: output, to: saved)
        try? fm.removeItem(at: source)
        progress?(1)
        let size = (try? fm.attributesOfItem(atPath: saved.path)[.size] as? Int) ?? 0
        return SavedRecording(url: saved, format: format, byteCount: size, duration: kept.duration.seconds)
    }

    // MARK: MP4

    private static func writeMP4(asset: AVAsset, video: AVAssetTrack, audio: [AVAssetTrack], range: CMTimeRange,
                                 to url: URL, progress: ((Double) -> Void)?) throws {
        let (formats, naturalSize, nominalRate) = try blocking {
            try await video.load(.formatDescriptions, .naturalSize, .nominalFrameRate)
        }
        guard let videoFormat = formats.first else { throw ExportError.unreadable }
        let fps = nominalRate > 0 ? Int(nominalRate.rounded()) : 30
        // Copy the video unless the start moves.
        let passthrough = range.start == .zero

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let videoOutput = AVAssetReaderTrackOutput(track: video, outputSettings: passthrough ? nil : [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw ExportError.unreadable }
        reader.add(videoOutput)
        let mix = audio.isEmpty ? nil : try MixedAudioReader(reader: reader, tracks: audio, range: range)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let videoInput: AVAssetWriterInput
        if passthrough {
            videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        } else {
            let codec: AVVideoCodecType = videoFormat.mediaSubType == .hevc ? .hevc : .h264
            videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: VideoEncoding.outputSettings(
                width: Int(naturalSize.width), height: Int(naturalSize.height), fps: fps, codec: codec))
        }
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw ExportError.cannotWrite }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        var pcmFormat: CMAudioFormatDescription?
        if mix != nil {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: MixedAudioReader.sampleRate,
                AVNumberOfChannelsKey: MixedAudioReader.channels,
                AVEncoderBitRateKey: aacBitrate,
                AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
            ])
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw ExportError.cannotWrite }
            writer.add(input)
            audioInput = input
            pcmFormat = try makeFloatFormat()
        }

        guard reader.startReading() else { throw reader.error ?? ExportError.unreadable }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? ExportError.cannotWrite
        }
        writer.startSession(atSourceTime: .zero)

        let total = max(range.duration.seconds, 0.001)
        let tracker = ProgressTracker(parts: audioInput == nil ? 1 : 2, report: progress)
        let job = ExportJob(parts: audioInput == nil ? 1 : 2, reader: reader)
        let videoQueue = DispatchQueue(label: "QuickGif.export.video")
        let audioQueue = DispatchQueue(label: "QuickGif.export.audio")
        #if DEBUG
        let fault = debugFault
        #endif

        /// An append failed: the writer says why, or it was cancelled.
        func appendFailed() -> Error { writer.error ?? ExportError.cannotWrite }
        /// Checked before every step: a dead writer or reader ends the whole export.
        func stopIfBroken() -> Bool {
            if job.hasFailed { return true }
            if writer.status == .failed || writer.status == .cancelled { job.fail(appendFailed()); return true }
            if reader.status == .failed || reader.status == .cancelled {
                job.fail(reader.error ?? ExportError.unreadable)
                return true
            }
            return false
        }

        // Video: copy or re-encode, shifted so the kept range starts at 0. When re-encoding,
        // the frame on screen at the cut point is the first frame, at 0.
        var heldFirst: CMSampleBuffer?
        var lastTime = CMTime.negativeInfinity
        var videoAppends = 0
        videoInput.requestMediaDataWhenReady(on: videoQueue) {
            let appendVideo: (CMSampleBuffer) -> Bool = { buffer in
                #if DEBUG
                if case .some(let f) = fault, f.part == 0, videoAppends == f.after { injectFault(f, writer, reader) }
                #endif
                videoAppends += 1
                guard videoInput.append(buffer) else { job.fail(appendFailed()); return false }
                return true
            }
            while videoInput.isReadyForMoreMediaData {
                if stopIfBroken() { return }
                guard let buffer = videoOutput.copyNextSampleBuffer() else {
                    if stopIfBroken() { return }
                    if let held = heldFirst {
                        heldFirst = nil
                        guard let shifted = retimed(held, to: .zero), appendVideo(shifted) else {
                            job.fail(ExportError.cannotWrite)
                            return
                        }
                    }
                    if job.complete(0, finish: { videoInput.markAsFinished() }) { tracker.update(0, 1) }
                    return
                }
                if passthrough {
                    guard CMSampleBufferGetNumSamples(buffer) > 0 else { continue }
                    guard appendVideo(buffer) else { return }
                    tracker.update(0, CMSampleBufferGetPresentationTimeStamp(buffer).seconds / total)
                    continue
                }
                guard CMSampleBufferGetImageBuffer(buffer) != nil else { continue }
                let pts = CMSampleBufferGetPresentationTimeStamp(buffer) - range.start
                if pts <= .zero {
                    heldFirst = buffer
                    continue
                }
                if let held = heldFirst {
                    heldFirst = nil
                    guard let shifted = retimed(held, to: .zero), appendVideo(shifted) else { return }
                    lastTime = .zero
                }
                guard pts > lastTime, let shifted = retimed(buffer, to: pts) else { continue }
                guard appendVideo(shifted) else { return }
                lastTime = pts
                tracker.update(0, pts.seconds / total)
            }
        }

        if let audioInput, let mix, let pcmFormat {
            var audioAppends = 0
            audioInput.requestMediaDataWhenReady(on: audioQueue) {
                while audioInput.isReadyForMoreMediaData {
                    if stopIfBroken() { return }
                    do {
                        let position = mix.producedFrames
                        guard let chunk = try mix.next(reader: reader) else {
                            if job.complete(1, finish: { audioInput.markAsFinished() }) { tracker.update(1, 1) }
                            return
                        }
                        guard let buffer = makeSampleBuffer(chunk, format: pcmFormat, at: position) else {
                            throw ExportError.cannotWrite
                        }
                        #if DEBUG
                        if case .some(let f) = fault, f.part == 1, audioAppends == f.after { injectFault(f, writer, reader) }
                        #endif
                        audioAppends += 1
                        guard audioInput.append(buffer) else { throw appendFailed() }
                        tracker.update(1, Double(mix.producedFrames) / Double(max(mix.totalFrames, 1)))
                    } catch {
                        job.fail(error)
                        return
                    }
                }
            }
        }

        // AVFoundation is not obliged to call an idle input’s block again once the writer has
        // failed, so the wait also watches the writer and reader itself.
        while !job.wait(timeout: 0.25) {
            _ = stopIfBroken()
        }
        // A block may still be running its last step; let it notice the failure and return
        // before the writer is cancelled or finished underneath it.
        videoQueue.sync {}
        audioQueue.sync {}
        if let error = job.error {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        writer.endSession(atSourceTime: range.duration)
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        reader.cancelReading()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: url)
            throw writer.error ?? ExportError.cannotWrite
        }
    }

    // MARK: MP3

    private static func writeMP3(asset: AVAsset, audio: [AVAssetTrack], range: CMTimeRange, to url: URL,
                                 progress: ((Double) -> Void)?) throws {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let mix = try MixedAudioReader(reader: reader, tracks: audio, range: range)
        // An empty MP3 is unreadable; never start one.
        guard mix.totalFrames > 0 else { throw ExportError.noAudio }
        guard reader.startReading() else { throw reader.error ?? ExportError.unreadable }
        defer { reader.cancelReading() }

        let writer = try MP3FileWriter(url: url, sampleRate: MixedAudioReader.sampleRate,
                                       channels: MixedAudioReader.channels, bitrate: mp3Bitrate)
        do {
            var lastReported = 0.0
            var chunks = 0
            while let chunk = try mix.next(reader: reader) {
                #if DEBUG
                if let f = debugFault, f.part == 1, chunks == f.after {
                    if f.kind == .reader { reader.cancelReading() } else { throw MP3FileWriter.WriterError.encodingFailed }
                }
                #endif
                chunks += 1
                try chunk.withUnsafeBufferPointer { try writer.append($0) }
                let fraction = Double(mix.producedFrames) / Double(mix.totalFrames)
                if fraction - lastReported >= 0.01 {
                    lastReported = fraction
                    progress?(fraction * 0.99)
                }
            }
            try writer.finish()
        } catch {
            // Deletes the partial file (a finished one is removed with the scratch folder).
            writer.cancel()
            throw error
        }
    }

    // MARK: Helpers

    private static func makeFloatFormat() throws -> CMAudioFormatDescription {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(MixedAudioReader.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * MixedAudioReader.channels), mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * MixedAudioReader.channels),
            mChannelsPerFrame: UInt32(MixedAudioReader.channels), mBitsPerChannel: 32, mReserved: 0)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size,
            layout: &layout, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        guard status == noErr, let description else { throw ExportError.cannotWrite }
        return description
    }

    /// A sample buffer holding interleaved Float32 stereo `samples`, starting at sample `position`.
    private static func makeSampleBuffer(_ samples: [Float], format: CMAudioFormatDescription, at position: Int) -> CMSampleBuffer? {
        let frames = samples.count / MixedAudioReader.channels
        let byteCount = samples.count * 4
        guard frames > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = samples.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: byteCount)
        }
        guard copied == noErr else { return nil }
        var buffer: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: frames,
            presentationTimeStamp: CMTime(value: CMTimeValue(position), timescale: CMTimeScale(MixedAudioReader.sampleRate)),
            packetDescriptions: nil, sampleBufferOut: &buffer)
        return status == noErr ? buffer : nil
    }

    /// The same frame with a new presentation time (decoded frames have no decode time to keep).
    private static func retimed(_ buffer: CMSampleBuffer, to time: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(buffer),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: buffer,
                                                           sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                                           sampleBufferOut: &copy)
        return status == noErr ? copy : nil
    }

    /// Runs async AVFoundation loading from synchronous code. The work runs on its own task;
    /// the calling thread just waits.
    private static func blocking<T>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let result = Atomic<Result<T, Error>?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            do { result.set(.success(try await work())) } catch { result.set(.failure(error)) }
            done.signal()
        }
        done.wait()
        do {
            return try result.value!.get()
        } catch {
            logger.error("Loading the recording failed: \(error.localizedDescription, privacy: .public)")
            throw ExportError.unreadable
        }
    }
}

/// Ends an MP4 export exactly once per part, whichever way it ends.
///
/// Each part (0 video, 1 audio) is either completed by its own block (after `markAsFinished`)
/// or, when anything fails, ended on its behalf by `fail`; a part is never ended twice. The
/// first error wins, and failing cancels the reader so the other part’s reads end at once.
private final class ExportJob: @unchecked Sendable {
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var ended: [Bool]
    private var firstError: Error?
    private let reader: AVAssetReader

    init(parts: Int, reader: AVAssetReader) {
        ended = [Bool](repeating: false, count: parts)
        self.reader = reader
        for _ in 0..<parts { group.enter() }
    }

    var error: Error? { lock.withLock { firstError } }
    var hasFailed: Bool { error != nil }

    /// The part finished normally. Runs `finish` and returns true unless the part was already
    /// ended (by a failure elsewhere), in which case nothing happens.
    func complete(_ part: Int, finish: () -> Void) -> Bool {
        let mine = lock.withLock { () -> Bool in
            guard firstError == nil, !ended[part] else { return false }
            ended[part] = true
            return true
        }
        guard mine else { return false }
        finish()
        group.leave()
        return true
    }

    /// Ends every part that has not ended yet.
    func fail(_ error: Error) {
        let toLeave = lock.withLock { () -> Int in
            if firstError == nil { firstError = error }
            let open = ended.filter { !$0 }.count
            ended = ended.map { _ in true }
            return open
        }
        guard toLeave > 0 else { return }
        reader.cancelReading()
        for _ in 0..<toLeave { group.leave() }
    }

    /// True once every part has ended.
    func wait(timeout: TimeInterval) -> Bool {
        group.wait(timeout: .now() + timeout) == .success
    }
}

#if DEBUG
extension MovieExporter {
    /// Self-test only: make the next export fail partway. `part` 0 is video, 1 audio (MP3: the
    /// only part); the fault strikes before append number `after` of that part.
    struct DebugFault {
        enum Kind { case writer, reader }
        var kind: Kind
        var part: Int
        var after: Int
    }
    static var debugFault: DebugFault?

    fileprivate static func injectFault(_ fault: DebugFault, _ writer: AVAssetWriter, _ reader: AVAssetReader) {
        switch fault.kind {
        case .writer: writer.cancelWriting()
        case .reader: reader.cancelReading()
        }
    }
}
#endif

/// A value behind a lock, for state shared between export queues.
private final class Atomic<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}

/// Combines the progress of the export’s parts (video, audio) into one 0…0.99 figure; 1 is
/// reported once the file is in place. Reports at most every 1%.
private final class ProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [Double]
    private var reported = -1.0
    private let report: ((Double) -> Void)?

    init(parts: Int, report: ((Double) -> Void)?) {
        self.parts = [Double](repeating: 0, count: parts)
        self.report = report
    }

    func update(_ part: Int, _ value: Double) {
        guard part < parts.count, let report else { return }
        let overall = lock.withLock { () -> Double? in
            parts[part] = min(max(value, parts[part]), 1)
            let overall = (parts.min() ?? 0) * 0.99
            guard overall - reported >= 0.01 else { return nil }
            reported = overall
            return overall
        }
        if let overall { report(overall) }
    }
}
