import AppKit
import SwiftUI

/// State the options panel shows that does not live in `Preferences`.
@MainActor
@Observable
final class OptionsModel {
    var region: CaptureRegion?
    @ObservationIgnored var onStart: (StartDelay) -> Void = { _ in }
    @ObservationIgnored var onChooseFolder: () -> Void = {}
    @ObservationIgnored var onSelectEntireScreen: () -> Void = {}
    @ObservationIgnored var onClearSelection: () -> Void = {}
    /// Shows the microphone prompt with the overlays out of the way; calls back with the answer.
    @ObservationIgnored var onRequestMicrophone: (@escaping (Bool) -> Void) -> Void = { $0(false) }
    /// The microphone note's Open Settings…: System Settings would open under the overlays.
    @ObservationIgnored var onOpenMicrophoneSettings: () -> Void = {}
}

/// Borderless panel under the selection. It can become key so its text fields work,
/// but only when a control needs it, so the overlay keeps keyboard focus otherwise.
/// It follows the selection until the user drags it somewhere; then it stays put.
final class OptionsPanel: NSPanel {
    let model: OptionsModel
    /// Where `place` last put the panel; a different origin means the user dragged it.
    private var placedOrigin: NSPoint?
    /// The selection `place` last followed, to re-place the panel when it grows or shrinks.
    private var anchor: (rect: CGRect, screenFrame: CGRect)?
    private var lastHeight: CGFloat = 0
    private var placedTopLeft: NSPoint?

    init(model: OptionsModel) {
        self.model = model
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        configureAsOverlay(level: .overlayPanel)
        hasShadow = true
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = true
        let hosting = FirstMouseHostingView(rootView: OptionsView(model: model, prefs: Preferences.shared))
        // The Sound row comes and goes with the format; the window follows the content size.
        hosting.sizingOptions = .standardBounds
        contentView = hosting
        setContentSize(hosting.fittingSize)
        lastHeight = frame.height
        NotificationCenter.default.addObserver(self, selector: #selector(didResize), name: NSWindow.didResizeNotification, object: self)
    }

    /// The Sound row came or went. Not dragged: put the panel back under (or over) the
    /// selection. Dragged: leave it; the hosting view resizes it about its top edge.
    @objc private func didResize(_ note: Notification) {
        guard frame.height != lastHeight else { return }
        lastHeight = frame.height
        guard let placed = placedOrigin, let anchor else { return }
        // A resize moves either the origin or the top-left corner, never both: if one of
        // them is still where `place` put it, the user has not dragged the panel.
        let topLeft = NSPoint(x: frame.minX, y: frame.maxY)
        if frame.origin == placed || topLeft == placedTopLeft {
            placedOrigin = nil
            place(near: anchor.rect, on: anchor.screenFrame)
        }
    }

    override var canBecomeKey: Bool { true }

    /// Edit > Select All while the panel is key but no field is editing.
    override func selectAll(_ sender: Any?) { model.onSelectEntireScreen() }

    /// True while the user is typing in one of the panel's fields.
    /// (SwiftUI gives a text field focus as soon as the panel appears, so the
    /// first responder alone does not mean anything is being edited.)
    var isEditingText: Bool { isKeyWindow && firstResponder is NSText }

    /// Ends text editing if a field is active. Returns whether one was.
    @discardableResult
    func endEditing() -> Bool {
        guard isEditingText else { return false }
        makeFirstResponder(nil)
        return true
    }

    /// Lets the next `place` move the panel again (a new selection was drawn).
    func resetPlacement() {
        placedOrigin = nil
        placedTopLeft = nil
    }

    /// Centered under `rect` (12 pt gap); above it if that leaves the screen; inside its bottom otherwise.
    /// Does nothing once the user has dragged the panel.
    func place(near rect: CGRect, on screenFrame: CGRect) {
        anchor = (rect, screenFrame)
        if let placedOrigin, frame.origin != placedOrigin,
           NSPoint(x: frame.minX, y: frame.maxY) != placedTopLeft { return }
        let size = frame.size
        let gap: CGFloat = 12, margin: CGFloat = 8
        let x = min(max(rect.midX - size.width / 2, screenFrame.minX + margin), screenFrame.maxX - size.width - margin)
        var y = rect.minY - gap - size.height
        if y < screenFrame.minY + margin {
            y = rect.maxY + gap
            if y + size.height > screenFrame.maxY - margin { y = rect.minY + gap }
        }
        setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
        placedOrigin = frame.origin
        placedTopLeft = NSPoint(x: frame.minX, y: frame.maxY)
    }
}

struct OptionsView: View {
    let model: OptionsModel
    @Bindable var prefs: Preferences
    var access = MicrophoneAccess.shared

    private var format: OutputFormat { prefs.options.videoFormat }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            StartRow(prefs: prefs, onStart: model.onStart)
            Divider()
            formatRow
            if format == .mp4 {
                SoundRow(sources: $prefs.options.mp4Audio, access: access,
                         requestMicrophone: model.onRequestMicrophone,
                         openSettings: model.onOpenMicrophoneSettings)
            }
            TimerRow(prefs: prefs)
            SaveRow(prefs: prefs, format: format, onChooseFolder: model.onChooseFolder)
        }
        .padding(16)
        .frame(width: 540)
        .background(VisualEffectBackground(material: .popover, cornerRadius: 12))
    }

    /// Format [GIF|MP4] · FPS · Size, showing and editing the chosen format's own values.
    private var formatRow: some View {
        HStack(spacing: 8) {
            OptionsRowLabel("Format")
            Picker("Format", selection: $prefs.options.videoFormat) {
                ForEach(OutputFormat.videoFormats) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("GIF plays anywhere and loops; MP4 is smaller, smoother and can have sound")

            Text("FPS").foregroundStyle(.secondary).fixedSize().padding(.leading, 8)
            Picker("FPS", selection: fps) {
                ForEach(format == .mp4 ? RecordingOptions.mp4FPSChoices : RecordingOptions.fpsChoices, id: \.self) {
                    Text("\($0)").tag($0)
                }
            }
            .labelsHidden()
            .fixedSize()
            .help("Frames per second")

            Text("Size").foregroundStyle(.secondary).fixedSize().padding(.leading, 8)
            Picker("Size", selection: scale) {
                ForEach(CaptureScale.allCases) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help("1x keeps files small; Retina captures every pixel")

            Spacer(minLength: 8)

            if let region = model.region { selectionMenu(region) }
        }
    }

    /// The recording's pixel size. It doubles as the menu for the selection itself
    /// (Entire Screen, Reset Selection): there is no room in the row for buttons too.
    private func selectionMenu(_ region: CaptureRegion) -> some View {
        let size = region.pixelSize(for: prefs.options.scale(for: format))
        let isEntireScreen = region.rect == region.screenFrame
        return Menu {
            Button("Entire Screen") { model.onSelectEntireScreen() }
                .keyboardShortcut("a", modifiers: .command)
                .disabled(isEntireScreen)
            Button("Reset Selection") { model.onClearSelection() }
                .keyboardShortcut(.delete, modifiers: [])
        } label: {
            Text("\(size.width) × \(size.height) px")
                .monospacedDigit()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .foregroundStyle(.secondary)
        .fixedSize()
        .help("Size of the recording in pixels. Click to select the entire screen (⌘A) or draw a new area (Delete).")
        .accessibilityLabel("Recording size \(size.width) by \(size.height) pixels")
    }

    private var fps: Binding<Int> {
        format == .mp4 ? $prefs.options.mp4FPS : $prefs.options.fps
    }

    private var scale: Binding<CaptureScale> {
        format == .mp4 ? $prefs.options.mp4Scale : $prefs.options.scale
    }
}
