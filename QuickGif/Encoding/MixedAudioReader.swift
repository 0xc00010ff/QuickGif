import AVFoundation

/// Reads all audio tracks of a recording mixed together, as 48 kHz stereo Float32 interleaved,
/// over a time range, with exactly `totalFrames` sample frames: gaps are filled with silence,
/// overlaps and overruns dropped. The sources are summed at full level; peaks the mix pushes
/// too high are rounded off with a soft limiter rather than clipped hard.
///
/// Not thread-safe; used by one export or waveform job at a time.
final class MixedAudioReader {
    static let sampleRate = 48_000
    static let channels = 2

    let totalFrames: Int
    private(set) var producedFrames = 0
    private let output: AVAssetReaderAudioMixOutput
    private let rangeStart: CMTime
    private var drained = false

    /// Adds a mix output for `tracks` to `reader` (whose `timeRange` must already be `range`).
    init(reader: AVAssetReader, tracks: [AVAssetTrack], range: CMTimeRange) throws {
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: Self.channels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MovieExporter.ExportError.unreadable }
        reader.add(output)
        self.output = output
        self.rangeStart = range.start
        self.totalFrames = max(0, Int((range.duration.seconds * Double(Self.sampleRate)).rounded()))
    }

    var isFinished: Bool { producedFrames >= totalFrames }

    /// The next chunk of interleaved samples, or nil once `totalFrames` have been produced.
    /// Throws if the reader failed.
    func next(reader: AVAssetReader) throws -> [Float]? {
        guard producedFrames < totalFrames else { return nil }
        let channels = Self.channels
        while !drained {
            guard let buffer = output.copyNextSampleBuffer() else {
                drained = true
                // A reader that failed or was cancelled mid-file must not pass for the end of the audio.
                if reader.status == .failed || reader.status == .cancelled {
                    throw reader.error ?? MovieExporter.ExportError.unreadable
                }
                break
            }
            guard let (decoded, _) = PCM.interleavedFloats(from: buffer, channels: channels) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            let position = pts.isValid
                ? Int(((pts - rangeStart).seconds * Double(Self.sampleRate)).rounded()) : producedFrames
            var samples = decoded
            var frames = samples.count / channels
            // Within a millisecond counts as contiguous (timestamp rounding).
            if position > producedFrames + 48 {
                let gap = min(position - producedFrames, totalFrames - producedFrames)
                samples = [Float](repeating: 0, count: gap * channels) + samples
                frames += gap
            } else if position < producedFrames - 48 {
                let overlap = min(frames, producedFrames - position)
                samples.removeFirst(overlap * channels)
                frames -= overlap
            }
            frames = min(frames, totalFrames - producedFrames)
            guard frames > 0 else { continue }
            if samples.count > frames * channels { samples.removeLast(samples.count - frames * channels) }
            Self.limit(&samples)
            producedFrames += frames
            return samples
        }
        // The tracks ended early: silence to the end of the range.
        let frames = min(totalFrames - producedFrames, Self.sampleRate)
        producedFrames += frames
        return [Float](repeating: 0, count: frames * channels)
    }

    /// Leaves everything below 0.8 alone and bends louder peaks smoothly toward 0.89 (−1 dBFS):
    /// AAC and MP3 overshoot on decoding, so a ceiling at full scale would still clip in players.
    static func limit(_ samples: inout [Float]) {
        let knee: Float = 0.8, room: Float = 0.09
        for i in samples.indices {
            let x = samples[i]
            let magnitude = abs(x)
            if magnitude > knee {
                samples[i] = (x < 0 ? -1 : 1) * (knee + room * tanh((magnitude - knee) / room))
            }
        }
    }
}
