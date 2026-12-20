import AVFoundation
import CoreGraphics

/// An MP4 or audio-only recording under review: an intermediate movie played with AVPlayer
/// (video and every sound source together), with frame thumbnails or a waveform for the strip.
@MainActor
final class AVReviewMedia: ReviewMedia {
    #if DEBUG
    /// For offscreen checks: players start muted, so a test never makes a sound.
    static var mutesForTesting = false
    #endif

    let grid: TrimGrid
    let loops: Bool
    var onImage: ((CGImage) -> Void)?
    var videoPlayer: AVPlayer? { info.hasVideo ? player : nil }

    private let url: URL
    private let info: MediaInfo
    private let player: AVPlayer
    private var imageGenerator: AVAssetImageGenerator?

    // Seeks chase the latest target: while one is under way, newer ones replace each other,
    // so scrubbing never queues up a backlog of exact seeks.
    private var isSeeking = false
    private var pendingSeek: CMTime?
    private var playsAfterSeek = false

    static func load(_ url: URL, kind: ReviewKind) async throws -> AVReviewMedia {
        let info = try await MediaInfo.load(url)
        guard info.duration > 0 else { throw MovieExporter.ExportError.unreadable }
        if kind == .movie, !info.hasVideo { throw MovieExporter.ExportError.noVideo }
        if kind == .audio, !info.hasAudio { throw MovieExporter.ExportError.noAudio }
        let item = try await ReviewPlayback.makePlayerItem(for: url)
        let player = AVPlayer(playerItem: item)
        #if DEBUG
        player.isMuted = mutesForTesting
        #endif
        player.actionAtItemEnd = .pause
        try await waitUntilReady(item)
        return AVReviewMedia(url: url, info: info, kind: kind, player: player)
    }

    private init(url: URL, info: MediaInfo, kind: ReviewKind, player: AVPlayer) {
        self.url = url
        self.info = info
        self.player = player
        if kind == .movie {
            // Recordings are constant frame rate at a whole number of frames per second.
            let rate = info.nominalFPS ?? 30
            grid = .video(fps: abs(rate - rate.rounded()) < 0.05 ? rate.rounded() : rate, duration: info.duration)
        } else {
            grid = .audio(duration: info.duration)
        }
        loops = !info.hasAudio
    }

    /// Waits for the item to be ready to play (or to fail). KVO rather than a Combine
    /// publisher: a publisher drops changes that arrive between two awaits.
    private static func waitUntilReady(_ item: AVPlayerItem) async throws {
        let resume = OnceResume()
        var observation: NSKeyValueObservation?
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            observation = item.observe(\.status, options: [.initial, .new]) { item, _ in
                switch item.status {
                case .readyToPlay: resume.run { continuation.resume() }
                case .failed: resume.run { continuation.resume(throwing: item.error ?? MovieExporter.ExportError.unreadable) }
                default: break
                }
            }
        }
        observation?.invalidate()
    }

    // MARK: Playback

    func seek(to time: TimeInterval) {
        player.pause()
        player.currentItem?.forwardPlaybackEndTime = .invalid
        chase(to: time, thenPlay: false)
    }

    func play(from time: TimeInterval, range: ClosedRange<TimeInterval>) {
        // The item stops by itself at the end of the kept part, to the sample.
        player.currentItem?.forwardPlaybackEndTime = Self.cmTime(range.upperBound)
        chase(to: time, thenPlay: true)
    }

    func pause() {
        playsAfterSeek = false
        player.pause()
    }

    func tick(from playhead: TimeInterval, dt: TimeInterval, range: ClosedRange<TimeInterval>) -> TimeInterval? {
        // Still getting to where playback starts.
        if isSeeking || pendingSeek != nil { return playhead }
        let t = player.currentTime().seconds
        let ended = player.rate == 0 || t >= range.upperBound - 0.0005
        guard ended else { return max(t, range.lowerBound) }
        guard loops else { return nil }
        play(from: range.lowerBound, range: range)
        return range.lowerBound
    }

    private func chase(to time: TimeInterval, thenPlay: Bool) {
        pendingSeek = Self.cmTime(time)
        playsAfterSeek = thenPlay
        if !isSeeking { seekToPending() }
    }

    private func seekToPending() {
        guard let target = pendingSeek else {
            isSeeking = false
            if playsAfterSeek {
                playsAfterSeek = false
                player.play()
            }
            return
        }
        pendingSeek = nil
        isSeeking = true
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.seekToPending() }
        }
    }

    private static func cmTime(_ seconds: TimeInterval) -> CMTime {
        CMTime(value: CMTimeValue((max(0, seconds) * 48_000).rounded()), timescale: 48_000)
    }

    // MARK: Trimming and saving

    /// The MP4 keeps its share of the encoded video plus AAC at the export bitrate (the
    /// recording’s own sound is uncompressed); the MP3 is constant bitrate, so nearly exact.
    func estimatedSize(keeping kept: Range<Int>) -> (bytes: Int, isExact: Bool) {
        let seconds = grid.time(kept.upperBound) - grid.time(kept.lowerBound)
        guard info.hasVideo else { return (MP3Size.bytes(duration: seconds), false) }
        let share = seconds / max(grid.duration, 0.001)
        let video = Double(info.videoDataBytes) * share
        // The encoder treats its bitrate as a ceiling: measured saves use about 0.8 of it for
        // busy sound and less for speech, so the full rate would overstate the file.
        let audio = info.hasAudio ? Double(MovieExporter.aacBitrate) * 0.8 / 8 * seconds : 0
        // The index: a few bytes per video frame and audio packet, plus the headers.
        let frames = seconds * (info.nominalFPS ?? 30)
        let index = 2_000 + 12 * frames + (info.hasAudio ? 8 * seconds * 47 : 0)
        return (Int(video + audio + index), false)
    }

    func cut(keeping kept: Range<Int>) -> ReviewCut? {
        guard kept != 0..<grid.count else { return nil }
        return .times(grid.time(kept.lowerBound)...grid.time(kept.upperBound))
    }

    // MARK: Strip

    func loadStrip(width: CGFloat, height: CGFloat, scale: CGFloat) async -> StripContent? {
        if let size = info.pixelSize, size.width > 0, size.height > 0 {
            return await thumbnails(width: width, height: height, scale: scale, pixelSize: size)
        }
        // About one bar every 3 points.
        let count = max(1, Int(width / 3))
        guard let peaks = try? await Waveform.peaks(of: url, count: count) else { return nil }
        return .waveform(peaks)
    }

    private func thumbnails(width: CGFloat, height: CGFloat, scale: CGFloat, pixelSize: CGSize) async -> StripContent? {
        let aspect = pixelSize.width / pixelSize.height
        let thumbWidth = max(8, height * aspect)
        let count = min(60, max(1, Int((width / thumbWidth).rounded(.up))))
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: (height * aspect * scale).rounded(.up), height: (height * scale).rounded(.up))
        // Each thumbnail may come from anywhere in its own slice of time: much faster than
        // exact frames, and just as telling at this size.
        let slice = info.duration / Double(count)
        generator.requestedTimeToleranceBefore = Self.cmTime(slice / 2)
        generator.requestedTimeToleranceAfter = Self.cmTime(slice / 2)
        imageGenerator = generator
        var images: [CGImage] = []
        for i in 0..<count {
            guard !Task.isCancelled, imageGenerator != nil else { return nil }
            let time = Self.cmTime((Double(i) + 0.5) * slice)
            guard let image = try? await generator.image(at: time).image else { continue }
            images.append(image)
        }
        imageGenerator = nil
        return images.isEmpty ? nil : .thumbnails(images)
    }

    func close() {
        playsAfterSeek = false
        pendingSeek = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        imageGenerator?.cancelAllCGImageGeneration()
        imageGenerator = nil
        onImage = nil
    }
}

/// Runs a block at most once, from any thread: a continuation must be resumed exactly once.
private final class OnceResume: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ block: () -> Void) {
        let first = lock.withLock { () -> Bool in
            defer { done = true }
            return !done
        }
        if first { block() }
    }
}
