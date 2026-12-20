import Foundation
import LAME

/// Writes PCM audio to an MP3 file: constant bitrate, LAME, no ID3 tags.
///
/// LAME reserves the first frame for an Info header; `finish` fills it in so players
/// show the right duration, seek accurately and trim the encoder's padding.
/// Not thread-safe: create, append and finish on one queue.
final class MP3FileWriter {
    enum WriterError: Error, LocalizedError {
        case encoderUnavailable
        case cannotCreateFile
        case encodingFailed

        var errorDescription: String? {
            switch self {
            case .encoderUnavailable: return "The MP3 encoder isn’t available."
            case .cannotCreateFile: return "The MP3 file couldn’t be created."
            case .encodingFailed: return "The audio couldn’t be encoded as MP3."
            }
        }
    }

    let url: URL

    private let channels: Int
    private var lame: lame_t?
    private var file: FileHandle?
    private var finished = false
    /// Reused per append: clamped input and LAME's output.
    private var clamped: [Float] = []
    private var mp3: [UInt8] = []

    /// Frames handed to LAME per call, to keep the buffers small whatever `append` is given.
    private static let chunkFrames = 8192
    /// MPEG-1/2/2.5 sample rates; anything else is resampled by LAME.
    private static let mp3SampleRates: Set<Int> = [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000]

    /// `channels` is 1 or 2; `bitrate` is in kbit/s.
    init(url: URL, sampleRate: Int, channels: Int, bitrate: Int = 192) throws {
        self.url = url
        self.channels = channels
        guard channels == 1 || channels == 2, sampleRate > 0, let lame = lame_init() else {
            throw WriterError.encoderUnavailable
        }
        self.lame = lame
        lame_set_num_channels(lame, Int32(channels))
        lame_set_in_samplerate(lame, Int32(sampleRate))
        // Keep the recording's rate when MP3 has it, rather than letting LAME pick a lower one.
        if Self.mp3SampleRates.contains(sampleRate) { lame_set_out_samplerate(lame, Int32(sampleRate)) }
        lame_set_VBR(lame, vbr_off)
        lame_set_brate(lame, Int32(bitrate))
        lame_set_mode(lame, channels == 2 ? JOINT_STEREO : MONO)
        lame_set_quality(lame, 2) // LAME’s recommended high quality (-h)
        lame_set_bWriteVbrTag(lame, 1)
        lame_set_write_id3tag_automatic(lame, 0)
        // LAME prints notes to stderr by default; keep only its errors.
        lame_set_msgf(lame) { _, _ in }
        lame_set_debugf(lame) { _, _ in }
        guard lame_init_params(lame) >= 0 else {
            lame_close(lame)
            self.lame = nil
            throw WriterError.encoderUnavailable
        }

        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let file = try? FileHandle(forWritingTo: url) else {
            lame_close(lame)
            self.lame = nil
            throw WriterError.cannotCreateFile
        }
        self.file = file
    }

    deinit {
        // Abandoned without finish or cancel: free the encoder but leave the file alone.
        if let lame { lame_close(lame) }
        try? file?.close()
    }

    /// Appends interleaved Float32 samples in -1…1. `samples.count` must be a multiple of `channels`.
    /// Samples beyond ±1 are clipped (not wrapped); NaN becomes silence.
    func append(_ samples: UnsafeBufferPointer<Float>) throws {
        guard let lame, file != nil, samples.count % channels == 0 else { throw WriterError.encodingFailed }
        var start = 0
        while start < samples.count {
            let count = min(samples.count - start, Self.chunkFrames * channels)
            let frames = count / channels
            if clamped.count < count { clamped = [Float](repeating: 0, count: count) }
            for i in 0..<count {
                let x = samples[start + i]
                clamped[i] = x.isNaN ? 0 : min(max(x, -1), 1)
            }
            // LAME’s documented worst case: 1.25 × samples + 7200 bytes.
            let capacity = frames * 5 / 4 + 7200
            if mp3.count < capacity { mp3 = [UInt8](repeating: 0, count: capacity) }
            let written = clamped.withUnsafeBufferPointer { pcm in
                mp3.withUnsafeMutableBufferPointer { out in
                    channels == 2
                        ? lame_encode_buffer_interleaved_ieee_float(lame, pcm.baseAddress, Int32(frames), out.baseAddress, Int32(out.count))
                        : lame_encode_buffer_ieee_float(lame, pcm.baseAddress, pcm.baseAddress, Int32(frames), out.baseAddress, Int32(out.count))
                }
            }
            try write(count: written)
            start += count
        }
    }

    /// Flushes the encoder, writes the Info header (accurate duration) and closes the file.
    func finish() throws {
        guard let lame, let file else { throw WriterError.encodingFailed }
        if mp3.count < 7200 { mp3 = [UInt8](repeating: 0, count: 7200) }
        let flushed = mp3.withUnsafeMutableBufferPointer { lame_encode_flush(lame, $0.baseAddress, Int32($0.count)) }
        try write(count: flushed)

        // No ID3v2 tag, so the reserved Info frame is the first thing in the file.
        var tag = [UInt8](repeating: 0, count: 2880) // largest possible MP3 frame
        let tagSize = tag.withUnsafeMutableBufferPointer { lame_get_lametag_frame(lame, $0.baseAddress, $0.count) }
        guard tagSize <= tag.count else { throw WriterError.encodingFailed }
        do {
            if tagSize > 0 {
                try file.seek(toOffset: 0)
                try file.write(contentsOf: tag[0..<tagSize])
            }
            try file.close()
        } catch {
            throw WriterError.encodingFailed
        }
        self.file = nil
        lame_close(lame)
        self.lame = nil
        finished = true
    }

    /// Closes and deletes the partial file. Safe to call more than once, and after `finish` failed.
    /// Does nothing after `finish` succeeded: the file is complete by then.
    func cancel() {
        guard !finished else { return }
        try? file?.close()
        file = nil
        if let lame { lame_close(lame) }
        lame = nil
        try? FileManager.default.removeItem(at: url)
    }

    private func write(count: Int32) throws {
        guard count >= 0, let file else { throw WriterError.encodingFailed }
        guard count > 0 else { return }
        do {
            try file.write(contentsOf: mp3[0..<Int(count)])
        } catch {
            throw WriterError.encodingFailed
        }
    }
}
