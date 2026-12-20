import AppKit
import SwiftUI

/// What the audio options panel reports back.
@MainActor
final class AudioOptionsModel {
    var onStart: (StartDelay) -> Void = { _ in }
    var onClose: () -> Void = {}
    var onChooseFolder: () -> Void = {}
}

/// Options for an audio-only recording, shown in place of the start palette (same spot,
/// same look as the options panel under a selection). No overlay covers the screen,
/// so it is an ordinary floating panel that takes the keyboard.
final class AudioOptionsPanel: NSPanel {
    let model: AudioOptionsModel

    init(model: AudioOptionsModel) {
        self.model = model
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        animationBehavior = .none
        let hosting = FirstMouseHostingView(rootView: AudioOptionsView(model: model, prefs: .shared))
        hosting.sizingOptions = .standardBounds
        contentView = hosting
        setContentSize(hosting.fittingSize)
    }

    override var canBecomeKey: Bool { true }

    /// True while the user is typing in one of the panel's fields.
    var isEditingText: Bool { isKeyWindow && firstResponder is NSText }

    /// Ends text editing if a field is active. Returns whether one was.
    @discardableResult
    func endEditing() -> Bool {
        guard isEditingText else { return false }
        makeFirstResponder(nil)
        return true
    }

    /// Shows the panel with its bottom edge centred where `anchor` (the palette) was,
    /// or at the palette's default spot. Keyboard focus starts on no field, so Return
    /// records and Esc goes back.
    func present(anchoredTo anchor: NSRect?) {
        let mouse = NSEvent.mouseLocation
        let anchorScreen = anchor.flatMap { a in NSScreen.screens.first { $0.frame.intersects(a) } }
        let screen = anchorScreen ?? NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let area = screen?.visibleFrame ?? .zero
        let midX = anchor?.midX ?? area.midX
        let minY = anchor?.minY ?? area.minY + 72
        let margin: CGFloat = 8
        let x = min(max(midX - frame.width / 2, area.minX + margin), area.maxX - frame.width - margin)
        let y = min(max(minY, area.minY + margin), area.maxY - frame.height - margin)
        setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
        reveal()
    }

    /// Brings it back after a cancelled countdown or a folder or microphone prompt.
    func reveal() {
        alphaValue = 1
        ignoresMouseEvents = false
        NSApp.activate()
        makeKeyAndOrderFront(nil)
        clearFocus()
    }

    /// During a countdown: invisible and click-through, but still key, so Esc reaches QuickGif.
    func hideForCountdown() {
        endEditing()
        alphaValue = 0
        ignoresMouseEvents = true
    }

    /// SwiftUI focuses the first text field when a panel appears, a moment later.
    private func clearFocus() {
        makeFirstResponder(nil)
        DispatchQueue.main.async { [weak self] in self?.makeFirstResponder(nil) }
    }
}

struct AudioOptionsView: View {
    let model: AudioOptionsModel
    @Bindable var prefs: Preferences
    var access = MicrophoneAccess.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            StartRow(prefs: prefs, canStart: canStart,
                     disabledReason: "Turn on Computer audio or Microphone to record",
                     onStart: model.onStart) {
                closeButton
            }
            Divider()
            SoundRow(sources: $prefs.options.audioOnlySources, access: access) { answer in
                Task { @MainActor in
                    answer(await MicrophonePermission.request())
                }
            }
            TimerRow(prefs: prefs)
            SaveRow(prefs: prefs, format: .mp3, onChooseFolder: model.onChooseFolder)
        }
        .padding(16)
        // A little wider than the options panel: the first row also holds the ✕.
        .frame(width: 560)
        .background(VisualEffectBackground(material: .popover, cornerRadius: 12))
    }

    private var canStart: Bool {
        !prefs.options.usableAudioSources(for: .mp3).isEmpty
    }

    private var closeButton: some View {
        HStack(spacing: 8) {
            Button(action: model.onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(.quaternary))
            }
            .buttonStyle(.plain)
            .help("Back (Esc)")
            .accessibilityLabel("Back")

            Divider().frame(height: 22)
        }
    }
}
