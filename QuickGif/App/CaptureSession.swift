import AppKit
import QuartzCore

/// The recorders and pipeline of one take, for any format: how it is started, restarted,
/// stopped or thrown away. `SessionController` decides *when*; this type knows *how*, so the
/// state machine has no per-format branches.
///
/// - GIF: one `ScreenRecorder` feeding a `RecordingPipeline`.
/// - MP4: a movie `ScreenRecorder` (with computer audio if asked) and, if the microphone is on,
///   a `MicrophoneRecorder`, both feeding a `MovieRecordingPipeline`.
/// - MP3: `ScreenRecorder.audioOnly()` for computer audio and/or a `MicrophoneRecorder`.
@MainActor
final class CaptureSession {
    let format: OutputFormat
    /// The recorded area; nil for audio only.
    let region: CaptureRegion?
    /// The display the recording's controls, notices and review window belong to.
    let displayID: CGDirectDisplayID?
    /// Looked up each time, not kept: a display unplugged since the take started gives nil,
    /// and callers fall back to the main screen.
    var screen: NSScreen? { NSScreen.withDisplayID(displayID) }
    let limit: TimeInterval?
    /// Where the finished recording goes.
    let destination: URL
    /// The take opens in the review window before it is saved to `destination`.
    let reviews: Bool
    /// The take records sound, so the controls show a level meter.
    let hasAudio: Bool

    private(set) var pipeline: CapturePipeline
    private let screenRecorder: ScreenRecorder?
    private let microphone: MicrophoneRecorder?
    private var startTask: Task<Void, Error>?
    private var isDiscarded = false

    /// Input level, 0…1, on the main queue about 15 times a second. Only for takes with sound.
    var onLevel: ((Float) -> Void)? {
        didSet { (pipeline as? MovieRecordingPipeline)?.onLevel = onLevel }
    }
    /// A recorder stopped on its own (display gone, microphone unplugged…). Main queue.
    var onRecorderError: ((Error) -> Void)?

    /// Creates the pipeline and recorders without starting anything.
    /// Throws if the output file cannot be created or there is nothing to record.
    init(format: OutputFormat, region: CaptureRegion?, screen: NSScreen?, options: RecordingOptions) throws {
        self.format = format
        self.region = region
        displayID = region?.displayID ?? screen?.displayID
        limit = options.maxDuration.seconds.map(TimeInterval.init)
        destination = options.resolvedOutputURL(for: format)
        reviews = options.reviewBeforeSaving

        let sources = options.usableAudioSources(for: format)
        hasAudio = !sources.isEmpty
        // GIFs are written where they go unless reviewed; movies always go through a temporary
        // QuickTime file that `MovieExporter` turns into the final MP4 or MP3.
        let url: URL
        if format == .gif {
            url = reviews ? Self.temporaryURL(extension: "gif") : destination
        } else {
            url = Self.temporaryURL(extension: "mov")
        }

        switch format {
        case .gif:
            guard let region else { throw ScreenRecorder.RecorderError.displayNotFound }
            let scale = options.scale(for: .gif)
            let size = region.pixelSize(for: scale)
            let gif = try RecordingPipeline(url: url, width: size.width, height: size.height, limit: limit)
            let recorder = ScreenRecorder(region: region, fps: options.fps(for: .gif), scale: scale)
            recorder.onFrame = gif.append
            pipeline = gif
            screenRecorder = recorder
            microphone = nil
        case .mp4, .mp3:
            var video: MovieRecordingPipeline.VideoSpec?
            var recorder: ScreenRecorder?
            if format == .mp4 {
                guard let region else { throw ScreenRecorder.RecorderError.displayNotFound }
                let scale = options.scale(for: .mp4)
                let fps = options.fps(for: .mp4)
                let size = region.pixelSize(for: scale)
                video = .init(width: size.width, height: size.height, fps: fps)
                recorder = ScreenRecorder(movieOf: region, fps: fps, scale: scale, capturesAudio: sources.systemAudio)
            } else if sources.systemAudio {
                recorder = ScreenRecorder.audioOnly()
            }
            let movie = try MovieRecordingPipeline(url: url, video: video, audio: sources, limit: limit)
            let mic = sources.microphone ? MicrophoneRecorder() : nil
            movie.connect(screen: recorder, microphone: mic)
            pipeline = movie
            screenRecorder = recorder
            microphone = mic
        }

        let report: (Error) -> Void = { [weak self] error in self?.onRecorderError?(error) }
        screenRecorder?.onError = report
        microphone?.onError = report
    }

    /// Starts every recorder at once. Throws the first failure; call `discard` then.
    func start() async throws {
        let screen = screenRecorder, microphone = microphone
        let task = Task {
            try await withThrowingTaskGroup(of: Void.self) { group in
                if let screen { group.addTask { try await screen.start() } }
                if let microphone { group.addTask { try await microphone.start() } }
                try await group.waitForAll()
            }
        }
        startTask = task
        try await task.value
    }

    func begin(at hostTime: TimeInterval) { pipeline.begin(at: hostTime) }
    func setPaused(_ paused: Bool) { pipeline.setPaused(paused) }
    func elapsed() -> TimeInterval { pipeline.elapsed() }

    /// Throws the current take away and starts a new one in the same file from now.
    /// The recorders keep running, so there is no startup gap. On failure, call `discard`.
    func restart() throws {
        let old = pipeline
        // From here until the new pipeline exists, the old one is already gone.
        isDiscarded = true
        if let gif = old as? RecordingPipeline {
            screenRecorder?.onFrame = nil
            gif.discard(wait: true)
            guard let region else { throw ScreenRecorder.RecorderError.displayNotFound }
            let size = region.pixelSize(for: screenRecorder?.scale ?? .points)
            let next = try RecordingPipeline(url: gif.url, width: size.width, height: size.height, limit: limit)
            screenRecorder?.onFrame = next.append
            pipeline = next
        } else if let movie = old as? MovieRecordingPipeline {
            MovieRecordingPipeline.disconnect(screen: screenRecorder, microphone: microphone)
            movie.discard(wait: true)
            let sources = AudioSources(systemAudio: movie.audioSources.contains(.system),
                                       microphone: movie.audioSources.contains(.microphone))
            let next = try MovieRecordingPipeline(url: movie.url, video: movie.video, audio: sources, limit: limit)
            next.connect(screen: screenRecorder, microphone: microphone)
            next.onLevel = onLevel
            pipeline = next
        }
        isDiscarded = false
        pipeline.begin(at: CACurrentMediaTime())
    }

    /// Freezes the clock now, then stops the recorders and closes the file.
    func stop() -> Task<RecordingOutcome, Never> {
        let duration = pipeline.stop()
        let pipeline = pipeline, screen = screenRecorder, microphone = microphone
        return Task {
            await screen?.stop()
            await microphone?.stop()
            return await pipeline.finish(at: duration)
        }
    }

    /// Abandons the take (cancelled countdown, failed start) and stops the recorders.
    /// `completion` runs once they have stopped.
    func discard(then completion: (() -> Void)? = nil) {
        if !isDiscarded {
            isDiscarded = true
            pipeline.discard()
        }
        let task = startTask, screen = screenRecorder, microphone = microphone
        Task { @MainActor in
            _ = try? await task?.value
            await screen?.stop()
            await microphone?.stop()
            completion?()
        }
    }

    /// A fresh file in QuickGif's temporary folder.
    private static func temporaryURL(extension ext: String) -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("QuickGif", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    }
}

extension RecordingOptions {
    /// The sounds a recording in `format` actually captures: the saved choice, minus the
    /// microphone while access to it is not granted (it would only fail at start).
    func usableAudioSources(for format: OutputFormat) -> AudioSources {
        var sources = audioSources(for: format)
        if sources.microphone, MicrophonePermission.status != .granted { sources.microphone = false }
        return sources
    }
}

extension NSScreen {
    /// The display's Core Graphics ID.
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) }
    }

    /// The connected screen with this ID; nil if it has gone (or `id` is nil).
    static func withDisplayID(_ id: CGDirectDisplayID?) -> NSScreen? {
        guard let id else { return nil }
        return screens.first { $0.displayID == id }
    }
}
