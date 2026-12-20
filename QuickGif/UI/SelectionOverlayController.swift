import AppKit

/// Owns the per-screen selection overlays and the options panel for one selection session.
@MainActor
final class SelectionOverlayController: SelectionViewDelegate {
    /// Called when the user asks to record the current selection.
    var onStart: ((CaptureRegion, StartDelay) -> Void)?
    /// The microphone note's Open Settings… was clicked: the selection must end first,
    /// or System Settings opens hidden under the overlays.
    var onOpenMicrophoneSettings: (() -> Void)?

    private var windows: [SelectionOverlayWindow] = []
    private let model = OptionsModel()
    private let panel: OptionsPanel
    /// The view that currently holds the selection (at most one screen has one).
    private weak var activeView: SelectionView?

    init() {
        panel = OptionsPanel(model: model)
        model.onStart = { [weak self] delay in self?.requestStart(delay) }
        model.onChooseFolder = { [weak self] in
            // Let the menu finish tracking before running a modal panel.
            Task { @MainActor in self?.chooseFolder() }
        }
        model.onSelectEntireScreen = { [weak self] in self?.selectEntireScreen() }
        model.onClearSelection = { [weak self] in self?.clearSelection() }
        model.onOpenMicrophoneSettings = { [weak self] in
            // Let the click finish before the panel that holds the link is torn down.
            Task { @MainActor in self?.onOpenMicrophoneSettings?() }
        }
        model.onRequestMicrophone = { [weak self] answer in
            guard let self else { return answer(false) }
            // Let the checkbox click finish before the overlays step aside.
            Task { @MainActor in self.requestMicrophone(answer) }
        }
    }

    var currentRegion: CaptureRegion? {
        guard let view = activeView, let rect = view.selection,
              let window = view.window as? SelectionOverlayWindow else { return nil }
        return CaptureRegion(rect: window.globalRect(fromView: rect), screen: window.targetScreen)
    }

    func show() {
        windows = NSScreen.screens.map { screen in
            let window = SelectionOverlayWindow(screen: screen)
            window.selectionView.delegate = self
            return window
        }
        windows.forEach { $0.orderFrontRegardless() }
        NSApp.activate()
        let mouse = NSEvent.mouseLocation
        let keyWindow = windows.first { NSMouseInRect(mouse, $0.screenFrame, false) } ?? windows.first
        keyWindow?.makeKeyAndOrderFront(nil)
        keyWindow?.selectionView.refreshCursor()
    }

    func close() {
        NSCursor.arrow.set()
        panel.orderOut(nil)
        panel.close()
        for window in windows {
            window.selectionView.delegate = nil
            window.orderOut(nil)
            window.close()
        }
        windows = []
    }

    func owns(_ window: NSWindow) -> Bool {
        window === panel || windows.contains { $0 === window }
    }

    @discardableResult
    func endEditing() -> Bool { panel.endEditing() }

    var isEditingText: Bool { panel.isEditingText }

    /// Selects the whole screen that holds the selection, else the key overlay's screen.
    func selectEntireScreen() {
        let view = activeView
            ?? (NSApp.keyWindow as? SelectionOverlayWindow)?.selectionView
            ?? windows.first?.selectionView
        view?.selectEntireScreen()
    }

    func clearSelection() {
        activeView?.clearSelection()
    }

    /// Countdown: clear screen, only the selection border remains, clicks pass through.
    func enterCountdown() {
        panel.endEditing()
        panel.orderOut(nil)
        NSCursor.arrow.set()
        for window in windows {
            window.ignoresMouseEvents = true
            window.selectionView.mode = .countdown
        }
    }

    func exitCountdown() {
        for window in windows {
            window.ignoresMouseEvents = false
            window.selectionView.mode = .selecting
        }
        NSApp.activate()
        (activeView?.window ?? windows.first)?.makeKeyAndOrderFront(nil)
        windows.forEach { $0.selectionView.refreshCursor() }
        updatePanel()
    }

    // MARK: SelectionViewDelegate

    func selectionViewDidBeginSelection(_ view: SelectionView) {
        // A freshly dragged rectangle gets the panel placed next to it again, even if the
        // user had moved the panel; Select Entire Screen leaves a moved panel alone.
        if view.isDrawingNewSelection { panel.resetPlacement() }
        for window in windows {
            if window.selectionView !== view { window.selectionView.selection = nil }
            window.selectionView.showsHint = false
        }
        activeView = view
        panel.orderOut(nil)
    }

    func selectionViewDidChange(_ view: SelectionView) {
        if view === activeView, view.selection == nil {
            activeView = nil
            panel.resetPlacement()
            windows.forEach { $0.selectionView.showsHint = true }
        }
        updatePanel()
    }

    func selectionViewDidRequestStart(_ view: SelectionView) {
        requestStart(.now)
    }

    // MARK: Private

    private func requestStart(_ delay: StartDelay) {
        guard let region = currentRegion else { return }
        panel.endEditing()
        onStart?(region, delay)
    }

    private func updatePanel() {
        let region = currentRegion
        model.region = region
        guard let region, let view = activeView, !view.isDrawingNewSelection else {
            panel.orderOut(nil)
            return
        }
        panel.place(near: region.rect, on: region.screenFrame)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func chooseFolder() {
        guard !windows.isEmpty else { return }
        stepAside()
        SaveFolderPanel.run()
        stepBack()
    }

    /// Asks for microphone access. The system prompt would be hidden under the overlays.
    private func requestMicrophone(_ answer: @escaping (Bool) -> Void) {
        guard !windows.isEmpty else { return answer(false) }
        stepAside()
        Task { @MainActor [weak self] in
            let granted = await MicrophonePermission.request()
            self?.stepBack()
            answer(granted)
        }
    }

    /// The overlays sit at screen-saver level and would cover a system panel or prompt.
    private func stepAside() {
        panel.endEditing()
        panel.orderOut(nil)
        windows.forEach { $0.orderOut(nil) }
    }

    private func stepBack() {
        guard !windows.isEmpty else { return }
        windows.forEach { $0.orderFrontRegardless() }
        NSApp.activate()
        (activeView?.window ?? windows.first)?.makeKeyAndOrderFront(nil)
        updatePanel()
    }

    /// True while the overlays have stepped aside for a prompt (no keys are handled then).
    var isAside: Bool { !windows.isEmpty && !windows.contains { $0.isVisible } }
}
