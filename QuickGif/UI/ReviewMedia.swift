import AVFoundation
import CoreGraphics

/// The three kinds of recording the review window handles. Everything that differs between
/// them (layout, loading, saving, wording) is decided here or in their `ReviewMedia`, so the
/// views and the model never ask which format they are showing.
enum ReviewKind {
    /// A GIF, previewed frame by frame from the file itself.
    case gif
    /// An MP4 screen recording, perhaps with sound, previewed with AVPlayer.
    case movie
    /// Sound only, saved as MP3: a waveform instead of a preview.
    case audio

    init(format: OutputFormat) {
        switch format {
        case .gif: self = .gif
        case .mp4: self = .movie
        case .mp3: self = .audio
        }
    }

    var hasPreview: Bool { self != .audio }

    /// Whether the strip shows the sound rather than frames.
    var showsWaveform: Bool { self == .audio }

    /// Height of the trim strip’s track. The waveform is the whole window, so it gets more room.
    var trackHeight: CGFloat { self == .audio ? 84 : 44 }

    var loadingText: String { self == .audio ? "Reading the sound…" : "Loading frames…" }

    /// The size of the saved file before the recording has been read (or when it can’t be):
    /// a GIF is saved as is; an MP3’s size follows from its duration; an MP4’s isn’t known.
    func untrimmedSize(recordedBytes: Int, duration: TimeInterval) -> (bytes: Int, isExact: Bool)? {
        switch self {
        case .gif: return (recordedBytes, true)
        case .movie: return nil
        case .audio: return (MP3Size.bytes(duration: duration), false)
        }
    }

    /// Reads the recording for review. Throws if it can’t be previewed.
    @MainActor
    func load(_ recording: SavedRecording, maxPixelSize: Int) async throws -> ReviewMedia {
        switch self {
        case .gif: return try await GIFReviewMedia.load(recording.url, recordedBytes: recording.byteCount,
                                                     maxPixelSize: maxPixelSize)
        case .movie, .audio: return try await AVReviewMedia.load(recording.url, kind: self)
        }
    }

    /// Puts the recording at `destination` (or the next free name beside it), keeping `cut`
    /// (everything when nil), and removes `source`. Synchronous: call it off the main thread.
    func save(_ source: URL, to destination: URL, format: OutputFormat, cut: ReviewCut?,
              untrimmedDuration: TimeInterval, progress: @escaping (Double) -> Void) throws -> SavedRecording {
        switch (self, cut) {
        case (.gif, .frames(let timeline, let frames)?):
            return try GIFTrimmer.save(source, to: destination, cut: (timeline, frames),
                                       untrimmedDuration: untrimmedDuration, progress: progress)
        case (.gif, _):
            return try GIFTrimmer.save(source, to: destination, cut: nil, untrimmedDuration: untrimmedDuration,
                                       progress: progress)
        case (.movie, .times(let range)?), (.audio, .times(let range)?):
            return try MovieExporter.save(source, to: destination, format: format, keeping: range, progress: progress)
        case (.movie, _), (.audio, _):
            return try MovieExporter.save(source, to: destination, format: format, keeping: nil, progress: progress)
        }
    }
}

/// What to keep when saving: a GIF keeps whole frames, a movie a span of time.
enum ReviewCut {
    case frames(GIFTimeline, ClosedRange<Int>)
    case times(ClosedRange<TimeInterval>)
}

/// What the trim strip shows behind the handles.
enum StripContent {
    case thumbnails([CGImage])
    /// Peak levels (0…1), evenly spread over the recording.
    case waveform([Float])
}

/// A loaded recording: where the trim handles may stop, playback, the strip, the size estimate.
@MainActor
protocol ReviewMedia: AnyObject {
    var grid: TrimGrid { get }

    /// Silent media plays at once and loops, like a GIF. Media with sound waits to be asked,
    /// plays the kept range once and goes back to its start: sound that starts or repeats by
    /// itself is rude.
    var loops: Bool { get }

    /// The player whose video layer is the preview, if the preview is a movie.
    var videoPlayer: AVPlayer? { get }

    /// Called with each new preview frame, if the preview is made of decoded images.
    var onImage: ((CGImage) -> Void)? { get set }

    /// Shows the moment `time`, paused.
    func seek(to time: TimeInterval)

    /// Starts playing at `time`, inside `range` (the kept part).
    func play(from time: TimeInterval, range: ClosedRange<TimeInterval>)

    func pause()

    /// The playback position on each display tick while playing, `dt` seconds after the last
    /// one (`playhead`). Nil when a play-once pass has reached the end of `range`.
    func tick(from playhead: TimeInterval, dt: TimeInterval, range: ClosedRange<TimeInterval>) -> TimeInterval?

    /// The saved file’s size when keeping boundaries `kept` of `grid`, and whether that is exact.
    func estimatedSize(keeping kept: Range<Int>) -> (bytes: Int, isExact: Bool)

    /// What to save when keeping boundaries `kept`; nil keeps everything.
    func cut(keeping kept: Range<Int>) -> ReviewCut?

    /// The strip’s background, sized for a track `width` × `height` points.
    func loadStrip(width: CGFloat, height: CGFloat, scale: CGFloat) async -> StripContent?

    /// Stops playback and lets go of the file.
    func close()
}

/// Where trim handles can stop. Boundaries are numbered `0...count`: 0 is the start of the
/// recording, `count` its end. For a GIF or video they fall between frames, so a cut never
/// splits a frame; for sound they are a fine grid of time.
struct TrimGrid {
    private enum Spacing {
        /// GIF frames, which may each last a different time.
        case frames(GIFTimeline)
        /// Every `step` seconds, with a shorter last step ending at `end`.
        case uniform(step: TimeInterval, end: TimeInterval)
    }

    private let spacing: Spacing
    let count: Int
    /// Boundaries one arrow-key press moves a handle (Shift moves ten times as far).
    let nudgeStep: Int
    /// The fewest boundaries the kept part spans.
    let minimumSpan: Int

    /// Handles stop at frame boundaries; ←/→ move one frame.
    static func frames(_ timeline: GIFTimeline) -> TrimGrid {
        TrimGrid(spacing: .frames(timeline), count: timeline.frameCount, nudgeStep: 1, minimumSpan: 1)
    }

    /// A constant-frame-rate video: handles stop between frames; ←/→ move one frame.
    static func video(fps: Double, duration: TimeInterval) -> TrimGrid {
        uniform(step: 1 / max(fps, 1), duration: duration, nudgeStep: 1, minimumSpan: 1)
    }

    /// Sound: handles stop every hundredth of a second; ←/→ move a tenth, which is also the
    /// shortest part that can be kept.
    static func audio(duration: TimeInterval) -> TrimGrid {
        uniform(step: 0.01, duration: duration, nudgeStep: 10, minimumSpan: 10)
    }

    private static func uniform(step: TimeInterval, duration: TimeInterval, nudgeStep: Int, minimumSpan: Int) -> TrimGrid {
        let end = max(duration, step)
        // Within a microsecond of a whole step is that step (floating point).
        let count = max(1, Int((end / step - 1e-6).rounded(.up)))
        return TrimGrid(spacing: .uniform(step: step, end: end), count: count, nudgeStep: nudgeStep,
                        minimumSpan: min(minimumSpan, count))
    }

    private init(spacing: Spacing, count: Int, nudgeStep: Int, minimumSpan: Int) {
        self.spacing = spacing
        self.count = count
        self.nudgeStep = nudgeStep
        self.minimumSpan = minimumSpan
    }

    var duration: TimeInterval { time(count) }

    func time(_ boundary: Int) -> TimeInterval {
        let k = min(max(boundary, 0), count)
        switch spacing {
        case .frames(let timeline): return timeline.starts[k]
        case .uniform(let step, let end): return k == count ? end : Double(k) * step
        }
    }

    /// The boundary closest to `time`.
    func nearest(to time: TimeInterval) -> Int {
        switch spacing {
        case .frames(let timeline):
            return timeline.nearestBoundary(to: time)
        case .uniform(let step, _):
            let k = min(max(Int((time / step).rounded()), 0), count)
            // The last step can be short, so near the end compare with the real end.
            guard k >= count - 1, count >= 1 else { return k }
            return abs(time - self.time(count)) < abs(time - self.time(count - 1)) ? count : count - 1
        }
    }

    /// Two decimals when a nudge is shorter than a tenth of a second, so each nudge shows.
    var decimals: Int {
        switch spacing {
        case .frames(let timeline):
            guard timeline.frameCount > 1 else { return 1 }
            let sorted = timeline.delays.sorted()
            return sorted[sorted.count / 2] >= 0.095 ? 1 : 2
        case .uniform(let step, _):
            return step * Double(nudgeStep) >= 0.095 ? 1 : 2
        }
    }
}

/// Size of an MP3 as `MovieExporter` writes it: constant bitrate at 48 kHz, so every frame is
/// the same size; LAME adds about a frame of delay and padding, and an Info frame comes first.
enum MP3Size {
    static func bytes(duration: TimeInterval) -> Int {
        let samplesPerFrame = 1152, sampleRate = MixedAudioReader.sampleRate
        let frameBytes = 144 * MovieExporter.mp3Bitrate * 1000 / sampleRate
        let samples = Int((max(0, duration) * Double(sampleRate)).rounded())
        let frames = (samples + samplesPerFrame - 1) / samplesPerFrame
        return (frames + 2) * frameBytes
    }
}
