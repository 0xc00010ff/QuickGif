import AVFoundation
import CoreGraphics

/// A GIF under review: frames decoded on demand from the file, played on the model’s clock.
@MainActor
final class GIFReviewMedia: ReviewMedia {
    let timeline: GIFTimeline
    let grid: TrimGrid
    let loops = true
    let videoPlayer: AVPlayer? = nil
    var onImage: ((CGImage) -> Void)?

    private var frames: ReviewFrameSource?
    private let recordedBytes: Int
    private var wantedIndex = -1

    static func load(_ url: URL, recordedBytes: Int, maxPixelSize: Int) async throws -> GIFReviewMedia {
        let timeline = try await Task.detached(priority: .userInitiated) { try GIFTimeline(url: url) }.value
        guard let frames = ReviewFrameSource(url: url, timeline: timeline, maxPixelSize: maxPixelSize) else {
            throw GIFTrimmer.TrimError.unreadable
        }
        return GIFReviewMedia(timeline: timeline, frames: frames, recordedBytes: recordedBytes)
    }

    private init(timeline: GIFTimeline, frames: ReviewFrameSource, recordedBytes: Int) {
        self.timeline = timeline
        self.grid = .frames(timeline)
        self.frames = frames
        self.recordedBytes = recordedBytes
        frames.onFrame = { [weak self] index, image in
            if index == self?.wantedIndex { self?.onImage?(image) }
        }
    }

    // MARK: Playback

    func seek(to time: TimeInterval) {
        show(time, playing: nil)
    }

    func play(from time: TimeInterval, range: ClosedRange<TimeInterval>) {
        show(time, playing: range)
    }

    func pause() {}

    func tick(from playhead: TimeInterval, dt: TimeInterval, range: ClosedRange<TimeInterval>) -> TimeInterval? {
        let length = range.upperBound - range.lowerBound
        var t = playhead + dt
        if t >= range.upperBound {
            t = range.lowerBound + (t - range.upperBound).truncatingRemainder(dividingBy: max(length, 0.01))
        }
        t = max(t, range.lowerBound)
        show(t, playing: range)
        return t
    }

    /// Shows the frame at `time`; while playing (`playing` is the kept range), also decodes
    /// the next few frames of the loop ahead of time.
    private func show(_ time: TimeInterval, playing range: ClosedRange<TimeInterval>?) {
        guard let frames else { return }
        let index = timeline.frame(at: time)
        guard index != wantedIndex else { return }
        wantedIndex = index
        if let cached = frames.cachedImage(at: index) { onImage?(cached) }
        var upcoming = [index]
        if let range {
            let first = grid.nearest(to: range.lowerBound), last = grid.nearest(to: range.upperBound) - 1
            var next = index
            for _ in 0..<4 {
                next = next >= last ? first : next + 1
                if next == index { break }
                upcoming.append(next)
            }
        }
        frames.request(upcoming)
    }

    // MARK: Trimming and saving

    /// Proportional to the kept frames: a rough guide, not a promise. Untrimmed, the file is
    /// saved as is.
    func estimatedSize(keeping kept: Range<Int>) -> (bytes: Int, isExact: Bool) {
        guard kept.count < grid.count else { return (recordedBytes, true) }
        return (Int(Double(recordedBytes) * Double(kept.count) / Double(timeline.frameCount)), false)
    }

    func cut(keeping kept: Range<Int>) -> ReviewCut? {
        .frames(timeline, kept.lowerBound...(kept.upperBound - 1))
    }

    // MARK: Strip

    func loadStrip(width: CGFloat, height: CGFloat, scale: CGFloat) async -> StripContent? {
        guard let frames else { return nil }
        let aspect = CGFloat(timeline.width) / CGFloat(timeline.height)
        let thumbWidth = max(8, height * aspect)
        let count = min(60, max(1, Int((width / thumbWidth).rounded(.up))))
        let indices = (0..<count).map { timeline.frame(at: (Double($0) + 0.5) / Double(count) * timeline.duration) }
        let images = await withCheckedContinuation { continuation in
            frames.thumbnails(of: indices, pixelHeight: Int(height * scale)) { continuation.resume(returning: $0) }
        }
        return .thumbnails(images)
    }

    func close() {
        frames = nil
        onImage = nil
    }
}
