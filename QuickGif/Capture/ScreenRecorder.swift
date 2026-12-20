import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import os

/// Captures a screen region, and optionally the computer’s audio, with ScreenCaptureKit.
///
/// Three kinds of capture:
/// - GIF (`init(region:fps:scale:)`): frames are copied into `FrameBuffer`s and delivered via `onFrame`.
/// - Movie (`init(movieOf:fps:scale:capturesAudio:)`): the captured pixel buffers (4:2:0 video
///   range, Rec. 709 matrix) are handed over without a copy via `onVideoFrame`, and computer
///   audio, if asked for, via `onAudio`.
/// - Audio only (`audioOnly()`): computer audio via `onAudio`; no region, no frames.
///
/// Frames arrive on a private serial background queue, audio on another. The time passed
/// with each frame is the frame's presentation time in host-clock seconds (the same
/// clock as `CACurrentMediaTime()`), so callers can relate it to their own timestamps;
/// audio sample buffers carry host-clock presentation times too.
///
/// ScreenCaptureKit only delivers a new frame when the captured content changes, so
/// frames can be sparse while the screen is idle. Every `FrameBuffer` has exactly
/// the configured pixel size (`region.pixelSize(for: scale)`).
/// QuickGif's own windows, and its own sounds (review playback), are excluded from the capture.
/// Computer audio needs the same Screen Recording permission as the screen.
final class ScreenRecorder {
    enum RecorderError: Error, LocalizedError {
        case permissionDenied
        case displayNotFound
        case alreadyStarted
        var errorDescription: String? {
            switch self {
            case .permissionDenied: return "Screen Recording permission is required."
            case .displayNotFound: return "The selected display is no longer available."
            case .alreadyStarted: return "Recording has already started."
            }
        }
    }

    private enum Kind {
        case gif
        case movie(audio: Bool)
        case audioOnly

        var capturesAudio: Bool {
            switch self {
            case .gif: return false
            case .movie(let audio): return audio
            case .audioOnly: return true
            }
        }
    }

    /// The captured area; nil for an audio-only recorder.
    let region: CaptureRegion?
    let fps: Int
    let scale: CaptureScale
    private let kind: Kind
    /// Computer audio format: what ScreenCaptureKit is asked for (Float32, deinterleaved).
    static let audioSampleRate = 48_000
    static let audioChannelCount = 2

    /// GIF recorders: called on a background serial queue for every complete frame. Safe to change while capturing.
    var onFrame: ((FrameBuffer, TimeInterval) -> Void)? {
        get { lock.withLock { frameHandler } }
        set { lock.withLock { frameHandler = newValue } }
    }
    private var frameHandler: ((FrameBuffer, TimeInterval) -> Void)?

    /// Movie recorders: called on a background serial queue for every complete frame, with the
    /// captured pixel buffer itself (no copy). Safe to change while capturing.
    ///
    /// Setting a handler while capturing hands it the most recent frame straight away (with its
    /// original, earlier timestamp), so a new take on a static screen has a picture from 0:00
    /// without waiting for the screen to change. Holding on to a buffer keeps it out of
    /// ScreenCaptureKit’s small pool, so do not keep more than a couple.
    var onVideoFrame: ((CVPixelBuffer, TimeInterval) -> Void)? {
        get { lock.withLock { videoHandler } }
        set {
            let latest = lock.withLock { () -> (CVPixelBuffer, TimeInterval)? in
                videoHandler = newValue
                videoHandlerGeneration &+= 1
                return newValue == nil ? nil : latestVideoFrame
            }
            guard let latest else { return }
            let generation = lock.withLock { videoHandlerGeneration }
            outputQueue.async { [self] in
                let handler = lock.withLock { () -> ((CVPixelBuffer, TimeInterval) -> Void)? in
                    stopped || videoHandlerGeneration != generation ? nil : videoHandler
                }
                handler?(latest.0, latest.1)
            }
        }
    }
    private var videoHandler: ((CVPixelBuffer, TimeInterval) -> Void)?
    private var videoHandlerGeneration = 0
    private var latestVideoFrame: (CVPixelBuffer, TimeInterval)?

    /// Movie recorders with audio, and audio-only recorders: called on a background serial
    /// queue (not the frame queue) for every computer-audio sample buffer: 48 kHz, stereo,
    /// Float32, deinterleaved, host-clock timestamps. Safe to change while capturing.
    var onAudio: ((CMSampleBuffer) -> Void)? {
        get { lock.withLock { audioHandler } }
        set { lock.withLock { audioHandler = newValue } }
    }
    private var audioHandler: ((CMSampleBuffer) -> Void)?
    /// Called on the main queue if the stream stops unexpectedly (display disconnected, permission revoked…).
    var onError: ((Error) -> Void)?

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "QuickGif", category: "ScreenRecorder")

    private let outputQueue = DispatchQueue(label: "QuickGif.ScreenRecorder.output", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "QuickGif.ScreenRecorder.audio", qos: .userInitiated)
    private let lock = NSLock()
    // Guarded by `lock`.
    private var stream: SCStream?
    private var output: StreamOutput?
    private var started = false
    private var stopped = false
    private var errorReported = false
    private var loggedSizeMismatch = false

    /// A GIF recorder: BGRA frames copied into `FrameBuffer`s, no audio.
    init(region: CaptureRegion, fps: Int, scale: CaptureScale) {
        self.region = region
        self.fps = fps
        self.scale = scale
        self.kind = .gif
    }

    /// A movie recorder: frames via `onVideoFrame`, computer audio via `onAudio` if `capturesAudio`.
    init(movieOf region: CaptureRegion, fps: Int, scale: CaptureScale, capturesAudio: Bool) {
        self.region = region
        self.fps = fps
        self.scale = scale
        self.kind = .movie(audio: capturesAudio)
    }

    private init(audioOnly: ()) {
        self.region = nil
        self.fps = 1
        self.scale = .points
        self.kind = .audioOnly
    }

    /// Records the computer’s audio only (via `onAudio`). Captures the main display at a
    /// token size because ScreenCaptureKit always needs a video stream; those frames are ignored.
    static func audioOnly() -> ScreenRecorder {
        ScreenRecorder(audioOnly: ())
    }

    /// Starts capturing. Throws if permission is missing or the display is gone.
    func start() async throws {
        guard CGPreflightScreenCaptureAccess() else { throw RecorderError.permissionDenied }
        let wasStarted = lock.withLock { () -> Bool in
            defer { started = true }
            return started
        }
        guard !wasStarted else { throw RecorderError.alreadyStarted }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            if !CGPreflightScreenCaptureAccess() { throw RecorderError.permissionDenied }
            throw error
        }
        let wantedDisplay = region?.displayID ?? CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == wantedDisplay })
                ?? (region == nil ? content.displays.first : nil)
        else {
            throw RecorderError.displayNotFound
        }

        let filter: SCContentFilter
        if let bundleID = Bundle.main.bundleIdentifier,
           let ownApp = content.applications.first(where: { $0.bundleIdentifier == bundleID }) {
            filter = SCContentFilter(display: display, excludingApplications: [ownApp], exceptingWindows: [])
        } else {
            filter = SCContentFilter(display: display, excludingWindows: [])
        }

        let config = SCStreamConfiguration()
        let size: (width: Int, height: Int)
        if let region {
            size = region.pixelSize(for: scale)
            config.sourceRect = region.rectInDisplayCoordinates
            config.width = size.width
            config.height = size.height
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(fps, 1)))
            config.showsCursor = true
            config.backgroundColor = .black
            // Render from the full backing-resolution framebuffer; a 1x capture of a Retina
            // display is then an exact 2:1 downscale (smooth, no point-sampling artifacts).
            config.captureResolution = .best
            config.scalesToFit = true
            config.preservesAspectRatio = true
            config.shouldBeOpaque = true
        } else {
            // Audio only: the smallest, slowest video stream ScreenCaptureKit will run.
            size = (2, 2)
            config.width = size.width
            config.height = size.height
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.showsCursor = false
        }
        switch kind {
        case .gif:
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB
            config.queueDepth = 6
        case .movie:
            // What the H.264/HEVC encoder wants, so it neither converts nor copies.
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            config.colorSpaceName = CGColorSpace.sRGB
            // The encoder and the movie pipeline each hold a few frames; leave room so
            // ScreenCaptureKit does not run out of buffers.
            config.queueDepth = 8
        case .audioOnly:
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.queueDepth = 3
        }
        config.capturesAudio = kind.capturesAudio
        if kind.capturesAudio {
            config.sampleRate = Self.audioSampleRate
            config.channelCount = Self.audioChannelCount
            // Never record our own review playback (or any other sound QuickGif makes).
            config.excludesCurrentProcessAudio = true
        }

        let output = StreamOutput(recorder: self, width: size.width, height: size.height)
        let stream = SCStream(filter: filter, configuration: config, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: outputQueue)
        if kind.capturesAudio {
            try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: audioQueue)
        }

        let stoppedEarly = lock.withLock { () -> Bool in
            if !stopped {
                self.stream = stream
                self.output = output
            }
            return stopped
        }
        if stoppedEarly { output.release(); return }

        do {
            try await stream.startCapture()
        } catch {
            teardown()
            if !CGPreflightScreenCaptureAccess() { throw RecorderError.permissionDenied }
            throw error
        }
        // stop() raced with startCapture(); make sure the stream does not keep running.
        if isStopped {
            try? await stream.stopCapture()
            outputQueue.sync {}
            audioQueue.sync {}
            teardown()
        }
    }

    /// Stops capturing. Safe to call more than once. No frames are delivered after this returns.
    func stop() async {
        let (alreadyStopped, stream) = lock.withLock { () -> (Bool, SCStream?) in
            defer { stopped = true }
            return (stopped, self.stream)
        }
        guard !alreadyStopped else { return }

        if let stream {
            // Errors here mean the stream already stopped (or never started); nothing to do.
            try? await stream.stopCapture()
        }
        // Barrier: any frame or audio handler that began before `stopped` was set finishes now;
        // later handlers see `stopped` and return without calling the callbacks.
        outputQueue.sync {}
        audioQueue.sync {}
        teardown()
    }

    // MARK: - Private

    /// Drops the stream and breaks the recorder <-> output reference cycle.
    private func teardown() {
        let (stream, output) = lock.withLock { () -> (SCStream?, StreamOutput?) in
            stopped = true
            latestVideoFrame = nil
            defer { self.stream = nil; self.output = nil }
            return (self.stream, self.output)
        }
        if let stream, let output {
            try? stream.removeStreamOutput(output, type: .screen)
            if kind.capturesAudio { try? stream.removeStreamOutput(output, type: .audio) }
        }
        output?.release()
    }

    private var isStopped: Bool {
        lock.withLock { stopped }
    }

    /// Runs on `outputQueue`.
    fileprivate func handle(_ sampleBuffer: CMSampleBuffer, width: Int, height: Int) {
        switch kind {
        case .gif: handleGIFFrame(sampleBuffer, width: width, height: height)
        case .movie: handleMovieFrame(sampleBuffer, width: width, height: height)
        case .audioOnly: break
        }
    }

    /// Runs on `audioQueue`.
    fileprivate func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid, sampleBuffer.numSamples > 0 else { return }
        let handler = lock.withLock { stopped ? nil : audioHandler }
        handler?(sampleBuffer)
    }

    /// The complete frame's pixel buffer, or nil for idle/blank/partial frames.
    private static func completeFrame(_ sampleBuffer: CMSampleBuffer) -> CVPixelBuffer? {
        guard sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete
        else { return nil }
        return CMSampleBufferGetImageBuffer(sampleBuffer)
    }

    /// Runs on `outputQueue`. Hands the buffer over as is; the movie encoder scales it if
    /// ScreenCaptureKit ever delivers a different size than configured.
    private func handleMovieFrame(_ sampleBuffer: CMSampleBuffer, width: Int, height: Int) {
        guard !isStopped, let pixelBuffer = Self.completeFrame(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        if srcWidth != width || srcHeight != height {
            let shouldLog = lock.withLock { () -> Bool in
                defer { loggedSizeMismatch = true }
                return !loggedSizeMismatch
            }
            if shouldLog {
                Self.logger.notice("Captured buffer is \(srcWidth)x\(srcHeight), expected \(width)x\(height); the encoder will scale it")
            }
        }
        let handler = lock.withLock { () -> ((CVPixelBuffer, TimeInterval) -> Void)? in
            guard !stopped else { return nil }
            latestVideoFrame = (pixelBuffer, time)
            return videoHandler
        }
        handler?(pixelBuffer, time)
    }

    /// Runs on `outputQueue`.
    private func handleGIFFrame(_ sampleBuffer: CMSampleBuffer, width: Int, height: Int) {
        guard !isStopped, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        let frame: FrameBuffer? = {
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
            let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
            let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

            if srcWidth == width && srcHeight == height {
                let data = Data(bytes: base, count: srcBytesPerRow * srcHeight)
                return FrameBuffer(width: width, height: height, bytesPerRow: srcBytesPerRow, pixels: data)
            }

            let shouldLog = lock.withLock { () -> Bool in
                defer { loggedSizeMismatch = true }
                return !loggedSizeMismatch
            }
            if shouldLog {
                Self.logger.notice("Captured buffer is \(srcWidth)x\(srcHeight), expected \(width)x\(height); cropping/padding to the configured size")
            }

            // Copy the overlapping area into an exactly-sized buffer, padded with opaque black.
            let dstBytesPerRow = width * 4
            var data = Data(count: dstBytesPerRow * height)
            let copyRows = min(height, srcHeight)
            let copyBytes = min(width, srcWidth) * 4
            data.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                let d = dst.bindMemory(to: UInt32.self)
                d.initialize(repeating: UInt32(0xFF00_0000).littleEndian) // B=0 G=0 R=0 A=255
                guard let dstBase = dst.baseAddress else { return }
                for y in 0..<copyRows {
                    memcpy(dstBase + y * dstBytesPerRow, base + y * srcBytesPerRow, copyBytes)
                }
            }
            return FrameBuffer(width: width, height: height, bytesPerRow: dstBytesPerRow, pixels: data)
        }()

        guard let frame, !isStopped else { return }
        onFrame?(frame, time)
    }

    fileprivate func streamDidStop(with error: Error) {
        let shouldReport = lock.withLock { () -> Bool in
            defer { errorReported = true }
            return !errorReported && !stopped
        }
        guard shouldReport else { return }
        DispatchQueue.main.async { [self] in
            onError?(error)
            // The stream is dead; release it and break the retain cycle.
            outputQueue.async { self.teardown() }
        }
    }
}

/// Receives ScreenCaptureKit callbacks. Holds the recorder strongly while capturing so
/// the recorder stays alive even if the caller drops its reference; `release()` breaks
/// that cycle on stop or failure.
private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var recorder: ScreenRecorder?
    private let width: Int
    private let height: Int

    init(recorder: ScreenRecorder, width: Int, height: Int) {
        self.recorder = recorder
        self.width = width
        self.height = height
    }

    func release() {
        lock.withLock { recorder = nil }
    }

    private var current: ScreenRecorder? {
        lock.withLock { recorder }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .screen {
            current?.handle(sampleBuffer, width: width, height: height)
        } else if type == .audio {
            current?.handleAudio(sampleBuffer)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        current?.streamDidStop(with: error)
    }
}
