import AppKit
import Observation

/// Delay before recording starts, in seconds. `.now` starts immediately.
enum StartDelay: Int, CaseIterable, Identifiable {
    case now = 0
    case one = 1
    case three = 3
    case five = 5
    case ten = 10

    var id: Int { rawValue }
    var label: String { self == .now ? "Now" : "\(rawValue)s" }
}

/// Maximum recording length. Recording stops automatically when reached.
enum MaxDuration: Hashable, Codable {
    case off
    case seconds(Int)

    /// Quick-select presets shown in the options panel. "Custom" is any other `.seconds` value.
    static let presets: [MaxDuration] = [.off, .seconds(3), .seconds(6), .seconds(30), .seconds(60)]

    var seconds: Int? {
        if case .seconds(let s) = self { return s }
        return nil
    }

    var isPreset: Bool { MaxDuration.presets.contains(self) }

    var label: String {
        switch self {
        case .off: return "Off"
        case .seconds(let s): return "\(s)s"
        }
    }
}

/// Output pixel density. `.points` is 1 pixel per point (small files, LICEcap-like);
/// `.retina` captures at the display's native backing scale.
enum CaptureScale: Int, CaseIterable, Codable, Identifiable {
    case points = 1
    case retina = 2

    var id: Int { rawValue }
    var label: String { self == .points ? "1x" : "Retina" }
}

/// What a recording is saved as.
enum OutputFormat: String, CaseIterable, Codable, Identifiable {
    case gif
    case mp4
    /// Audio only: no screen region.
    case mp3

    /// The video formats a screen recording can be saved as.
    static let videoFormats: [OutputFormat] = [.gif, .mp4]

    var id: String { rawValue }
    var fileExtension: String { rawValue }
    var displayName: String {
        switch self {
        case .gif: return "GIF"
        case .mp4: return "MP4"
        case .mp3: return "MP3"
        }
    }
    var isVideo: Bool { self != .mp3 }
}

/// Which sounds a recording captures.
struct AudioSources: Equatable, Codable {
    /// Everything the Mac plays (ScreenCaptureKit), except QuickGif’s own sounds.
    var systemAudio: Bool
    /// The default input device.
    var microphone: Bool

    static let none = AudioSources(systemAudio: false, microphone: false)
    /// Computer audio on, microphone off: the microphone needs a permission prompt, so it is opt-in.
    static let `default` = AudioSources(systemAudio: true, microphone: false)

    var isEmpty: Bool { !systemAudio && !microphone }
}

/// Everything the user can tweak before recording.
struct RecordingOptions: Equatable, Codable {
    static let fpsChoices = [5, 10, 15, 20, 30]
    static let mp4FPSChoices = [15, 24, 30, 60]
    static let defaultDirectory = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser

    /// GIF frame rate. MP4 has its own (`mp4FPS`): the sensible ranges differ.
    var fps: Int = 10
    /// GIF pixel density. MP4 has its own (`mp4Scale`).
    var scale: CaptureScale = .points
    /// What a screen recording is saved as: `.gif` or `.mp4` (never `.mp3`).
    var videoFormat: OutputFormat = .gif
    var mp4FPS: Int = 30
    var mp4Scale: CaptureScale = .retina
    /// Sounds recorded into an MP4. Empty means a silent MP4 with no audio track.
    var mp4Audio: AudioSources = .default
    /// Sounds captured by an audio-only (MP3) recording. Must not be empty to record.
    var audioOnlySources: AudioSources = .default
    var maxDuration: MaxDuration = .off
    var saveDirectory: URL = RecordingOptions.defaultDirectory
    /// Base file name without extension. Empty means "auto": `QuickGif 2026-11-01 at 14.22.05`.
    var fileName: String = ""
    /// Open the trim/review window after Stop instead of saving straight away.
    var reviewBeforeSaving: Bool = true

    enum CodingKeys: String, CodingKey {
        case fps, scale, videoFormat, mp4FPS, mp4Scale, mp4Audio, audioOnlySources
        case maxDuration, saveDirectory, fileName, reviewBeforeSaving
    }

    /// Frame rate a screen recording in `format` captures at.
    func fps(for format: OutputFormat) -> Int {
        format == .mp4 ? mp4FPS : fps
    }

    /// Pixel density a screen recording in `format` captures at.
    func scale(for format: OutputFormat) -> CaptureScale {
        format == .mp4 ? mp4Scale : scale
    }

    /// Sounds a recording in `format` captures. GIFs have none.
    func audioSources(for format: OutputFormat) -> AudioSources {
        switch format {
        case .gif: return .none
        case .mp4: return mp4Audio
        case .mp3: return audioOnlySources
        }
    }

    static func autoFileName(for date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "QuickGif \(f.string(from: date))"
    }

    /// Final output URL: uses `fileName` (or the auto name), appends the format’s extension,
    /// and adds " 2", " 3", … if a file already exists. A typed `.gif`, `.mp4` or `.mp3` is
    /// dropped first, so "Demo.gif" saved as MP4 becomes "Demo.mp4", not "Demo.gif.mp4".
    func resolvedOutputURL(for format: OutputFormat = .gif, now: Date = Date()) -> URL {
        var base = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = RecordingOptions.autoFileName(for: now) }
        let lowered = base.lowercased()
        if let typed = OutputFormat.allCases.first(where: { lowered.hasSuffix(".\($0.fileExtension)") }),
           base.count > typed.fileExtension.count + 1 {
            base = String(base.dropLast(typed.fileExtension.count + 1))
        }
        base = base.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")

        return saveDirectory.appendingPathComponent(base).appendingPathExtension(format.fileExtension).deduplicated()
    }
}

extension RecordingOptions {
    /// Tolerant decoding: keys missing from older saved preferences keep their defaults,
    /// and values that are no longer offered fall back to the default.
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fps = (try? c.decodeIfPresent(Int.self, forKey: .fps)) ?? fps
        scale = (try? c.decodeIfPresent(CaptureScale.self, forKey: .scale)) ?? scale
        if let format = try? c.decodeIfPresent(OutputFormat.self, forKey: .videoFormat), format.isVideo {
            videoFormat = format
        }
        if let mp4FPS = try? c.decodeIfPresent(Int.self, forKey: .mp4FPS), Self.mp4FPSChoices.contains(mp4FPS) {
            self.mp4FPS = mp4FPS
        }
        mp4Scale = (try? c.decodeIfPresent(CaptureScale.self, forKey: .mp4Scale)) ?? mp4Scale
        mp4Audio = (try? c.decodeIfPresent(AudioSources.self, forKey: .mp4Audio)) ?? mp4Audio
        audioOnlySources = (try? c.decodeIfPresent(AudioSources.self, forKey: .audioOnlySources)) ?? audioOnlySources
        maxDuration = (try? c.decodeIfPresent(MaxDuration.self, forKey: .maxDuration)) ?? maxDuration
        saveDirectory = (try? c.decodeIfPresent(URL.self, forKey: .saveDirectory)) ?? saveDirectory
        fileName = (try? c.decodeIfPresent(String.self, forKey: .fileName)) ?? fileName
        reviewBeforeSaving = (try? c.decodeIfPresent(Bool.self, forKey: .reviewBeforeSaving)) ?? reviewBeforeSaving
    }
}

extension URL {
    /// This file URL if nothing exists there yet, otherwise the first free "name 2.ext", "name 3.ext", …
    func deduplicated() -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return self }
        let folder = deletingLastPathComponent()
        let base = deletingPathExtension().lastPathComponent
        let ext = pathExtension
        var n = 2
        while true {
            let candidate = folder.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }
}

/// A rectangle on one display, chosen by the user.
///
/// `rect` and `screenFrame` are in Cocoa global coordinates (points; origin at the
/// bottom-left of the primary display, y grows upward), exactly as `NSScreen.frame`
/// and `NSEvent.mouseLocation` report them.
struct CaptureRegion: Equatable {
    var displayID: CGDirectDisplayID
    var screenFrame: CGRect
    var backingScale: CGFloat
    var rect: CGRect

    /// Creates a region for `rect` (Cocoa global coords) on `screen`. Returns nil if too small.
    init?(rect: CGRect, screen: NSScreen) {
        let r = rect.standardized.integral.intersection(screen.frame)
        guard r.width >= 16, r.height >= 16,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return nil }
        self.displayID = CGDirectDisplayID(number.uint32Value)
        self.screenFrame = screen.frame
        self.backingScale = screen.backingScaleFactor
        self.rect = r
    }

    /// `rect` expressed in the display's own coordinate space: origin at the display's
    /// top-left corner, y grows downward, in points. This is what
    /// `SCStreamConfiguration.sourceRect` expects for a display content filter.
    var rectInDisplayCoordinates: CGRect {
        CGRect(x: rect.minX - screenFrame.minX,
               y: screenFrame.maxY - rect.maxY,
               width: rect.width,
               height: rect.height)
    }

    /// Output size in pixels for the given scale. Always even numbers (video-friendly).
    func pixelSize(for scale: CaptureScale) -> (width: Int, height: Int) {
        let factor: CGFloat = scale == .points ? 1 : backingScale
        var w = Int((rect.width * factor).rounded())
        var h = Int((rect.height * factor).rounded())
        if w % 2 == 1 { w += 1 }
        if h % 2 == 1 { h += 1 }
        return (max(w, 2), max(h, 2))
    }

    var screen: NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
    }
}

/// Persisted user options (UserDefaults). Observable so SwiftUI panels update live.
@Observable
final class Preferences {
    static let shared = Preferences()

    private static let key = "QuickGif.RecordingOptions"

    var options: RecordingOptions {
        didSet { save() }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Preferences.key),
           let decoded = try? JSONDecoder().decode(RecordingOptions.self, from: data) {
            var o = decoded
            o.fileName = "" // the name is per-recording; never persisted
            if !FileManager.default.fileExists(atPath: o.saveDirectory.path) {
                o.saveDirectory = RecordingOptions.defaultDirectory
            }
            options = o
        } else {
            options = RecordingOptions()
        }
    }

    private func save() {
        var o = options
        o.fileName = ""
        if let data = try? JSONEncoder().encode(o) {
            UserDefaults.standard.set(data, forKey: Preferences.key)
        }
    }
}
