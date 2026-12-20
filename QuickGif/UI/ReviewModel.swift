import AVFoundation
import QuartzCore

/// Playback and trim state of the review window. The kept part runs from `keptStart` to
/// `keptEnd`, both always on the media’s `TrimGrid`.
@MainActor
@Observable
final class ReviewModel {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    enum Handle { case start, end }

    static let minimumWidth: CGFloat = 560
    static let padding: CGFloat = 16

    let kind: ReviewKind
    let format: OutputFormat
    let previewSize: CGSize
    let recordedBytes: Int
    let recordedDuration: TimeInterval

    private(set) var phase: Phase = .loading
    private(set) var keptStart: TimeInterval = 0
    private(set) var keptEnd: TimeInterval
    /// Position in the whole recording, in seconds.
    private(set) var playhead: TimeInterval = 0
    private(set) var isPlaying = false
    /// The preview frame, for media previewed as images (GIF).
    private(set) var image: CGImage?
    /// The preview player, for movies.
    private(set) var videoPlayer: AVPlayer?
    var strip: StripContent?
    var isSaving = false
    var saveProgress: Double = 0
    /// The handle ←/→ move: the one dragged last.
    private(set) var activeHandle: Handle = .start

    @ObservationIgnored private(set) var media: ReviewMedia?
    @ObservationIgnored var onSave: () -> Void = {}
    @ObservationIgnored var onTrash: () -> Void = {}
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastTick: CFTimeInterval = 0

    init(kind: ReviewKind, format: OutputFormat, previewSize: CGSize, recordedBytes: Int,
         recordedDuration: TimeInterval) {
        self.kind = kind
        self.format = format
        self.previewSize = previewSize
        self.recordedBytes = recordedBytes
        self.recordedDuration = recordedDuration
        keptEnd = recordedDuration
    }

    // MARK: Layout

    var contentWidth: CGFloat { max(previewSize.width, ReviewModel.minimumWidth) }
    var previewAreaHeight: CGFloat { max(previewSize.height, 180) }
    /// Width of the strip’s track between its two handle gutters.
    var trackWidth: CGFloat { contentWidth - 2 * ReviewModel.padding - 2 * TrimStrip.handleWidth }

    // MARK: Derived

    var canEdit: Bool { phase == .ready && !isSaving }
    var grid: TrimGrid? { media?.grid }
    var totalDuration: TimeInterval { grid?.duration ?? recordedDuration }
    var keptDuration: TimeInterval { keptEnd - keptStart }

    /// The kept part as boundaries of the grid.
    private var kept: Range<Int>? {
        guard let grid else { return nil }
        return grid.nearest(to: keptStart)..<grid.nearest(to: keptEnd)
    }

    var isTrimmed: Bool {
        guard let grid, let kept else { return false }
        return kept != 0..<grid.count
    }

    var decimals: Int { grid?.decimals ?? 1 }

    // MARK: Setup

    func load(_ media: ReviewMedia) {
        self.media = media
        keptStart = 0
        keptEnd = media.grid.duration
        playhead = 0
        phase = .ready
        videoPlayer = media.videoPlayer
        media.onImage = { [weak self] image in self?.image = image }
        media.seek(to: 0)
        if media.loops { play() }
    }

    func fail(_ message: String) {
        pause()
        phase = .failed(message)
    }

    /// Stops playback for good and lets go of the media (the window is finishing).
    func close() {
        pause()
        media?.close()
        media = nil
        videoPlayer = nil
    }

    // MARK: Playback

    func togglePlay() {
        isPlaying ? pause() : play()
    }

    func play() {
        guard canEdit, !isPlaying, let media, let grid, let kept else { return }
        // Start over from the cut’s beginning when outside it or parked on its last frame.
        let onLastFrame = kept.count > 1 && playhead >= grid.time(kept.upperBound - 1)
        if playhead < keptStart || playhead >= keptEnd || onLastFrame {
            playhead = keptStart
        }
        isPlaying = true
        lastTick = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        media.play(from: playhead, range: keptStart...keptEnd)
    }

    func pause() {
        timer?.invalidate()
        timer = nil
        if isPlaying { media?.pause() }
        isPlaying = false
    }

    private func tick() {
        guard let media else { return }
        let now = CACurrentMediaTime()
        let dt = min(now - lastTick, 0.25)
        lastTick = now
        if let t = media.tick(from: playhead, dt: dt, range: keptStart...keptEnd) {
            playhead = t
        } else {
            // Played once through: back to the start of the cut, ready to play again.
            pause()
            playhead = keptStart
            media.seek(to: keptStart)
        }
    }

    // MARK: Trimming

    /// Boundary `k` of the grid becomes the cut’s start.
    func setStart(boundary k: Int) {
        guard canEdit, let grid, let kept else { return }
        let start = min(max(0, k), kept.upperBound - grid.minimumSpan)
        keptStart = grid.time(max(0, start))
        activeHandle = .start
        peek(at: keptStart)
    }

    /// Boundary `k` of the grid becomes the cut’s end.
    func setEnd(boundary k: Int) {
        guard canEdit, let grid, let kept else { return }
        let end = max(kept.lowerBound + grid.minimumSpan, min(grid.count, k))
        keptEnd = grid.time(end)
        activeHandle = .end
        // Show the last kept frame, not the first one cut off.
        peek(at: grid.time(end - 1))
    }

    /// Moves the last-dragged handle by `steps` nudges (a frame, or a tenth of a second of sound).
    func nudge(_ steps: Int) {
        guard let grid, let kept else { return }
        switch activeHandle {
        case .start: setStart(boundary: kept.lowerBound + steps * grid.nudgeStep)
        case .end: setEnd(boundary: kept.upperBound + steps * grid.nudgeStep)
        }
    }

    /// Shows any moment of the recording, inside the cut or not, and pauses.
    func scrub(to time: TimeInterval) {
        guard canEdit else { return }
        pause()
        playhead = min(max(0, time), max(0, totalDuration - 0.0001))
        media?.seek(to: playhead)
    }

    private func peek(at time: TimeInterval) {
        pause()
        playhead = time
        media?.seek(to: time)
    }

    // MARK: Saving

    /// What to save; nil keeps everything.
    var cut: ReviewCut? {
        guard let media, let kept else { return nil }
        return media.cut(keeping: kept)
    }

    // MARK: Text

    func stamp(_ time: TimeInterval) -> String {
        let factor = decimals == 1 ? 10.0 : 100.0
        let t = (time * factor).rounded() / factor
        let minutes = Int(t / 60)
        return String(format: "%d:%0*.*f", minutes, decimals + 3, decimals, t - Double(minutes * 60))
    }

    var readout: String {
        guard phase == .ready, let media, let kept else {
            let duration = DurationText.summary(recordedDuration)
            guard let size = kind.untrimmedSize(recordedBytes: recordedBytes, duration: recordedDuration) else {
                return duration
            }
            return "\(duration) · \(size.isExact ? "" : "~")\(Self.size(size.bytes))"
        }
        let estimate = media.estimatedSize(keeping: kept)
        let keptText = String(format: "%.*f s", decimals, keptDuration)
        let total = String(format: "%.*f s", decimals, totalDuration)
        return "\(keptText) of \(total) · \(estimate.isExact ? "" : "~")\(Self.size(estimate.bytes))"
    }

    private static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    var saveHelp: String {
        "Save the \(isTrimmed ? "trimmed " : "")\(format.displayName) (Return)"
    }
}
