@preconcurrency import AVFoundation
import CoreMedia
import os

/// Records the default input device with AVCaptureSession.
///
/// (ScreenCaptureKit can capture the microphone too, but only from macOS 15.)
///
/// Sample buffers arrive on a private serial background queue via `onAudio`, as 48 kHz mono
/// Float32 PCM, with presentation times converted to the host clock (`CACurrentMediaTime()`),
/// the clock ScreenCaptureKit uses, so microphone and screen line up.
///
/// Never prompts: `start()` throws `permissionDenied` unless the user has already granted
/// access (see `MicrophonePermission`). Recording uses whichever input is the system default
/// when it starts; it does not follow later changes of the default.
final class MicrophoneRecorder: @unchecked Sendable {
    enum RecorderError: Error, LocalizedError {
        case permissionDenied
        case noInputDevice
        case cannotStart
        case deviceDisconnected
        case alreadyStarted

        var errorDescription: String? {
            switch self {
            case .permissionDenied: return "Microphone access is required."
            case .noInputDevice: return "No microphone is connected."
            case .cannotStart: return "The microphone couldn’t be started."
            case .deviceDisconnected: return "The microphone was disconnected."
            case .alreadyStarted: return "Recording has already started."
            }
        }
    }

    static let sampleRate = 48_000
    static let channelCount = 1

    /// Called on a background serial queue for every sample buffer. Safe to change while capturing.
    var onAudio: ((CMSampleBuffer) -> Void)? {
        get { lock.withLock { audioHandler } }
        set { lock.withLock { audioHandler = newValue } }
    }
    private var audioHandler: ((CMSampleBuffer) -> Void)?
    /// Called on the main queue if capture stops unexpectedly (device unplugged, hardware error…).
    var onError: ((Error) -> Void)?
    /// The device being recorded, once started.
    var deviceName: String? { lock.withLock { device?.localizedName } }

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "QuickGif", category: "MicrophoneRecorder")

    /// AVCaptureSession’s start and stop block, so they run here rather than on the caller’s thread.
    private let sessionQueue = DispatchQueue(label: "QuickGif.MicrophoneRecorder.session")
    private let outputQueue = DispatchQueue(label: "QuickGif.MicrophoneRecorder.output", qos: .userInitiated)
    private let lock = NSLock()
    // Guarded by `lock`.
    private var session: AVCaptureSession?
    private var device: AVCaptureDevice?
    private var delegate: SampleDelegate?
    private var observers: [NSObjectProtocol] = []
    private var started = false
    private var stopped = false
    private var errorReported = false

    init() {}

    /// Starts recording the default input device. Throws if access was not granted, there is
    /// no input device, or it cannot be opened.
    func start() async throws {
        guard MicrophonePermission.status == .granted else { throw RecorderError.permissionDenied }
        let wasStarted = lock.withLock { () -> Bool in
            defer { started = true }
            return started
        }
        guard !wasStarted else { throw RecorderError.alreadyStarted }
        guard let device = AVCaptureDevice.default(for: .audio) else { throw RecorderError.noInputDevice }

        let session = AVCaptureSession()
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            if MicrophonePermission.status != .granted { throw RecorderError.permissionDenied }
            throw error
        }
        let output = AVCaptureAudioDataOutput()
        // Ask for exactly the format the movie pipeline stores, so nothing downstream resamples.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: Self.channelCount,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let delegate = SampleDelegate(recorder: self, session: session)
        output.setSampleBufferDelegate(delegate, queue: outputQueue)

        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            delegate.release()
            throw RecorderError.cannotStart
        }
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()

        let center = NotificationCenter.default
        let observers = [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) {
                [weak self] note in
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error ?? RecorderError.cannotStart
                self?.captureDidFail(with: error)
            },
            center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil) {
                [weak self] _ in
                self?.captureDidFail(with: RecorderError.deviceDisconnected)
            },
        ]

        let stoppedEarly = lock.withLock { () -> Bool in
            if !stopped {
                self.session = session
                self.device = device
                self.delegate = delegate
                self.observers = observers
            }
            return stopped
        }
        if stoppedEarly {
            observers.forEach(center.removeObserver)
            delegate.release()
            return
        }

        let running = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            sessionQueue.async {
                session.startRunning()
                continuation.resume(returning: session.isRunning)
            }
        }
        guard running else {
            teardown()
            if MicrophonePermission.status != .granted { throw RecorderError.permissionDenied }
            throw RecorderError.cannotStart
        }
        // stop() raced with startRunning(); make sure the session does not keep running.
        if isStopped {
            await stopSession(session)
            teardown()
        }
    }

    /// Stops recording. Safe to call more than once, and before or during `start()`.
    /// No sample buffers are delivered after this returns.
    func stop() async {
        let (alreadyStopped, session) = lock.withLock { () -> (Bool, AVCaptureSession?) in
            defer { stopped = true }
            return (stopped, self.session)
        }
        guard !alreadyStopped else { return }
        if let session { await stopSession(session) }
        teardown()
    }

    // MARK: - Private

    private var isStopped: Bool {
        lock.withLock { stopped }
    }

    private func stopSession(_ session: AVCaptureSession) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sessionQueue.async {
                if session.isRunning { session.stopRunning() }
                continuation.resume()
            }
        }
        // Barrier: a delegate callback that began before `stopped` was set finishes now;
        // later ones see `stopped` and return without calling `onAudio`.
        outputQueue.sync {}
    }

    /// Drops the session, removes observers and breaks the recorder <-> delegate cycle.
    private func teardown() {
        let (delegate, observers) = lock.withLock { () -> (SampleDelegate?, [NSObjectProtocol]) in
            stopped = true
            defer {
                self.session = nil
                self.delegate = nil
                self.observers = []
            }
            return (self.delegate, self.observers)
        }
        observers.forEach(NotificationCenter.default.removeObserver)
        delegate?.release()
    }

    /// Runs on `outputQueue`.
    fileprivate func handle(_ sampleBuffer: CMSampleBuffer, session: AVCaptureSession) {
        guard sampleBuffer.isValid, sampleBuffer.numSamples > 0 else { return }
        let handler = lock.withLock { stopped ? nil : audioHandler }
        guard let handler, let retimed = Self.onHostClock(sampleBuffer, session: session) else { return }
        handler(retimed)
    }

    /// The same samples with the presentation time moved from the session’s clock (usually the
    /// audio device’s) to the host clock.
    private static func onHostClock(_ sampleBuffer: CMSampleBuffer, session: AVCaptureSession) -> CMSampleBuffer? {
        let hostClock = CMClockGetHostTimeClock()
        guard let clock = session.synchronizationClock, clock != hostClock else { return sampleBuffer }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid else { return nil }
        let hostPTS = CMSyncConvertTime(pts, from: clock, to: hostClock)
        guard hostPTS.isValid else { return nil }
        let rate = (sampleBuffer.formatDescription?.audioStreamBasicDescription?.mSampleRate).map { Int32($0) }
            ?? Int32(sampleRate)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: rate),
                                        presentationTimeStamp: hostPTS, decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer,
                                                           sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                                           sampleBufferOut: &copy)
        return status == noErr ? copy : nil
    }

    private func captureDidFail(with error: Error) {
        let shouldReport = lock.withLock { () -> Bool in
            defer { errorReported = true }
            return !errorReported && !stopped
        }
        guard shouldReport else { return }
        Self.logger.error("Microphone capture failed: \(error.localizedDescription, privacy: .public)")
        DispatchQueue.main.async { [self] in
            onError?(error)
            Task { await self.stop() }
        }
    }
}

/// Receives AVCaptureAudioDataOutput callbacks. Holds the recorder strongly while capturing so
/// the recorder stays alive even if the caller drops its reference; `release()` breaks that cycle.
private final class SampleDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var recorder: MicrophoneRecorder?
    private weak var session: AVCaptureSession?

    init(recorder: MicrophoneRecorder, session: AVCaptureSession) {
        self.recorder = recorder
        self.session = session
    }

    func release() {
        lock.withLock { recorder = nil }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let recorder = lock.withLock({ recorder }), let session else { return }
        recorder.handle(sampleBuffer, session: session)
    }
}
