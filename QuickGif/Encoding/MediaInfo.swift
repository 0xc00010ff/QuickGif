import AVFoundation

/// What the review window needs to know about an intermediate movie (or any media file).
struct MediaInfo {
    let duration: TimeInterval
    /// Encoded video size in pixels; nil for audio-only recordings.
    let pixelSize: CGSize?
    /// Frame rate of the video track (recordings are constant frame rate); nil without video.
    let nominalFPS: Double?
    /// Number of audio tracks (one per recorded source in an intermediate movie).
    let audioTrackCount: Int
    /// Bytes of encoded video (0 without video). An MP4 copies or re-encodes this at the same
    /// settings, so it is the basis of the review window’s size estimate.
    let videoDataBytes: Int64

    var hasVideo: Bool { pixelSize != nil }
    var hasAudio: Bool { audioTrackCount > 0 }

    static func load(_ url: URL) async throws -> MediaInfo {
        let asset = AVURLAsset(url: url)
        let duration: CMTime
        let videoTracks: [AVAssetTrack]
        let audioTracks: [AVAssetTrack]
        do {
            duration = try await asset.load(.duration)
            videoTracks = try await asset.loadTracks(withMediaType: .video)
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw MovieExporter.ExportError.unreadable
        }
        var size: CGSize?
        var fps: Double?
        var videoBytes: Int64 = 0
        if let video = videoTracks.first {
            let (natural, rate, bytes) = try await video.load(.naturalSize, .nominalFrameRate, .totalSampleDataLength)
            size = natural
            fps = rate > 0 ? Double(rate) : nil
            videoBytes = bytes
        }
        return MediaInfo(duration: max(0, duration.seconds), pixelSize: size, nominalFPS: fps,
                         audioTrackCount: audioTracks.count, videoDataBytes: videoBytes)
    }
}

/// Audio overview for the review window’s waveform.
enum Waveform {
    /// `count` buckets across the whole recording, each the peak level (0…1) of all audio
    /// tracks mixed together, scaled so the loudest bucket is 1. A recording whose loudest
    /// peak is under −40 dBFS (silence, hiss) is not scaled up, so it stays a flat line.
    /// Returns all zeros for a file without audio. Reads the file on a background thread;
    /// an hour of audio takes a few seconds.
    static func peaks(of url: URL, count: Int) async throws -> [Float] {
        guard count > 0 else { return [] }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration)
        guard !tracks.isEmpty, duration.seconds > 0 else { return [Float](repeating: 0, count: count) }
        return try await Task.detached(priority: .userInitiated) {
            try computePeaks(asset: asset, tracks: tracks, duration: duration, count: count)
        }.value
    }

    private static func computePeaks(asset: AVAsset, tracks: [AVAssetTrack], duration: CMTime, count: Int) throws -> [Float] {
        let reader = try AVAssetReader(asset: asset)
        let range = CMTimeRange(start: .zero, duration: duration)
        reader.timeRange = range
        let mix = try MixedAudioReader(reader: reader, tracks: tracks, range: range)
        guard reader.startReading() else { throw reader.error ?? MovieExporter.ExportError.unreadable }
        defer { reader.cancelReading() }
        var peaks = [Float](repeating: 0, count: count)
        let total = max(mix.totalFrames, 1)
        var frame = 0
        while let chunk = try mix.next(reader: reader) {
            try Task.checkCancellation()
            let frames = chunk.count / MixedAudioReader.channels
            for i in 0..<frames {
                let level = max(abs(chunk[2 * i]), abs(chunk[2 * i + 1]))
                let bucket = min(count - 1, (frame + i) * count / total)
                if level > peaks[bucket] { peaks[bucket] = level }
            }
            frame += frames
        }
        let loudest = peaks.max() ?? 0
        if loudest >= 0.01 { peaks = peaks.map { min(1, $0 / loudest) } }
        return peaks
    }
}

/// Playing an intermediate movie in the review window.
enum ReviewPlayback {
    /// A player item that plays the video with every audio track at once (computer audio and
    /// microphone are separate tracks until export). Built as a composition so all tracks are
    /// mixed regardless of how a player would treat several audio tracks in one file.
    /// Main actor: AVPlayerItem is made and used there.
    @MainActor
    static func makePlayerItem(for url: URL) async throws -> AVPlayerItem {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let composition = AVMutableComposition()
        for track in try await asset.load(.tracks) {
            let type = track.mediaType
            guard type == .video || type == .audio,
                  let target = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            let range = try await track.load(.timeRange)
            try target.insertTimeRange(range, of: track, at: range.start)
        }
        return AVPlayerItem(asset: composition)
    }
}
