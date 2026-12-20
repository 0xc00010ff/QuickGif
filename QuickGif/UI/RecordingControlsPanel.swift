import AppKit
import SwiftUI

@MainActor
@Observable
final class RecordingControlsModel {
    var elapsed: TimeInterval = 0
    var isPaused = false
    /// Input level, 0…1; only shown when `showsLevel`.
    var level: Float = 0
    let limit: TimeInterval?
    /// The take records sound: a small level meter sits between the dot and the time.
    let showsLevel: Bool
    @ObservationIgnored var onTogglePause: () -> Void = {}
    @ObservationIgnored var onRestart: () -> Void = {}
    @ObservationIgnored var onStop: () -> Void = {}

    init(limit: TimeInterval?, showsLevel: Bool = false) {
        self.limit = limit
        self.showsLevel = showsLevel
    }
}

/// Pause/Stop bar. Non-activating and never key, so clicking it leaves the recorded app focused.
///
/// Beside a recorded region it is anchored to the region. With no region (audio only) it
/// floats at the bottom centre of the screen, where the palette was, and can be dragged.
final class RecordingControlsPanel: NSPanel {
    private var anchor: (rect: CGRect, screenFrame: CGRect)?
    private var lastWidth: CGFloat = 0

    init(model: RecordingControlsModel) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        configureAsOverlay()
        hasShadow = true
        hidesOnDeactivate = false
        appearance = NSAppearance(named: .darkAqua)
        let hosting = FirstMouseHostingView(rootView: RecordingControlsView(model: model))
        // The bar gains a Restart button while paused; the window follows the content size
        // and re-anchors itself to the region.
        hosting.sizingOptions = .standardBounds
        contentView = hosting
        setContentSize(hosting.fittingSize)
        lastWidth = frame.width
        NotificationCenter.default.addObserver(self, selector: #selector(didResize), name: NSWindow.didResizeNotification, object: self)
    }

    @objc private func didResize(_ note: Notification) {
        let oldWidth = lastWidth
        lastWidth = frame.width
        if let anchor {
            place(near: anchor.rect, on: anchor.screenFrame)
        } else {
            // Floating: grow and shrink about the centre, wherever the user dragged it.
            setFrameOrigin(NSPoint(x: (frame.minX + oldWidth / 2 - frame.width / 2).rounded(), y: frame.minY))
        }
    }

    /// Floating, draggable, with its bottom edge centred on `point` (kept inside `screenFrame`).
    func place(bottomCenter point: NSPoint, on screenFrame: CGRect) {
        anchor = nil
        isMovableByWindowBackground = true
        let margin: CGFloat = 8
        let size = frame.size
        let x = min(max(point.x - size.width / 2, screenFrame.minX + margin), screenFrame.maxX - size.width - margin)
        let y = min(max(point.y, screenFrame.minY + margin), screenFrame.maxY - size.height - margin)
        setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
    }

    /// Right-aligned 8 pt below the region; above if that leaves the screen; else inside its bottom-right corner.
    func place(near rect: CGRect, on screenFrame: CGRect) {
        anchor = (rect, screenFrame)
        let size = frame.size
        let gap: CGFloat = 8
        var x = rect.maxX - size.width
        var y = rect.minY - gap - size.height
        if y < screenFrame.minY {
            y = rect.maxY + gap
            if y + size.height > screenFrame.maxY {
                x = rect.maxX - gap - size.width
                y = rect.minY + gap
            }
        }
        x = min(max(x, screenFrame.minX), screenFrame.maxX - size.width)
        setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
    }
}

private struct RecordingControlsView: View {
    let model: RecordingControlsModel

    var body: some View {
        HStack(spacing: 12) {
            RecordingDot(isPaused: model.isPaused)
            if model.showsLevel {
                LevelBars(level: model.level)
                    .opacity(model.isPaused ? 0.35 : 1)
                    .padding(.leading, -2)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(timeText)
                    .font(.system(size: 15, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                if let limit = model.limit {
                    ProgressLine(fraction: min(model.elapsed / limit, 1))
                }
            }
            .frame(minWidth: model.limit == nil ? 44 : 96, alignment: .leading)

            if model.isPaused {
                Button(action: model.onRestart) {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(CircleButtonStyle(fill: .white.opacity(0.16)))
                .help("Throw this take away and start again from 0:00")
                .accessibilityLabel("Restart")
            }

            Button(action: model.onTogglePause) {
                Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
            }
            .buttonStyle(CircleButtonStyle(fill: .white.opacity(0.16)))
            .help(model.isPaused ? "Resume recording" : "Pause recording")
            .accessibilityLabel(model.isPaused ? "Resume" : "Pause")

            Button(action: model.onStop) {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(CircleButtonStyle(fill: .red))
            .help("Stop and save")
            .accessibilityLabel("Stop")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background(VisualEffectBackground(material: .hudWindow, cornerRadius: 16))
    }

    private var timeText: String {
        guard let limit = model.limit else { return DurationText.clock(model.elapsed) }
        return "\(DurationText.clock(model.elapsed)) / \(DurationText.clock(limit))"
    }
}

private struct RecordingDot: View {
    let isPaused: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.6)) { context in
            let lit = isPaused || Int(context.date.timeIntervalSinceReferenceDate / 0.6) % 2 == 0
            Circle()
                .fill(isPaused ? Color.gray : Color.red)
                .frame(width: 10, height: 10)
                .opacity(lit ? 1 : 0.25)
                .animation(.easeInOut(duration: 0.3), value: lit)
        }
    }
}

/// A few thin white bars that rise with the input level, highest in the middle.
private struct LevelBars: View {
    let level: Float
    private static let weights: [CGFloat] = [0.55, 0.85, 1, 0.7, 0.45]
    private static let maxHeight: CGFloat = 16

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(Self.weights.indices, id: \.self) { i in
                Capsule()
                    .fill(.white.opacity(0.9))
                    .frame(width: 2, height: height(Self.weights[i]))
            }
        }
        .frame(height: Self.maxHeight)
        .animation(.linear(duration: 0.07), value: level)
        .accessibilityElement()
        .accessibilityLabel("Sound level")
        .accessibilityValue("\(Int((level * 100).rounded())) percent")
    }

    private func height(_ weight: CGFloat) -> CGFloat {
        let level = CGFloat(min(max(level, 0), 1))
        return max(2, (Self.maxHeight * weight * level).rounded())
    }
}

private struct ProgressLine: View {
    let fraction: Double

    var body: some View {
        Capsule()
            .fill(.white.opacity(0.2))
            .frame(height: 2)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule().fill(.white).frame(width: proxy.size.width * fraction)
                }
            }
    }
}

private struct CircleButtonStyle: ButtonStyle {
    let fill: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 48, height: 48)
            .background(Circle().fill(fill))
            .contentShape(Circle())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
