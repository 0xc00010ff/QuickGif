import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// How far a save has got, for the saving notice. Main thread.
@MainActor
@Observable
final class SaveProgress {
    /// The file being written, e.g. “Interview.mp3”.
    let fileName: String
    var fraction: Double = 0
    init(fileName: String) { self.fileName = fileName }
}

@MainActor
@Observable
private final class ToastModel {
    var content: ToastPanel.Content
    init(_ content: ToastPanel.Content) { self.content = content }
}

/// Small notice at the bottom-right of a screen that fades away on its own.
/// A saving notice stays until `update` turns it into the result.
final class ToastPanel: NSPanel {
    enum Content {
        case saved(SavedRecording)
        case message(title: String, detail: String)
        /// A save in progress: no buttons, does not fade.
        case saving(SaveProgress)
    }

    var onDismiss: (() -> Void)?
    private var dismissTimer: Timer?
    private let model: ToastModel
    private var area: CGRect = .zero
    private var isDismissing = false

    private var lifetime: TimeInterval? {
        switch model.content {
        case .saved: return 6
        case .message: return 3.5
        case .saving: return nil
        }
    }

    init(_ content: Content) {
        model = ToastModel(content)
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        configureAsOverlay(level: .statusBar)
        hasShadow = true
        hidesOnDeactivate = false

        let view = ToastView(
            model: model,
            onOpen: { [weak self] url in
                NSWorkspace.shared.open(url)
                self?.dismiss(animated: true)
            },
            onReveal: { [weak self] url in
                NSWorkspace.shared.activateFileViewerSelecting([url])
                self?.dismiss(animated: true)
            },
            onHover: { [weak self] hovering in
                // Keep it up while the pointer is on it.
                if hovering { self?.dismissTimer?.invalidate() } else { self?.scheduleDismiss() }
            },
            onClose: { [weak self] in self?.dismiss(animated: true) }
        )
        let hosting = FirstMouseHostingView(rootView: view)
        // Saving → Saved can change the height; keep the bottom-right corner in place.
        hosting.sizingOptions = .standardBounds
        contentView = hosting
        setContentSize(hosting.fittingSize)
        NotificationCenter.default.addObserver(self, selector: #selector(didResize), name: NSWindow.didResizeNotification, object: self)
    }

    @objc private func didResize(_ note: Notification) {
        if area != .zero { placeInCorner() }
    }

    /// Replaces what the notice says (the saving notice becoming the result).
    func update(_ content: Content) {
        model.content = content
        scheduleDismiss()
    }

    func show(on screen: NSScreen?) {
        area = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        placeInCorner()
        alphaValue = 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            animator().alphaValue = 1
        }
        scheduleDismiss()
    }

    private func placeInCorner() {
        let margin: CGFloat = 20
        setFrameOrigin(NSPoint(x: area.maxX - frame.width - margin, y: area.minY + margin))
    }

    func dismiss(animated: Bool) {
        guard !isDismissing else { return }
        isDismissing = true
        dismissTimer?.invalidate()
        let finish: () -> Void = { [weak self] in
            guard let self else { return }
            orderOut(nil)
            close()
            onDismiss?()
        }
        guard animated else { finish(); return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.4
            animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated { finish() }
        })
    }

    private func scheduleDismiss() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard let lifetime else { return }
        let timer = Timer(timeInterval: lifetime, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss(animated: true) }
        }
        RunLoop.main.add(timer, forMode: .common)
        dismissTimer = timer
    }
}

private struct ToastView: View {
    let model: ToastModel
    let onOpen: (URL) -> Void
    let onReveal: (URL) -> Void
    let onHover: (Bool) -> Void
    let onClose: () -> Void

    var body: some View {
        Group {
            switch model.content {
            case .saved(let recording): saved(recording)
            case .message(let title, let detail): message(title: title, detail: detail)
            case .saving(let progress): saving(progress)
            }
        }
        .padding(12)
        .frame(width: 420)
        .background(VisualEffectBackground(material: .popover, cornerRadius: 12))
        .onHover(perform: onHover)
    }

    private func saved(_ recording: SavedRecording) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: recording.url.path))
                    .resizable()
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    // One text, so a long name wraps onto a second line instead of losing its middle.
                    (Text("Saved ").fontWeight(.semibold) + Text(recording.url.lastPathComponent))
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("\(ByteCountFormatter.string(fromByteCount: Int64(recording.byteCount), countStyle: .file)) · \(DurationText.summary(recording.duration))")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture { onOpen(recording.url) }
            .help("Open \(recording.url.lastPathComponent)")

            Button("Show in Finder") { onReveal(recording.url) }
            closeButton
        }
    }

    private func saving(_ progress: SaveProgress) -> some View {
        HStack(spacing: 12) {
            Image(nsImage: Self.icon(forExtension: (progress.fileName as NSString).pathExtension))
                .resizable()
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 6) {
                (Text("Saving ").fontWeight(.semibold) + Text(progress.fileName))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                SaveProgressLine(fraction: progress.fraction)
                    .accessibilityElement()
                    .accessibilityLabel("Saving progress")
                    .accessibilityValue("\(Int((progress.fraction * 100).rounded())) percent")
            }
            .padding(.trailing, 4)
        }
        .help("Saving \(progress.fileName)…")
    }

    private static func icon(forExtension ext: String) -> NSImage {
        NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
    }

    private func message(title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.semibold)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            closeButton
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onClose)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .background(Circle().fill(.quaternary))
        }
        .buttonStyle(.plain)
        .help("Dismiss")
        .accessibilityLabel("Dismiss")
    }
}

/// A thin determinate bar, like the recording controls' limit line.
private struct SaveProgressLine: View {
    let fraction: Double

    var body: some View {
        Capsule()
            .fill(.quaternary)
            .frame(height: 4)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(4, proxy.size.width * min(max(fraction, 0), 1)))
                }
            }
            .animation(.linear(duration: 0.1), value: fraction)
    }
}
