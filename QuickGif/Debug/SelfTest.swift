#if DEBUG
import AVFoundation
import QuartzCore

/// Developer checks for the MP4/MP3 engine, run from the shell before any UI exists:
///
///     QuickGif.app/Contents/MacOS/QuickGif --selftest <folder>
///     QuickGif.app/Contents/MacOS/QuickGif --smoketest <folder>
///
/// `--selftest` feeds generated frames (a moving bar, with full-white marker frames) and tones
/// (two sources, with loud marker bursts at the same instants) through the real pipeline in
/// real time, with pauses, a limit and late-starting sources, then exports MP4 and MP3 files and
/// writes `manifest.json` with what each file should contain, for checking with ffprobe.
/// `--smoketest` records 3 seconds of a 64×64 corner of the main display plus computer audio,
/// and 2 seconds of computer audio alone, if Screen Recording access is already granted
/// (it never asks). Never touches the microphone. Exits when done.
enum SelfTest {
    static func runIfRequested() {
        let args = CommandLine.arguments
        for (flag, job) in [("--selftest", synthetic), ("--smoketest", smoke)] as [(String, (URL) throws -> Void)] {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { continue }
            let folder = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            Thread.detachNewThread {
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try job(folder)
                    print("SELFTEST DONE")
                    exit(0)
                } catch {
                    print("SELFTEST FAILED: \(error)")
                    exit(1)
                }
            }
            dispatchMain()
        }
    }

    struct Failure: Error, CustomStringConvertible { let description: String }

    static func check(_ condition: Bool, _ message: String) throws {
        print(condition ? "ok   \(message)" : "FAIL \(message)")
        if !condition { throw Failure(description: message) }
    }

    // MARK: Synthetic

    /// A scripted take: what the sources do at each moment, relative to `begin` (r = 0).
    struct Script {
        var video: (width: Int, height: Int, fps: Int)?
        var system = true
        var microphone = true
        var limit: TimeInterval?
        /// Frames are sent only inside these windows (the screen is static elsewhere).
        var frameWindows: [ClosedRange<Double>] = []
        /// Marker: white frames and loud bursts on both sources.
        var markers: [Double] = []
        var markerLength = 0.2
        var microphoneStart = -0.5
        var pauses: [(Double, Double)] = []
        var stop: Double
        var feedFrom = -0.5
        var systemStart = -0.5
    }

    static func run(_ script: Script, url: URL, levels: ((Float) -> Void)? = nil,
                    probe: ((Double, MovieRecordingPipeline) -> Void)? = nil) throws -> (RecordingOutcome, TimeInterval) {
        let spec = script.video.map { MovieRecordingPipeline.VideoSpec(width: $0.width, height: $0.height, fps: $0.fps) }
        let pipeline = try MovieRecordingPipeline(
            url: url, video: spec, audio: AudioSources(systemAudio: script.system, microphone: script.microphone),
            limit: script.limit)
        pipeline.onLevel = levels
        let generator = spec.map { FrameGenerator(width: $0.width, height: $0.height) }
        let rate = 48_000.0
        let chunk = 480
        let t0 = CACurrentMediaTime() + 0.6
        let feedStart = t0 + script.feedFrom
        var audioIndex = 0
        var frameIndex = 0
        var begun = false
        var pauseIndex = 0
        var paused = false
        var duration: TimeInterval = 0
        let end = t0 + script.stop + 0.15
        func isMarker(_ r: Double) -> Bool { script.markers.contains { r >= $0 && r < $0 + script.markerLength } }

        while true {
            let now = CACurrentMediaTime()
            if now >= end { break }
            if !begun, now >= t0 { pipeline.begin(at: t0); begun = true }
            if pauseIndex < script.pauses.count {
                let (from, to) = script.pauses[pauseIndex]
                if !paused, now >= t0 + from { pipeline.setPaused(true, now: t0 + from); paused = true }
                if paused, now >= t0 + to { pipeline.setPaused(false, now: t0 + to); paused = false; pauseIndex += 1 }
            }
            if duration == 0, now >= t0 + script.stop { duration = pipeline.stop(now: t0 + script.stop) }
            probe?(now - t0, pipeline)
            // Audio, 10 ms buffers, up to now.
            while feedStart + Double((audioIndex + 1) * chunk) / rate <= now {
                let start = feedStart + Double(audioIndex * chunk) / rate
                let r = start - t0
                if script.system, r >= script.systemStart {
                    pipeline.appendAudio(Tone.buffer(start: start, frames: chunk, channels: 2, nonInterleaved: true,
                                                     frequency: 440, loudFrequency: 1000, loud: { isMarker($0 - t0) }),
                                         from: .system)
                }
                if script.microphone, r >= script.microphoneStart {
                    pipeline.appendAudio(Tone.buffer(start: start, frames: chunk, channels: 1, nonInterleaved: false,
                                                     frequency: 300, loudFrequency: 1500, loud: { isMarker($0 - t0) }),
                                         from: .microphone)
                }
                audioIndex += 1
            }
            if let spec, let generator {
                while true {
                    // Frame times exactly on the frame grid relative to begin, as the markers are.
                    let r = script.feedFrom + Double(frameIndex) / Double(spec.fps) + 1e-7
                    let pts = t0 + r
                    guard pts <= now else { break }
                    if script.frameWindows.contains(where: { $0.contains(r) }) {
                        pipeline.appendVideo(generator.frame(barAt: r, white: isMarker(r)), at: pts)
                    }
                    frameIndex += 1
                }
            }
            usleep(2_000)
        }
        let outcome = wait { await pipeline.finish(at: duration) }
        return (outcome, duration)
    }

    static func synthetic(_ folder: URL) throws {
        let fm = FileManager.default
        var manifest: [[String: Any]] = []
        func intermediate(_ name: String) -> URL { folder.appendingPathComponent(name).appendingPathExtension("mov") }
        func export(_ source: URL, _ name: String, _ format: OutputFormat, keeping range: ClosedRange<TimeInterval>? = nil,
                    expect: [String: Any]) throws {
            let copy = folder.appendingPathComponent("\(name)-source.mov")
            try? fm.removeItem(at: copy)
            try fm.copyItem(at: source, to: copy)
            let destination = folder.appendingPathComponent(name).appendingPathExtension(format.fileExtension)
            try? fm.removeItem(at: destination)
            var progressCalls = 0
            let started = CACurrentMediaTime()
            let saved = try MovieExporter.save(copy, to: destination, format: format, keeping: range) { _ in progressCalls += 1 }
            let seconds = CACurrentMediaTime() - started
            try check(saved.url == destination && fm.fileExists(atPath: destination.path), "\(name): saved at destination")
            try check(!fm.fileExists(atPath: copy.path), "\(name): source removed")
            print("     \(name): \(saved.byteCount) bytes, \(String(format: "%.3f", saved.duration)) s, exported in \(String(format: "%.2f", seconds)) s, \(progressCalls) progress calls")
            var entry = expect
            entry["file"] = destination.path
            entry["reportedDuration"] = saved.duration
            manifest.append(entry)
        }

        // A: MP4 with both sources. Pre-begin frames, a pause with a marker inside it (must
        // vanish), a static second after the resume, a marker after the pause, a static end.
        var levelCalls = 0
        var loudest: Float = 0
        let levelStart = CACurrentMediaTime()
        let a = Script(video: (320, 240, 30), frameWindows: [-0.5...2.5, 3.5...3.95],
                       markers: [1.0, 2.0, 3.7], microphoneStart: 0.3, pauses: [(1.5, 2.5)], stop: 4.5)
        let (outcomeA, durationA) = try run(a, url: intermediate("A")) { level in
            levelCalls += 1
            loudest = max(loudest, level)
        }
        let levelSeconds = CACurrentMediaTime() - levelStart
        try check(abs(durationA - 3.5) < 0.001, "A: stop() returned 3.5 s (\(durationA))")
        guard case .saved(let recA) = outcomeA else { throw Failure(description: "A: \(outcomeA)") }
        try check(recA.format == .mp4, "A: format mp4")
        let rateA = Double(levelCalls) / levelSeconds
        try check(rateA > 12 && rateA < 17 && loudest > 0.8, "A: level meter \(String(format: "%.1f", rateA))/s, loudest \(loudest)")
        let info = wait { try? await MediaInfo.load(recA.url) }
        try check(info?.audioTrackCount == 2 && info?.pixelSize == CGSize(width: 320, height: 240)
                  && info.map { abs($0.duration - 3.5) < 0.02 } == true && info?.nominalFPS.map { abs($0 - 30) < 0.5 } == true,
                  "A: media info \(String(describing: info))")
        let peaks = wait { try? await Waveform.peaks(of: recA.url, count: 35) } ?? []
        // 0.1 s buckets: markers at 1.0 and 2.7 are loud, the rest quiet.
        try check(peaks.count == 35 && peaks[10] > 0.9 && peaks[27] > 0.9 && peaks[5] < 0.3 && peaks[20] < 0.3,
                  "A: waveform peaks \(peaks.map { String(format: "%.2f", $0) }.joined(separator: " "))")
        let item = wait { try? await ReviewPlayback.makePlayerItem(for: recA.url) }
        try check(item != nil, "A: review player item")
        manifest.append(["file": recA.url.path, "kind": "intermediate", "duration": 3.5, "videoMarkers": [1.0, 2.7],
                         "audioMarkers": [1.0, 2.7], "audioStreams": 2])
        try export(recA.url, "A-full", .mp4, expect: ["kind": "mp4", "duration": 3.5, "videoMarkers": [1.0, 2.7],
                                                       "audioMarkers": [1.0, 2.7], "audioStreams": 1])
        try export(recA.url, "A-trim", .mp4, keeping: 0.6...3.1,
                   expect: ["kind": "mp4", "duration": 2.5, "videoMarkers": [0.4, 2.1], "audioMarkers": [0.4, 2.1],
                            "audioStreams": 1])
        try export(recA.url, "A-endtrim", .mp4, keeping: 0...3.0,
                   expect: ["kind": "mp4", "duration": 3.0, "videoMarkers": [1.0, 2.7], "audioMarkers": [1.0, 2.7],
                            "audioStreams": 1])

        // B: MP4 without audio, stopped by the limit, static screen at the end.
        let b = Script(video: (320, 240, 30), system: false, microphone: false, limit: 2.0,
                       frameWindows: [-0.2...1.6], markers: [1.2], stop: 2.5, feedFrom: -0.2)
        let (outcomeB, durationB) = try run(b, url: intermediate("B"))
        try check(abs(durationB - 2.0) < 0.001, "B: limit capped the duration at 2.0 s (\(durationB))")
        guard case .saved(let recB) = outcomeB else { throw Failure(description: "B: \(outcomeB)") }
        try export(recB.url, "B-noaudio", .mp4, expect: ["kind": "mp4", "duration": 2.0, "videoMarkers": [1.2],
                                                         "audioMarkers": [], "audioStreams": 0])
        try? fm.removeItem(at: recB.url)

        // C: audio only, microphone starting late, a pause, markers either side.
        let c = Script(video: nil, markers: [0.5, 2.3], microphoneStart: 0.3, pauses: [(1.0, 1.8)], stop: 3.0)
        let (outcomeC, durationC) = try run(c, url: intermediate("C"))
        try check(abs(durationC - 2.2) < 0.001, "C: stop() returned 2.2 s (\(durationC))")
        guard case .saved(let recC) = outcomeC else { throw Failure(description: "C: \(outcomeC)") }
        try check(recC.format == .mp3, "C: format mp3")
        manifest.append(["file": recC.url.path, "kind": "intermediate", "duration": 2.2, "videoMarkers": [],
                         "audioMarkers": [0.5, 1.5], "audioStreams": 2])
        try export(recC.url, "C-full", .mp3, expect: ["kind": "mp3", "duration": 2.2, "audioMarkers": [0.5, 1.5]])
        try export(recC.url, "C-trim", .mp3, keeping: 0.4...1.9, expect: ["kind": "mp3", "duration": 1.5,
                                                                          "audioMarkers": [0.1, 1.1]])

        // I: audio only, started with no countdown: the sources start 0.3 s (computer audio) and
        // 0.5 s (microphone) after `begin`. Time zero is the first sound, so no leading silence,
        // and `elapsed` stays 0 until then. Limit 1.8 s, stopped at 2.3 s.
        var elapsedBeforeSound = -1.0
        let i = Script(video: nil, limit: 1.8, markers: [1.0], microphoneStart: 0.5, stop: 2.3, systemStart: 0.3)
        let (outcomeI, durationI) = try run(i, url: intermediate("I")) { r, pipeline in
            if r > 0.1, r < 0.25 { elapsedBeforeSound = max(elapsedBeforeSound, pipeline.elapsed()) }
        }
        try check(elapsedBeforeSound == 0, "I: elapsed is 0 before the first sound (\(elapsedBeforeSound))")
        try check(abs(durationI - 1.8) < 0.001, "I: limit capped the duration at 1.8 s (\(durationI))")
        guard case .saved(let recI) = outcomeI else { throw Failure(description: "I: \(outcomeI)") }
        manifest.append(["file": recI.url.path, "kind": "intermediate", "duration": 1.8, "videoMarkers": [],
                         "audioMarkers": [0.7], "audioStreams": 2])
        try export(recI.url, "I-nocountdown", .mp3, expect: ["kind": "mp3", "duration": 1.8, "audioMarkers": [0.7]])

        // J: paused before any sound; the sources start during the pause. Time zero is the resume
        // (0.9), and the meter already shows sound during the pause, before time zero.
        var levelDuringPause: Float = 0
        var elapsedDuringPause = -1.0
        let j = Script(video: nil, markers: [0.5, 1.4], microphoneStart: 0.4, pauses: [(0.3, 0.9)], stop: 2.0,
                       systemStart: 0.4)
        var tNow = 0.0
        let (outcomeJ, durationJ) = try run(j, url: intermediate("J"), levels: { level in
            if tNow > 0.55, tNow < 0.85 { levelDuringPause = max(levelDuringPause, level) }
        }, probe: { r, pipeline in
            tNow = r
            if r > 0.5, r < 0.85 { elapsedDuringPause = max(elapsedDuringPause, pipeline.elapsed()) }
        })
        try check(elapsedDuringPause == 0, "J: elapsed is 0 during a pause before time zero (\(elapsedDuringPause))")
        try check(levelDuringPause > 0.7, "J: level meter runs before time zero (\(levelDuringPause))")
        try check(abs(durationJ - 1.1) < 0.001, "J: duration 1.1 s from the resume (\(durationJ))")
        guard case .saved(let recJ) = outcomeJ else { throw Failure(description: "J: \(outcomeJ)") }
        try export(recJ.url, "J-pausefirst", .mp3, expect: ["kind": "mp3", "duration": 1.1, "audioMarkers": [0.5]])

        // K: paused before any sound, sources start after the resume: the pause does not count.
        let k = Script(video: nil, markers: [1.3], microphoneStart: 0.8, pauses: [(0.3, 0.6)], stop: 2.0,
                       systemStart: 0.8)
        let (outcomeK, durationK) = try run(k, url: intermediate("K"))
        try check(abs(durationK - 1.2) < 0.001, "K: duration 1.2 s from the first sound (\(durationK))")
        guard case .saved(let recK) = outcomeK else { throw Failure(description: "K: \(outcomeK)") }
        try export(recK.url, "K-pausebefore", .mp3, expect: ["kind": "mp3", "duration": 1.2, "audioMarkers": [0.5]])

        // L: stopped before any sound arrived: nothing recorded, no file.
        let l = Script(video: nil, microphoneStart: 1.0, stop: 0.5, systemStart: 1.0)
        let (outcomeL, durationL) = try run(l, url: intermediate("L"))
        if case .nothingRecorded = outcomeL {} else { throw Failure(description: "L: \(outcomeL)") }
        try check(durationL == 0 && !fm.fileExists(atPath: intermediate("L").path),
                  "L: stopped before the first sound: nothing recorded, no file")

        // M: Restart of an audio-only take: the sources keep running, the new pipeline is
        // connected before `begin`, so its time zero is `begin` exactly.
        let m1 = try MovieRecordingPipeline(url: intermediate("M"), video: nil, audio: .default, limit: nil)
        let feedStart = CACurrentMediaTime()
        func feed(_ pipeline: MovieRecordingPipeline, from: Double, to: Double) {
            var t = from
            while t < to {
                pipeline.appendAudio(Tone.buffer(start: feedStart + t, frames: 480, channels: 2, nonInterleaved: true,
                                                 frequency: 440, loudFrequency: 1000, loud: { _ in false }), from: .system)
                t += 0.01
            }
        }
        m1.begin(at: feedStart)
        feed(m1, from: 0, to: 0.5)
        m1.discard(wait: true)
        let m2 = try MovieRecordingPipeline(url: intermediate("M"), video: nil, audio: .default, limit: nil)
        feed(m2, from: 0.5, to: 0.52)
        m2.begin(at: feedStart + 0.53)
        feed(m2, from: 0.52, to: 1.5)
        let mEnd = m2.stop(now: feedStart + 1.5)
        try check(abs(mEnd - 0.97) < 0.001, "M: restarted take starts at begin (\(mEnd))")
        let mOutcome = wait { await m2.finish(at: mEnd) }
        if case .saved(let recM) = mOutcome { try? fm.removeItem(at: recM.url) } else { throw Failure(description: "M: \(mOutcome)") }

        // D: nothing recorded, and discard.
        let d = try MovieRecordingPipeline(url: intermediate("D"), video: .init(width: 64, height: 64, fps: 30),
                                           audio: .none, limit: nil)
        d.begin(at: CACurrentMediaTime())
        let dEnd = d.stop()
        let dOutcome = wait { await d.finish(at: dEnd) }
        if case .nothingRecorded = dOutcome {} else { throw Failure(description: "D: \(dOutcome)") }
        try check(!fm.fileExists(atPath: intermediate("D").path), "D: nothing recorded, no file left")
        let e = try MovieRecordingPipeline(url: intermediate("E"), video: nil, audio: .default, limit: nil)
        e.begin(at: CACurrentMediaTime())
        e.discard(wait: true)
        try check(!fm.fileExists(atPath: intermediate("E").path), "E: discard removed the file")
        do {
            _ = try MovieRecordingPipeline(url: intermediate("F"), video: nil, audio: .none, limit: nil)
            try check(false, "F: audio-only with no sources is refused")
        } catch MovieRecordingPipeline.PipelineError.nothingToRecord {
            try check(true, "F: audio-only with no sources is refused")
        }

        // G: a restarted take on a static screen: the recorder replays its last (old) frame to the
        // new pipeline just after `begin`. Time zero must be `begin`, not the next screen change.
        let g = try MovieRecordingPipeline(url: intermediate("G"), video: .init(width: 64, height: 64, fps: 30),
                                           audio: .none, limit: nil)
        let gBegin = CACurrentMediaTime()
        g.begin(at: gBegin)
        g.appendVideo(FrameGenerator(width: 64, height: 64).frame(barAt: 0, white: false), at: gBegin - 2)
        usleep(500_000)
        let gEnd = g.stop()
        try check(gEnd > 0.45, "G: replayed old frame starts the clock at begin (\(gEnd))")
        let gOutcome = wait { await g.finish(at: gEnd) }
        if case .saved(let recG) = gOutcome { try? fm.removeItem(at: recG.url) }

        // H: a 5K frame: too large for H.264, so HEVC (hvc1) end to end, including a re-encoded trim.
        try check(VideoEncoding.codec(width: 5120, height: 2880) == .hevc
                  && VideoEncoding.codec(width: 3840, height: 2160) == .h264
                  && VideoEncoding.codec(width: 3456, height: 2234) == .h264, "H: codec choice by size")
        let h = Script(video: (5120, 2880, 30), system: true, microphone: false, frameWindows: [-0.3...1.5],
                       markers: [0.5], stop: 1.5, feedFrom: -0.3)
        let (outcomeH, _) = try run(h, url: intermediate("H"))
        guard case .saved(let recH) = outcomeH else { throw Failure(description: "H: \(outcomeH)") }
        try export(recH.url, "H-5k", .mp4, expect: ["kind": "mp4", "duration": 1.5, "videoMarkers": [0.5],
                                                    "audioMarkers": [0.5], "audioStreams": 1, "codec": "hevc"])
        try export(recH.url, "H-5k-trim", .mp4, keeping: 0.2...1.5,
                   expect: ["kind": "mp4", "duration": 1.3, "videoMarkers": [0.3], "audioMarkers": [0.3],
                            "audioStreams": 1, "codec": "hevc"])
        try? fm.removeItem(at: recH.url)

        // Failures partway through an export must end it promptly: thrown error, nothing at the
        // destination, source kept. Covers a writer dying on either side (including while the
        // other side is idle or already done) and a reader dying mid-file, for MP4 and MP3.
        let faults: [(String, URL, OutputFormat, ClosedRange<TimeInterval>?, MovieExporter.DebugFault)] = [
            ("MP4 writer fails on video", recA.url, .mp4, nil, .init(kind: .writer, part: 0, after: 10)),
            ("MP4 writer fails on audio after video is done", recA.url, .mp4, nil, .init(kind: .writer, part: 1, after: 20)),
            ("MP4 writer fails at the first audio append", recA.url, .mp4, nil, .init(kind: .writer, part: 1, after: 0)),
            ("MP4 reader fails mid-file (re-encode)", recA.url, .mp4, 0.6...3.1, .init(kind: .reader, part: 1, after: 5)),
            ("MP4 reader fails mid-file (copy)", recA.url, .mp4, nil, .init(kind: .reader, part: 0, after: 30)),
            ("MP3 writer fails", recC.url, .mp3, nil, .init(kind: .writer, part: 1, after: 5)),
            ("MP3 reader fails mid-file", recC.url, .mp3, nil, .init(kind: .reader, part: 1, after: 5)),
        ]
        for (name, original, format, range, fault) in faults {
            let source = folder.appendingPathComponent("fault-source.mov")
            let destination = folder.appendingPathComponent("fault").appendingPathExtension(format.fileExtension)
            try? fm.removeItem(at: source)
            try? fm.removeItem(at: destination)
            try fm.copyItem(at: original, to: source)
            MovieExporter.debugFault = fault
            let started = CACurrentMediaTime()
            let result = Result { try MovieExporter.save(source, to: destination, format: format, keeping: range) }
            MovieExporter.debugFault = nil
            let seconds = CACurrentMediaTime() - started
            var failed = false
            if case .failure = result { failed = true }
            try check(failed && seconds < 3 && !fm.fileExists(atPath: destination.path) && fm.fileExists(atPath: source.path),
                      "\(name): fails in \(String(format: "%.2f", seconds)) s, no file, source kept")
            try? fm.removeItem(at: source)
        }

        // Export failure: nothing at the destination, the source kept.
        let missing = folder.appendingPathComponent("missing.mov")
        let failedDestination = folder.appendingPathComponent("never.mp4")
        try? fm.removeItem(at: failedDestination)
        try check((try? MovieExporter.save(missing, to: failedDestination, format: .mp4)) == nil
                  && !fm.fileExists(atPath: failedDestination.path), "export of an unreadable file fails cleanly")
        let audioOnlySource = folder.appendingPathComponent("C-as-mp4-source.mov")
        try? fm.removeItem(at: audioOnlySource)
        try fm.copyItem(at: recC.url, to: audioOnlySource)
        try check((try? MovieExporter.save(audioOnlySource, to: failedDestination, format: .mp4)) == nil
                  && !fm.fileExists(atPath: failedDestination.path) && fm.fileExists(atPath: audioOnlySource.path),
                  "MP4 from an audio-only take fails, keeps the source")
        try? fm.removeItem(at: audioOnlySource)

        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
        try data.write(to: folder.appendingPathComponent("manifest.json"))
    }

    // MARK: Smoke test (real capture)

    static func smoke(_ folder: URL) throws {
        guard CGPreflightScreenCaptureAccess() else {
            print("SKIPPED: no Screen Recording access for this process")
            return
        }
        let display = CGMainDisplayID()
        let bounds = CGDisplayBounds(display)
        let backing = CGDisplayCopyDisplayMode(display).map { CGFloat($0.pixelWidth) / CGFloat($0.width) } ?? 2
        let region = CaptureRegion(displayID: display, screenFrame: CGRect(origin: .zero, size: bounds.size),
                                   backingScale: backing,
                                   rect: CGRect(x: 0, y: bounds.height - 64, width: 64, height: 64))
        let size = region.pixelSize(for: .retina)

        let formats = FormatLog()
        let recorder = ScreenRecorder(movieOf: region, fps: 30, scale: .retina, capturesAudio: true)
        let movieURL = folder.appendingPathComponent("smoke-video.mov")
        let pipeline = try MovieRecordingPipeline(url: movieURL, video: .init(width: size.width, height: size.height, fps: 30),
                                                  audio: AudioSources(systemAudio: true, microphone: false), limit: nil)
        pipeline.connect(screen: recorder, microphone: nil)
        let video = recorder.onVideoFrame!, audio = recorder.onAudio!
        recorder.onVideoFrame = { formats.video($0); video($0, $1) }
        recorder.onAudio = { formats.audio($0); audio($0) }
        try wait { try await recorder.start() }
        pipeline.begin(at: CACurrentMediaTime())
        usleep(3_000_000)
        let duration = pipeline.stop()
        wait { await recorder.stop() }
        let outcome = wait { await pipeline.finish(at: duration) }
        print("video take: \(outcome); \(formats.summary)")
        if case .saved(let rec) = outcome {
            let saved = try MovieExporter.save(rec.url, to: folder.appendingPathComponent("smoke-video.mp4"), format: .mp4)
            print("exported \(saved.url.lastPathComponent) \(saved.byteCount) bytes \(saved.duration) s")
        }

        let audioFormats = FormatLog()
        let audioRecorder = ScreenRecorder.audioOnly()
        let audioURL = folder.appendingPathComponent("smoke-audio.mov")
        let audioPipeline = try MovieRecordingPipeline(url: audioURL, video: nil,
                                                       audio: AudioSources(systemAudio: true, microphone: false), limit: nil)
        audioPipeline.connect(screen: audioRecorder, microphone: nil)
        let audioOnly = audioRecorder.onAudio!
        audioRecorder.onAudio = { audioFormats.audio($0); audioOnly($0) }
        try wait { try await audioRecorder.start() }
        audioPipeline.begin(at: CACurrentMediaTime())
        usleep(2_000_000)
        let audioDuration = audioPipeline.stop()
        wait { await audioRecorder.stop() }
        let audioOutcome = wait { await audioPipeline.finish(at: audioDuration) }
        print("audio take: \(audioOutcome); \(audioFormats.summary)")
        if case .saved(let rec) = audioOutcome {
            let copy = folder.appendingPathComponent("smoke-audio-intermediate.mov")
            try? FileManager.default.copyItem(at: rec.url, to: copy)
            let saved = try MovieExporter.save(rec.url, to: folder.appendingPathComponent("smoke-audio.mp3"), format: .mp3)
            print("exported \(saved.url.lastPathComponent) \(saved.byteCount) bytes \(saved.duration) s")
        }
    }

    /// Notes the formats and counts of real captured buffers (metadata only).
    final class FormatLog: @unchecked Sendable {
        private let lock = NSLock()
        private var videoCount = 0, audioCount = 0, audioFrames = 0
        private var videoFormat = "", audioFormat = ""

        func video(_ buffer: CVPixelBuffer) {
            lock.withLock {
                videoCount += 1
                if videoFormat.isEmpty {
                    let type = CVPixelBufferGetPixelFormatType(buffer)
                    let code = String(bytes: withUnsafeBytes(of: type.bigEndian) { Array($0) }, encoding: .ascii) ?? "\(type)"
                    videoFormat = "\(code) \(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer))"
                }
            }
        }

        func audio(_ buffer: CMSampleBuffer) {
            lock.withLock {
                audioCount += 1
                audioFrames += buffer.numSamples
                if audioFormat.isEmpty, let d = buffer.formatDescription?.audioStreamBasicDescription {
                    audioFormat = "\(d.mSampleRate) Hz, \(d.mChannelsPerFrame) ch, \(d.mBitsPerChannel) bit, flags \(d.mFormatFlags)"
                }
            }
        }

        var summary: String {
            lock.withLock { "frames \(videoCount) [\(videoFormat)], audio buffers \(audioCount) (\(audioFrames) samples) [\(audioFormat)]" }
        }
    }

    // MARK: Helpers

    static func wait<T>(_ work: @escaping @Sendable () async -> T) -> T {
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached { box.value = await work(); done.signal() }
        done.wait()
        return box.value!
    }

    static func wait<T>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let box = Box<Result<T, Error>>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.value = .success(try await work()) } catch { box.value = .failure(error) }
            done.signal()
        }
        done.wait()
        return try box.value!.get()
    }

    final class Box<T>: @unchecked Sendable { var value: T? }

    /// BGRA test frames: dark grey with a moving light bar, or all white for a marker.
    final class FrameGenerator {
        let width: Int, height: Int
        private let pool: CVPixelBufferPool

        init(width: Int, height: Int) {
            self.width = width
            self.height = height
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:],
            ] as CFDictionary, &pool)
            self.pool = pool!
        }

        func frame(barAt time: Double, white: Bool) -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pb = buffer!
            CVPixelBufferLockBaseAddress(pb, [])
            let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pb)
            let barWidth = max(width / 20, 2)
            let barX = Int((time + 1) * Double(width) / 2) % max(width - barWidth, 1)
            for y in 0..<height {
                let row = base + y * stride
                memset(row, white ? 235 : 40, width * 4)
                if !white { memset(row + barX * 4, 200, barWidth * 4) }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            return pb
        }
    }

    /// Test tones: a quiet tone, or a loud one while `loud(time)` is true, sample-accurately.
    enum Tone {
        static func buffer(start: TimeInterval, frames: Int, channels: Int, nonInterleaved: Bool, frequency: Double,
                           loudFrequency: Double, loud: (TimeInterval) -> Bool) -> CMSampleBuffer {
            let rate = 48_000.0
            var samples = [Float](repeating: 0, count: frames * channels)
            for i in 0..<frames {
                let t = start + Double(i) / rate
                let isLoud = loud(t)
                let value = Float((isLoud ? 0.6 : 0.05) * sin(2 * .pi * (isLoud ? loudFrequency : frequency) * t))
                for c in 0..<channels {
                    samples[nonInterleaved ? c * frames + i : i * channels + c] = value
                }
            }
            var asbd = AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | (nonInterleaved ? kAudioFormatFlagIsNonInterleaved : 0),
                mBytesPerPacket: UInt32(nonInterleaved ? 4 : 4 * channels), mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(nonInterleaved ? 4 : 4 * channels), mChannelsPerFrame: UInt32(channels),
                mBitsPerChannel: 32, mReserved: 0)
            var format: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                           magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
            let byteCount = samples.count * 4
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: byteCount, blockAllocator: nil,
                                               customBlockSource: nil, offsetToData: 0, dataLength: byteCount,
                                               flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            samples.withUnsafeBytes {
                _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0,
                                                  dataLength: byteCount)
            }
            var buffer: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: frames,
                presentationTimeStamp: CMTime(seconds: start, preferredTimescale: 1_000_000_000),
                packetDescriptions: nil, sampleBufferOut: &buffer)
            return buffer!
        }
    }
}

extension CaptureRegion {
    /// A region without an `NSScreen` (the self-test runs before AppKit is up).
    init(displayID: CGDirectDisplayID, screenFrame: CGRect, backingScale: CGFloat, rect: CGRect) {
        self.displayID = displayID
        self.screenFrame = screenFrame
        self.backingScale = backingScale
        self.rect = rect
    }
}
#endif
