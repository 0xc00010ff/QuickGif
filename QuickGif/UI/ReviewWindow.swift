import AppKit
import SwiftUI

/// What became of a reviewed recording.
enum ReviewResult {
    case saved(SavedRecording)
    case discarded
    case failed(Error)
}

/// Shows a finished recording (still in a temporary file) so the user can trim it,
/// then saves it to its destination or throws it away. Closing the window saves.
///
/// GIFs, MP4s and audio-only recordings all come through here; `ReviewKind` and its
/// `ReviewMedia` hold what differs between them.
@MainActor
final class ReviewController: NSObject, NSWindowDelegate {
    var onFinish: ((ReviewResult) -> Void)?

    let window: NSWindow
    let model: ReviewModel
    private let recording: SavedRecording
    private let destination: URL
    private let backingScale: CGFloat
    private var keyMonitor: Any?
    private var stripTask: Task<Void, Never>?
    private var isTerminating = false
    private var isFinished = false

    /// `recording.url` is the temporary file; `pointSize` is the captured region’s size in
    /// points, nil for a recording without a picture (audio only).
    init(recording: SavedRecording, destination: URL, pointSize: CGSize?, screen: NSScreen?) {
        self.recording = recording
        self.destination = destination
        backingScale = screen?.backingScaleFactor ?? 2

        let kind = ReviewKind(format: recording.format)
        var preview = CGSize.zero
        if kind.hasPreview {
            // Fit in 720 × 450, never more than 2x the captured size.
            let size = pointSize ?? CGSize(width: 640, height: 400)
            let w = max(1, size.width), h = max(1, size.height)
            let scale = min(720 / w, 450 / h, 2)
            preview = CGSize(width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded()))
        }
        model = ReviewModel(kind: kind, format: recording.format, previewSize: preview,
                            recordedBytes: recording.byteCount, recordedDuration: recording.duration)

        // A floating, non-activating panel: Stop is clicked on a panel that leaves the
        // browser active, so a normal window would open behind it. This one comes up on top,
        // takes the keyboard without needing the app to activate, and follows into full screen.
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window = panel
        super.init()
        window.title = destination.lastPathComponent
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        let hosting = NSHostingView(rootView: ReviewView(model: model))
        window.contentView = hosting
        window.setContentSize(hosting.fittingSize)
        let area = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        window.setFrameOrigin(NSPoint(x: (area.midX - window.frame.width / 2).rounded(),
                                      y: (area.midY - window.frame.height / 2).rounded()))

        model.onSave = { [weak self] in self?.save() }
        model.onTrash = { [weak self] in self?.trash() }
    }

    func show() {
        installKeyMonitor()
        bringToFront()
        load()
    }

    func bringToFront() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.orderFrontRegardless()
        window.makeKey()
    }

    /// The app is quitting: save with the current trim, without asking anything.
    func saveForTermination() {
        isTerminating = true
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        save()
    }

    // MARK: Loading

    private func load() {
        let recording = recording, kind = model.kind
        let maxPixels = Int((max(model.previewSize.width, model.previewSize.height) * backingScale).rounded())
        Task { @MainActor [weak self] in
            let result: Result<ReviewMedia, Error>
            do {
                result = .success(try await kind.load(recording, maxPixelSize: maxPixels))
            } catch {
                result = .failure(error)
            }
            guard let self, !self.isFinished else {
                if case .success(let media) = result { media.close() }
                return
            }
            switch result {
            case .success(let media):
                model.load(media)
                loadStrip(media)
            case .failure(let error):
                model.fail(error.localizedDescription)
            }
        }
    }

    private func loadStrip(_ media: ReviewMedia) {
        let width = model.trackWidth, height = model.kind.trackHeight, scale = backingScale
        stripTask = Task { @MainActor [weak self] in
            let strip = await media.loadStrip(width: width, height: height, scale: scale)
            guard let self, !self.isFinished, !Task.isCancelled else { return }
            model.strip = strip
        }
    }

    // MARK: Save and trash

    private func save() {
        guard !isFinished, !model.isSaving else { return }
        model.pause()
        model.isSaving = true
        model.saveProgress = 0
        let model = model
        let kind = model.kind, format = recording.format, cut = model.cut
        let source = recording.url, destination = destination, duration = recording.duration
        let progress: (Double) -> Void = { value in
            DispatchQueue.main.async { MainActor.assumeIsolated { model.saveProgress = value } }
        }
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try kind.save(source, to: destination, format: format, cut: cut, untrimmedDuration: duration,
                                       progress: progress) }
            }.value
            guard let self, !self.isFinished else { return }
            switch result {
            case .success(let saved):
                finish(.saved(saved))
            case .failure(let error):
                model.isSaving = false
                if isTerminating {
                    finish(.failed(error))
                } else {
                    showSaveError(error)
                }
            }
        }
    }

    private func showSaveError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t save the \(recording.format.displayName)"
        alert.informativeText = error.localizedDescription
        alert.beginSheetModal(for: window)
    }

    private func trash() {
        guard !isFinished, !model.isSaving else { return }
        try? FileManager.default.removeItem(at: recording.url)
        finish(.discarded)
    }

    private func finish(_ result: ReviewResult) {
        isFinished = true
        // Nothing keeps playing, or reading the file, once the window is gone.
        stripTask?.cancel()
        stripTask = nil
        model.close()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        window.delegate = nil
        window.orderOut(nil)
        window.close()
        onFinish?(result)
    }

    // MARK: Window and keyboard

    /// The close button and ⌘W save with the current trim, so nothing is lost by accident.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        save()
        return false
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handleKey(event) ?? false }
            return handled ? nil : event
        }
    }

    /// Space plays/pauses; ←/→ move the last-dragged trim handle one step (a frame, or a
    /// tenth of a second of sound); Shift moves ten.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard event.window === window, window.attachedSheet == nil, NSApp.modalWindow == nil,
              event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        else { return false }
        let step = event.modifierFlags.contains(.shift) ? 10 : 1
        switch event.keyCode {
        case 49: model.togglePlay()
        case 123: model.nudge(-step)
        case 124: model.nudge(step)
        default: return false
        }
        return true
    }
}
