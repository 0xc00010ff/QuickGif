import Foundation
import QuartzCore

/// A finished recording on disk.
struct SavedRecording {
    let url: URL
    let format: OutputFormat
    let byteCount: Int
    let duration: TimeInterval
}

enum RecordingOutcome {
    case saved(SavedRecording)
    case nothingRecorded
    case failed(Error)
}

/// The recording clock and output file of one take, whatever it is saved as.
///
/// `RecordingPipeline` (GIF) and `MovieRecordingPipeline` (MP4 and audio-only) share this
/// contract so the session can drive either one:
///
/// 1. Create the pipeline, connect the recorders, start them (possibly during the
///    countdown’s last second).
/// 2. `begin(at:)` when the countdown ends: media before that instant is dropped.
/// 3. `setPaused` any number of times: paused time is cut out of the recording.
/// 4. `stop()` freezes the clock and returns the final duration (capped at the limit).
/// 5. Stop the recorders, then `finish(at:)` with that duration.
///
/// Or, at any point, `discard(wait:)` to throw the take away (Restart, cancelled countdown).
/// All times are host-clock seconds (`CACurrentMediaTime()`), the clock media timestamps use.
/// Every method is safe to call from any thread.
protocol CapturePipeline: AnyObject {
    /// The file being written. For a reviewed recording this is a temporary file.
    var url: URL { get }
    /// What the finished take will be saved as.
    var format: OutputFormat { get }
    func begin(at hostTime: TimeInterval)
    func setPaused(_ paused: Bool, now: TimeInterval)
    /// Recording time so far, excluding pauses.
    func elapsed(now: TimeInterval) -> TimeInterval
    /// Freezes the clock and drops media after this instant. Returns the final duration.
    func stop(now: TimeInterval) -> TimeInterval
    /// Call after the recorders have stopped delivering media.
    func finish(at end: TimeInterval) async -> RecordingOutcome
    /// Abandons the recording and removes any partial file.
    /// `wait` returns only once the file is gone, so the same URL can be reused at once.
    func discard(wait: Bool)
}

extension CapturePipeline {
    func setPaused(_ paused: Bool) { setPaused(paused, now: CACurrentMediaTime()) }
    func elapsed() -> TimeInterval { elapsed(now: CACurrentMediaTime()) }
    func stop() -> TimeInterval { stop(now: CACurrentMediaTime()) }
    func discard() { discard(wait: false) }
}
