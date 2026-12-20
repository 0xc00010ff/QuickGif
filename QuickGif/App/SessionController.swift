import AppKit
import QuartzCore

/// Drives one recording at a time:
/// idle → selecting | choosingAudio → countdown(n) → starting → recording(paused:) → saving → (reviewing →) idle.
///
/// The format decides only what is set up (`CaptureSession`) and where the controls go;
/// every format moves through the same states.
@MainActor
final class SessionController {
    enum State: Equatable {
        case idle
        /// The selection overlay and its options panel are up.
        case selecting
        /// The audio-only options panel is up.
        case choosingAudio
        case countdown(Int)
        /// Setup is gone; waiting for the recorders to start.
        case starting
        case recording(paused: Bool)
        /// Finishing the file, and, without review, saving it to its destination.
        case saving
        /// The review window is open on the finished recording.
        case reviewing
    }

    private(set) var state: State = .idle

    var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    /// What a take records, decided when Record (or a delay) is chosen.
    private struct Target {
        let format: OutputFormat
        /// Nil for audio only.
        let region: CaptureRegion?
        let screen: NSScreen?
        /// Audio only: where the bottom centre of the controls goes (where the palette was).
        let controlsAnchor: NSPoint?
    }

    // Setup and countdown.
    private var overlay: SelectionOverlayController?
    private var audioPanel: AudioOptionsPanel?
    private var countdownHUD: CountdownHUD?
    private var countdownTimer: Timer?
    private var countdownTarget: Target?
    private var keyMonitor: Any?

    // Capture. `capture` exists from the moment the recorders are started (possibly
    // during the countdown's last second) until the file is saved or discarded.
    private var capture: CaptureSession?
    private var controlsAnchor: NSPoint?
    private var captureIsRunning = false
    private var borderWindow: RecordingBorderWindow?
    private var controlsPanel: RecordingControlsPanel?
    private var controlsModel: RecordingControlsModel?
    private var elapsedTimer: Timer?

    private var permissionWindow: PermissionWindow?
    private var didRequestPermission = false
    private var toast: ToastPanel?
    /// The toast while it is a saving notice; it becomes the result.
    private var savingNotice: ToastPanel?
    /// Where the saving notice goes; looked up when it appears, in case the display went.
    private var savingDisplay: CGDirectDisplayID?
    private var review: ReviewController?
    private var palette: StartPalette?
    /// Esc during setup started from the palette goes back to the palette.
    private var returnToPalette = false
    private var terminationReply: (() -> Void)?
    private var screenObserver: NSObjectProtocol?

    init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensDidChange() }
        }
    }

    // MARK: Palette

    /// The Dock icon's action: a small floating toolbar to start from, so the screen
    /// can be arranged before the selection overlay covers it. In any other state it
    /// brings forward whatever is in progress.
    func showPalette() {
        switch state {
        case .reviewing:
            review?.bringToFront()
            return
        case .choosingAudio:
            audioPanel?.reveal()
            return
        case .selecting:
            NSApp.activate()
            return
        case .recording:
            controlsPanel?.orderFrontRegardless()
            return
        case .idle:
            break
        case .countdown, .starting, .saving:
            return
        }
        guard ScreenCapturePermission.isGranted else {
            showPermissionWindow()
            return
        }
        toast?.dismiss(animated: false)
        if palette == nil {
            let palette = StartPalette()
            palette.onSelectArea = { [weak self] in self?.startFromPalette(entireScreen: false) }
            palette.onEntireScreen = { [weak self] in self?.startFromPalette(entireScreen: true) }
            palette.onAudioOnly = { [weak self] in self?.beginAudioOnly() }
            palette.onClose = { [weak self] in self?.closePalette() }
            self.palette = palette
        }
        palette?.present()
    }

    private func startFromPalette(entireScreen: Bool) {
        palette?.orderOut(nil)
        returnToPalette = true
        beginSelection(entireScreen: entireScreen)
        if state != .selecting { closePalette() }
    }

    private func closePalette() {
        palette?.orderOut(nil)
        palette?.close()
        palette = nil
        returnToPalette = false
    }

    // MARK: Selection

    /// Opens the selection overlay; `entireScreen` preselects the screen under the pointer.
    func beginSelection(entireScreen: Bool = false) {
        if state == .reviewing {
            review?.bringToFront()
            return
        }
        guard state == .idle else { return }
        guard ScreenCapturePermission.isGranted else {
            showPermissionWindow()
            return
        }
        permissionWindow?.close()
        permissionWindow = nil
        guard !NSScreen.screens.isEmpty else {
            NSSound.beep()
            return
        }
        toast?.dismiss(animated: false)

        let overlay = SelectionOverlayController()
        overlay.onStart = { [weak self] region, delay in self?.startSelection(region, delay: delay) }
        overlay.onOpenMicrophoneSettings = { [weak self] in
            guard let self, self.state == .selecting else { return }
            // Same as Esc (back to the palette if it came from there), then Settings on top.
            self.cancelSetup()
            MicrophonePermission.openSystemSettings()
        }
        self.overlay = overlay
        state = .selecting
        installKeyMonitor()
        overlay.show()
        if entireScreen { overlay.selectEntireScreen() }
    }

    private func startSelection(_ region: CaptureRegion, delay: StartDelay) {
        guard state == .selecting else { return }
        let format = Preferences.shared.options.videoFormat
        start(Target(format: format, region: region, screen: region.screen, controlsAnchor: nil), delay: delay)
    }

    // MARK: Audio only

    /// Opens the audio options in place of the palette.
    func beginAudioOnly() {
        switch state {
        case .reviewing: review?.bringToFront(); return
        case .choosingAudio: audioPanel?.reveal(); return
        case .idle: break
        default: return
        }
        toast?.dismiss(animated: false)
        var anchor: NSRect?
        if let palette {
            if palette.isVisible { anchor = palette.frame }
            palette.orderOut(nil)
            returnToPalette = true
        }

        let model = AudioOptionsModel()
        model.onStart = { [weak self] delay in self?.startAudio(delay: delay) }
        model.onClose = { [weak self] in self?.cancelSetup() }
        model.onChooseFolder = { [weak self] in
            // Let the menu finish tracking before running a modal panel.
            Task { @MainActor in
                guard self?.state == .choosingAudio else { return }
                SaveFolderPanel.run()
                self?.audioPanel?.reveal()
            }
        }
        let panel = AudioOptionsPanel(model: model)
        audioPanel = panel
        state = .choosingAudio
        MicrophoneAccess.shared.refresh()
        installKeyMonitor()
        panel.present(anchoredTo: anchor)
    }

    private func startAudio(delay: StartDelay) {
        guard state == .choosingAudio, let panel = audioPanel else { return }
        guard !Preferences.shared.options.usableAudioSources(for: .mp3).isEmpty else {
            NSSound.beep()
            return
        }
        panel.endEditing()
        let target = Target(format: .mp3, region: nil, screen: panel.screen ?? NSScreen.main,
                            controlsAnchor: NSPoint(x: panel.frame.midX, y: panel.frame.minY))
        start(target, delay: delay)
    }

    // MARK: Setup

    /// Esc or ✕ during setup: back to the palette if it came from there.
    private func cancelSetup() {
        tearDownSetup()
        guard !becomeIdle() else { return }
        if returnToPalette, let palette { palette.present() }
    }

    private func tearDownSetup() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownTarget = nil
        countdownHUD?.orderOut(nil)
        countdownHUD?.close()
        countdownHUD = nil
        overlay?.close()
        overlay = nil
        audioPanel?.orderOut(nil)
        audioPanel?.close()
        audioPanel = nil
        removeKeyMonitor()
    }

    private func start(_ target: Target, delay: StartDelay) {
        if delay == .now {
            closePalette()
            tearDownSetup()
            state = .starting
            guard startCapture(target) else { return }
            capture?.begin(at: CACurrentMediaTime())
        } else {
            beginCountdown(target, seconds: delay.rawValue)
        }
    }

    // MARK: Countdown

    private func beginCountdown(_ target: Target, seconds: Int) {
        let hud: CountdownHUD
        if let region = target.region {
            overlay?.enterCountdown()
            hud = CountdownHUD(seconds: seconds, centeredOn: region.rect, screenFrame: region.screenFrame)
        } else {
            audioPanel?.hideForCountdown()
            let frame = (target.screen ?? NSScreen.main)?.frame ?? .zero
            hud = CountdownHUD(seconds: seconds, centeredOn: frame, screenFrame: frame)
        }
        hud.orderFrontRegardless()
        countdownHUD = hud
        state = .countdown(seconds)
        // ScreenCaptureKit takes a moment to deliver its first frame, so start it during the last second.
        if seconds == 1, !startCapture(target) { return }

        countdownTarget = target
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.countdownTick() }
        }
    }

    private func countdownTick() {
        guard case .countdown(let n) = state, let target = countdownTarget else { return }
        let remaining = n - 1
        guard remaining > 0 else {
            countdownDidFinish()
            return
        }
        state = .countdown(remaining)
        countdownHUD?.remaining = remaining
        if remaining == 1 { _ = startCapture(target) }
    }

    private func countdownDidFinish() {
        capture?.begin(at: CACurrentMediaTime())
        closePalette()
        tearDownSetup()
        if captureIsRunning {
            enterRecording()
        } else {
            state = .starting
        }
    }

    /// Esc during a countdown: back to the setup it came from.
    private func cancelCountdown() {
        guard case .countdown = state else { return }
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownTarget = nil
        countdownHUD?.orderOut(nil)
        countdownHUD?.close()
        countdownHUD = nil
        abandonCapture()
        if let audioPanel {
            audioPanel.reveal()
            state = .choosingAudio
        } else {
            overlay?.exitCountdown()
            state = .selecting
        }
    }

    // MARK: Capture

    /// Creates the pipeline and starts the recorders. On failure, tears everything down,
    /// reports the error and returns false.
    @discardableResult
    private func startCapture(_ target: Target) -> Bool {
        let session: CaptureSession
        do {
            session = try CaptureSession(format: target.format, region: target.region, screen: target.screen,
                                         options: Preferences.shared.options)
        } catch {
            failToStart(error)
            return false
        }
        session.onRecorderError = { [weak self, weak session] error in
            guard let self, let session, self.capture === session else { return }
            switch self.state {
            // Display gone, stream died or microphone unplugged: keep what was captured.
            case .recording: self.stopRecording()
            case .countdown, .starting: self.failToStart(error)
            default: break
            }
        }
        capture = session
        controlsAnchor = target.controlsAnchor
        captureIsRunning = false

        Task { @MainActor [weak self] in
            do {
                try await session.start()
                self?.captureDidStart(session)
            } catch {
                self?.captureDidFail(session, error)
            }
        }
        return true
    }

    private func captureDidStart(_ session: CaptureSession) {
        guard capture === session else { return }
        captureIsRunning = true
        if state == .starting { enterRecording() }
    }

    private func captureDidFail(_ session: CaptureSession, _ error: Error) {
        guard capture === session else { return }
        failToStart(error)
    }

    private func failToStart(_ error: Error) {
        if let capture {
            self.capture = nil
            capture.discard()
        }
        captureIsRunning = false
        tearDownSetup()
        closePalette()
        guard !becomeIdle() else { return }
        if (error as? ScreenRecorder.RecorderError) == .permissionDenied {
            showPermissionWindow()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Couldn’t start recording"
        alert.informativeText = error.localizedDescription
        let microphoneDenied = (error as? MicrophoneRecorder.RecorderError) == .permissionDenied
        if microphoneDenied {
            alert.informativeText = "QuickGif isn’t allowed to use the microphone. Allow it in System Settings under Privacy & Security › Microphone, or turn Microphone off."
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Open System Settings")
        }
        NSApp.activate()
        if alert.runModal() == .alertSecondButtonReturn, microphoneDenied {
            MicrophonePermission.openSystemSettings()
        }
    }

    /// Stops recorders that were started early for a countdown that was then cancelled.
    private func abandonCapture(then completion: (() -> Void)? = nil) {
        guard let capture else { completion?(); return }
        self.capture = nil
        captureIsRunning = false
        capture.discard(then: completion)
    }

    // MARK: Recording

    private func enterRecording() {
        guard let capture else { return }
        state = .recording(paused: false)
        // The typed name applied to this recording only.
        Preferences.shared.options.fileName = ""

        if terminationReply != nil {
            stopRecording()
            return
        }

        let model = RecordingControlsModel(limit: capture.limit, showsLevel: capture.hasAudio)
        model.onTogglePause = { [weak self] in self?.togglePause() }
        model.onRestart = { [weak self] in self?.restartRecording() }
        model.onStop = { [weak self] in self?.stopRecording() }
        let panel = RecordingControlsPanel(model: model)

        if let region = capture.region {
            let border = RecordingBorderWindow(around: region.rect)
            border.orderFrontRegardless()
            borderWindow = border
            panel.place(near: region.rect, on: region.screenFrame)
        } else {
            placeFloatingControls(panel, screen: capture.screen)
        }
        panel.orderFrontRegardless()
        controlsPanel = panel
        controlsModel = model
        capture.onLevel = { [weak model] level in model?.level = level }

        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateElapsed() }
        }
    }

    /// Audio only: the bar sits where the palette was, at the bottom centre of the screen.
    private func placeFloatingControls(_ panel: RecordingControlsPanel, screen: NSScreen?) {
        let area = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        let anchor = controlsAnchor.flatMap { NSPointInRect($0, area.insetBy(dx: 0, dy: -1)) ? $0 : nil }
            ?? NSPoint(x: area.midX, y: area.minY + 72)
        panel.place(bottomCenter: anchor, on: area)
    }

    private func updateElapsed() {
        guard let capture, isRecording else { return }
        let elapsed = capture.elapsed()
        controlsModel?.elapsed = elapsed
        if let limit = capture.limit, elapsed >= limit { stopRecording() }
    }

    func togglePause() {
        guard case .recording(let paused) = state, let capture else { return }
        capture.setPaused(!paused)
        state = .recording(paused: !paused)
        borderWindow?.isPaused = !paused
        controlsModel?.isPaused = !paused
        controlsModel?.elapsed = capture.elapsed()
    }

    /// Throws the current take away and records again from 0:00.
    /// The streams keep running, so there is no startup gap.
    func restartRecording() {
        guard isRecording, let capture else { return }
        do {
            try capture.restart()
        } catch {
            // The output folder went away mid-recording; there is nothing left to save.
            self.capture = nil
            captureIsRunning = false
            hideRecordingChrome()
            capture.discard()
            guard !becomeIdle() else { return }
            showToast(.message(title: "Couldn’t restart the recording", detail: error.localizedDescription),
                      on: capture.screen)
            return
        }
        state = .recording(paused: false)
        borderWindow?.isPaused = false
        controlsModel?.isPaused = false
        controlsModel?.elapsed = 0
    }

    func stopRecording() {
        guard isRecording, let capture else { return }
        state = .saving
        let finishing = capture.stop()
        hideRecordingChrome()

        Task { @MainActor [weak self] in
            let outcome = await finishing.value
            await self?.didFinishRecording(outcome, capture: capture)
        }
    }

    private func hideRecordingChrome() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        capture?.onLevel = nil
        borderWindow?.orderOut(nil)
        borderWindow?.close()
        borderWindow = nil
        controlsPanel?.orderOut(nil)
        controlsPanel?.close()
        controlsPanel = nil
        controlsModel = nil
    }

    // MARK: Saving

    private func didFinishRecording(_ outcome: RecordingOutcome, capture: CaptureSession) async {
        self.capture = nil
        captureIsRunning = false
        let format = capture.format

        guard case .saved(let recording) = outcome else {
            guard !becomeIdle() else { return }
            if case .failed(let error) = outcome {
                showToast(.message(title: "Couldn’t save the \(format.displayName)", detail: error.localizedDescription),
                          on: capture.screen)
            } else {
                let detail = format.isVideo ? "Recording stopped before any frames were captured."
                                            : "Recording stopped before any sound was captured."
                showToast(.message(title: "Nothing was recorded", detail: detail), on: capture.screen)
            }
            return
        }

        // Quitting leaves no time for a review: keep the whole take.
        if capture.reviews, terminationReply == nil {
            beginReview(recording, capture: capture)
            return
        }
        let result: Result<SavedRecording, Error>
        if recording.url == capture.destination {
            result = .success(recording) // a GIF written in place
        } else {
            result = await save(recording, as: format, to: capture.destination, display: capture.displayID)
        }

        let notice = savingNotice
        savingNotice = nil
        // A movie export that failed leaves the take in its temporary file: say why, then open
        // it for review so it can be saved again or trashed rather than lost. (Not when quitting.)
        if case .failure(let error) = result, format != .gif, terminationReply == nil,
           FileManager.default.fileExists(atPath: recording.url.path) {
            notice?.dismiss(animated: false)
            showToast(.message(title: "Couldn’t save the \(format.displayName)", detail: error.localizedDescription),
                      on: capture.screen)
            beginReview(recording, capture: capture)
            return
        }
        guard !becomeIdle() else { return }
        let content: ToastPanel.Content
        switch result {
        case .success(let saved):
            content = .saved(saved)
        case .failure(let error):
            content = .message(title: "Couldn’t save the \(format.displayName)", detail: error.localizedDescription)
        }
        if let notice, notice === toast {
            notice.update(content)
        } else {
            showToast(content, on: capture.screen)
        }
    }

    /// Writes the whole take to `destination`, off the main thread. A save that takes more than
    /// half a second (long MP3s encode at about 50x real time) shows a notice with its progress.
    private func save(_ recording: SavedRecording, as format: OutputFormat, to destination: URL,
                      display: CGDirectDisplayID?) async -> Result<SavedRecording, Error> {
        let progress = SaveProgress(fileName: destination.lastPathComponent)
        let relay = ProgressRelay()
        // Common modes: while quitting, AppKit runs the loop in the modal panel mode.
        savingDisplay = display
        let noticeTimer = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.showSavingNotice(progress) }
        }
        let progressTimer = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { progress.fraction = relay.value }
        }
        RunLoop.main.add(noticeTimer, forMode: .common)
        RunLoop.main.add(progressTimer, forMode: .common)
        defer {
            noticeTimer.invalidate()
            progressTimer.invalidate()
        }

        let source = recording.url
        let duration = recording.duration
        return await Task.detached(priority: .userInitiated) {
            Result {
                if format == .gif {
                    return try GIFTrimmer.save(source, to: destination, cut: nil, untrimmedDuration: duration,
                                               progress: relay.set)
                }
                return try MovieExporter.save(source, to: destination, format: format, keeping: nil,
                                              progress: relay.set)
            }
        }.value
    }

    private func showSavingNotice(_ progress: SaveProgress) {
        guard state == .saving else { return }
        showToast(.saving(progress), on: NSScreen.withDisplayID(savingDisplay))
        savingNotice = toast
    }

    // MARK: Review

    private func beginReview(_ recording: SavedRecording, capture: CaptureSession) {
        let display = capture.displayID
        let format = capture.format
        let controller = ReviewController(recording: recording, destination: capture.destination,
                                          pointSize: capture.region?.rect.size, screen: capture.screen)
        controller.onFinish = { [weak self] result in
            self?.didFinishReview(result, format: format, screen: NSScreen.withDisplayID(display))
        }
        review = controller
        state = .reviewing
        controller.show()
    }

    private func didFinishReview(_ result: ReviewResult, format: OutputFormat, screen: NSScreen?) {
        review = nil
        guard !becomeIdle() else { return }
        switch result {
        case .saved(let recording):
            showToast(.saved(recording), on: screen)
        case .discarded:
            break
        case .failed(let error):
            showToast(.message(title: "Couldn’t save the \(format.displayName)", detail: error.localizedDescription),
                      on: screen)
        }
    }

    // MARK: Termination

    /// Returns true when the app must wait for `reply` (a recording is being saved first).
    func prepareForTermination(reply: @escaping () -> Void) -> Bool {
        switch state {
        case .idle:
            return false
        case .selecting, .choosingAudio:
            tearDownSetup()
            state = .idle
            return false
        case .countdown:
            tearDownSetup()
            state = .idle
            guard capture != nil else { return false }
            abandonCapture(then: reply)
            return true
        case .starting, .saving:
            terminationReply = reply
            return true
        case .recording:
            terminationReply = reply
            stopRecording()
            return true
        case .reviewing:
            terminationReply = reply
            review?.saveForTermination()
            return true
        }
    }

    /// Returns true if the app is quitting (and has been told it may), so no further UI should appear.
    @discardableResult
    private func becomeIdle() -> Bool {
        state = .idle
        guard let reply = terminationReply else { return false }
        terminationReply = nil
        reply()
        return true
    }

    // MARK: Keyboard

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handleKey(event) ?? false }
            return handled ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// Returns true when the key was consumed.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard NSApp.modalWindow == nil else { return false }
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        if let audioPanel { return handleAudioKey(event, panel: audioPanel) }
        guard let overlay, !overlay.isAside else { return false }
        if let window = event.window, !overlay.owns(window) { return false }

        switch (event.keyCode, state) {
        case (53, .selecting): // Esc
            if !overlay.endEditing() { cancelSetup() }
            return true
        case (53, .countdown):
            cancelCountdown()
            return true
        case (36, .selecting), (76, .selecting): // Return, Enter
            guard let region = overlay.currentRegion else { return false }
            overlay.endEditing()
            startSelection(region, delay: .now)
            return true
        case (51, .selecting), (117, .selecting): // Delete, Forward Delete
            guard !overlay.isEditingText, overlay.currentRegion != nil else { return false }
            overlay.clearSelection()
            return true
        default:
            return false
        }
    }

    private func handleAudioKey(_ event: NSEvent, panel: AudioOptionsPanel) -> Bool {
        if let window = event.window, window !== panel { return false }
        switch (event.keyCode, state) {
        case (53, .choosingAudio): // Esc
            if !panel.endEditing() { cancelSetup() }
            return true
        case (53, .countdown):
            cancelCountdown()
            return true
        case (36, .choosingAudio), (76, .choosingAudio): // Return, Enter
            startAudio(delay: .now)
            return true
        default:
            return false
        }
    }

    // MARK: Screens, permission, toasts

    private func screensDidChange() {
        switch state {
        case .selecting:
            tearDownSetup()
            state = .idle
            beginSelection()
        case .choosingAudio:
            // Its display may be gone; bring it back on one that is there.
            if let audioPanel, !NSScreen.screens.contains(where: { $0.frame.intersects(audioPanel.frame) }) {
                audioPanel.present(anchoredTo: nil)
            }
        case .countdown where audioPanel == nil:
            tearDownSetup()
            abandonCapture()
            state = .idle
            beginSelection()
        case .recording:
            guard let capture, let controlsPanel else { break }
            if let region = capture.region {
                // The display may have moved; keep the chrome on the region. A lost display arrives via onError.
                if let screen = region.screen, screen.frame == region.screenFrame {
                    controlsPanel.place(near: region.rect, on: screen.frame)
                }
            } else if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(controlsPanel.frame) }) {
                controlsAnchor = nil
                placeFloatingControls(controlsPanel, screen: NSScreen.main)
            }
        default:
            break
        }
    }

    private func showPermissionWindow() {
        if !didRequestPermission {
            didRequestPermission = true
            ScreenCapturePermission.request()
        }
        let window = permissionWindow ?? PermissionWindow()
        permissionWindow = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func showToast(_ content: ToastPanel.Content, on screen: NSScreen?) {
        toast?.dismiss(animated: false)
        let panel = ToastPanel(content)
        panel.onDismiss = { [weak self, weak panel] in
            if let self, self.toast === panel { self.toast = nil }
        }
        toast = panel
        panel.show(on: screen)
    }
}

/// Carries a background save's progress to the main thread, which polls it.
private final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Double = 0
    var value: Double { lock.withLock { stored } }
    func set(_ value: Double) { lock.withLock { stored = value } }
}
