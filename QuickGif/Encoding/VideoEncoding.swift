import AVFoundation

/// Codec and compression settings for screen-recording video, shared by the recording
/// pipeline (which writes the final quality straight away) and the exporter (which
/// re-encodes only when the start of a recording is trimmed).
enum VideoEncoding {
    /// H.264 Level 5.2 allows at most 36,864 macroblocks (16×16 pixels) per frame: 4K UHD fits,
    /// a 5K or 6K Retina display does not, and Apple’s hardware encoder refuses such sizes.
    private static let maxH264Macroblocks = 36_864

    /// H.264 when the frame fits its limits (plays everywhere), otherwise HEVC tagged `hvc1`
    /// (what QuickTime, Safari and Apple devices need to play HEVC in MP4). HEVC handles up to
    /// 8K in hardware on every Apple silicon Mac.
    static func codec(width: Int, height: Int) -> AVVideoCodecType {
        let macroblocks = ((width + 15) / 16) * ((height + 15) / 16)
        return macroblocks <= maxH264Macroblocks && width <= 4096 && height <= 4096 ? .h264 : .hevc
    }

    /// Average bitrate in bits per second. Screen content is mostly static with sharp edges,
    /// so this aims at ~0.1 bit per pixel per frame at 30 fps (1080p30 ≈ 6 Mbit/s, a full
    /// 14-inch Retina screen ≈ 17 Mbit/s); higher frame rates change less per frame, so they
    /// scale with the square root of the rate. Idle stretches cost almost nothing either way.
    static func bitrate(width: Int, height: Int, fps: Int, codec: AVVideoCodecType) -> Int {
        let pixels = Double(width * height)
        let rateFactor = 30 * (Double(max(fps, 1)) / 30).squareRoot()
        var bits = pixels * rateFactor * 0.1
        if codec == .hevc { bits *= 0.7 }
        return Int(min(max(bits, 1_000_000), 60_000_000))
    }

    /// Output settings for an `AVAssetWriterInput`. No B-frames (cheap real-time encoding, and
    /// a recording can be cut after any frame without re-encoding), a key frame at least every
    /// two seconds (fast seeking in the review window), Rec. 709 color tags.
    static func outputSettings(width: Int, height: Int, fps: Int, codec: AVVideoCodecType? = nil) -> [String: Any] {
        let codec = codec ?? self.codec(width: width, height: height)
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate(width: width, height: height, fps: fps, codec: codec),
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: max(fps * 2, 1),
            AVVideoAllowFrameReorderingKey: false,
        ]
        if codec == .h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            compression[AVVideoMaxKeyFrameIntervalDurationKey] = 2
        }
        return [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            // Should a captured buffer ever differ from the configured size, scale it rather than fail.
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
    }
}

/// Reading PCM out of audio sample buffers.
enum PCM {
    /// The samples of `sampleBuffer` as interleaved Float32 with exactly `channels` channels
    /// (mono is copied to both sides; stereo is averaged down to mono; extra channels are
    /// dropped), plus the buffer’s sample rate. Handles float and 16/32-bit integer PCM,
    /// interleaved or not. Nil for anything else.
    static func interleavedFloats(from sampleBuffer: CMSampleBuffer, channels: Int) -> (samples: [Float], sampleRate: Double)? {
        guard let asbd = sampleBuffer.formatDescription?.audioStreamBasicDescription,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mChannelsPerFrame > 0 else { return nil }
        let frames = sampleBuffer.numSamples
        guard frames > 0 else { return nil }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let bits = Int(asbd.mBitsPerChannel)
        guard (isFloat && bits == 32) || (!isFloat && (bits == 16 || bits == 32)) else { return nil }
        let sourceChannels = Int(asbd.mChannelsPerFrame)

        var output = [Float](repeating: 0, count: frames * channels)
        let ok: Bool = (try? sampleBuffer.withAudioBufferList { list, _ -> Bool in
            let buffers = Array(list)
            // Returns sample `frame` of source channel `channel`.
            func reader() -> ((Int, Int) -> Float)? {
                func pointer(_ index: Int) -> UnsafeRawPointer? {
                    index < buffers.count ? UnsafeRawPointer(buffers[index].mData) : nil
                }
                let stride = nonInterleaved ? 1 : sourceChannels
                if nonInterleaved {
                    guard buffers.count >= sourceChannels else { return nil }
                    for i in 0..<sourceChannels where Int(buffers[i].mDataByteSize) < frames * bits / 8 { return nil }
                } else {
                    guard let first = buffers.first, Int(first.mDataByteSize) >= frames * sourceChannels * bits / 8
                    else { return nil }
                }
                let base: (Int) -> UnsafeRawPointer? = { channel in pointer(nonInterleaved ? channel : 0) }
                let offset: (Int) -> Int = { channel in nonInterleaved ? 0 : channel }
                switch (isFloat, bits) {
                case (true, _):
                    return { frame, channel in
                        base(channel)!.assumingMemoryBound(to: Float.self)[frame * stride + offset(channel)]
                    }
                case (false, 16):
                    return { frame, channel in
                        Float(base(channel)!.assumingMemoryBound(to: Int16.self)[frame * stride + offset(channel)]) / 32_768
                    }
                default:
                    return { frame, channel in
                        Float(base(channel)!.assumingMemoryBound(to: Int32.self)[frame * stride + offset(channel)]) / 2_147_483_648
                    }
                }
            }
            guard let sample = reader() else { return false }
            for frame in 0..<frames {
                if channels == 1 {
                    output[frame] = sourceChannels == 1 ? sample(frame, 0) : (sample(frame, 0) + sample(frame, 1)) / 2
                } else {
                    for c in 0..<channels {
                        output[frame * channels + c] = sample(frame, min(c, sourceChannels - 1))
                    }
                }
            }
            return true
        }) ?? false
        return ok ? (output, asbd.mSampleRate) : nil
    }

    /// Linear-interpolation resampling of interleaved samples. Only a fallback: both capture
    /// sources are asked for 48 kHz, so this runs only if a device ignores that request.
    static func resample(_ samples: [Float], channels: Int, from sourceRate: Double, to targetRate: Double) -> [Float] {
        let frames = samples.count / channels
        guard frames > 1, sourceRate > 0, sourceRate != targetRate else { return samples }
        let outFrames = max(1, Int((Double(frames) * targetRate / sourceRate).rounded()))
        var out = [Float](repeating: 0, count: outFrames * channels)
        let step = sourceRate / targetRate
        for i in 0..<outFrames {
            let position = Double(i) * step
            let i0 = min(Int(position), frames - 1)
            let i1 = min(i0 + 1, frames - 1)
            let f = Float(position - Double(i0))
            for c in 0..<channels {
                out[i * channels + c] = samples[i0 * channels + c] * (1 - f) + samples[i1 * channels + c] * f
            }
        }
        return out
    }
}
