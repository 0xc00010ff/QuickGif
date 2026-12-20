import AppKit
import SwiftUI

/// Frame thumbnails or a waveform with a draggable trim range, a playhead and the cut’s times
/// below. The strip is a timeline: x is proportional to time, so long GIF frames take more room.
struct TrimStrip: View {
    static let handleWidth: CGFloat = 11
    static let labelHeight: CGFloat = 14

    static func totalHeight(for kind: ReviewKind) -> CGFloat { kind.trackHeight + 4 + labelHeight }

    let model: ReviewModel
    @State private var drag: Drag?

    private enum Drag {
        case start(origin: CGFloat)
        case end(origin: CGFloat)
        case scrub
    }

    private var trackHeight: CGFloat { model.kind.trackHeight }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            VStack(spacing: 4) {
                track(width: width)
                labels(width: width)
            }
        }
    }

    // MARK: Geometry

    private func x(_ time: TimeInterval, width: CGFloat) -> CGFloat {
        let duration = max(model.totalDuration, 0.0001)
        return Self.handleWidth + CGFloat(time / duration) * (width - 2 * Self.handleWidth)
    }

    private func time(_ x: CGFloat, width: CGFloat) -> TimeInterval {
        let track = max(1, width - 2 * Self.handleWidth)
        return Double(min(max(0, (x - Self.handleWidth) / track), 1)) * model.totalDuration
    }

    // MARK: Track

    private func track(width: CGFloat) -> some View {
        let h = trackHeight, hw = Self.handleWidth
        let trackWidth = width - 2 * hw
        let ready = model.phase == .ready
        let xs = x(model.keptStart, width: width), xe = x(model.keptEnd, width: width)

        return ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                Rectangle().fill(.quaternary)
                if ready {
                    background(width: trackWidth, keptFrom: xs - hw, to: xe - hw)
                } else {
                    placeholder
                        .frame(width: trackWidth, height: h)
                }
            }
            .frame(width: trackWidth, height: h, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .offset(x: hw)

            if ready {
                selection(xs: xs, xe: xe)
                Capsule()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.5), radius: 1)
                    .frame(width: 3, height: h + 6)
                    .offset(x: x(model.playhead, width: width) - 1.5, y: -3)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: width, height: h, alignment: .topLeading)
        // AppKit handles the mouse: first click always lands, a drag never moves the window,
        // and the handles get resize cursors.
        .overlay(
            TrimMouseArea(
                hit: { handle(at: $0, width: width) },
                began: { begin(at: $0, width: width) },
                moved: { move(to: $0, width: width) },
                ended: { drag = nil }
            )
        )
    }

    /// Thumbnails dimmed outside the cut, or the waveform drawn fainter there.
    /// `keptFrom` and `to` are x positions within the track.
    @ViewBuilder
    private func background(width: CGFloat, keptFrom start: CGFloat, to end: CGFloat) -> some View {
        let h = trackHeight
        switch model.strip {
        case .thumbnails(let images)?:
            HStack(spacing: 0) {
                ForEach(images.indices, id: \.self) { i in
                    Image(decorative: images[i], scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: width / CGFloat(images.count), height: h)
                        .clipped()
                }
            }
            Rectangle().fill(.black.opacity(0.5))
                .frame(width: max(0, start), height: h)
            Rectangle().fill(.black.opacity(0.5))
                .frame(width: max(0, width - end), height: h)
                .offset(x: end)
        case .waveform(let peaks)?:
            WaveformShape(peaks: peaks, keptFrom: start, to: end)
                .frame(width: width, height: h)
        case nil:
            // Still reading the sound (or it couldn’t be read): a flat line keeps the place.
            if model.kind.showsWaveform {
                WaveformShape(peaks: [], keptFrom: start, to: end)
                    .frame(width: width, height: h)
            }
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        switch model.phase {
        case .failed(let message) where !model.kind.hasPreview:
            // No preview pane to explain it, so the track does.
            VStack(spacing: 2) {
                Label("Can’t play this recording", systemImage: "exclamationmark.triangle")
                    .font(.callout.weight(.medium))
                Text("\(message) You can still save it as recorded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
        case .failed:
            Text("Trimming isn’t available")
                .font(.callout)
                .foregroundStyle(.secondary)
        default:
            Text(model.kind.loadingText)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    /// Yellow frame around the kept range, with grab handles just outside its edges.
    private func selection(xs: CGFloat, xe: CGFloat) -> some View {
        let h = trackHeight, hw = Self.handleWidth
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(Color.yellow, lineWidth: 3)
                .frame(width: xe - xs + 2 * hw, height: h)
            UnevenRoundedRectangle(topLeadingRadius: 4, bottomLeadingRadius: 4)
                .fill(Color.yellow)
                .frame(width: hw, height: h)
                .overlay(chevron("chevron.compact.left"))
            UnevenRoundedRectangle(bottomTrailingRadius: 4, topTrailingRadius: 4)
                .fill(Color.yellow)
                .frame(width: hw, height: h)
                .overlay(chevron("chevron.compact.right"))
                .offset(x: xe - xs + hw)
        }
        .offset(x: xs - hw)
        .allowsHitTesting(false)
    }

    private func chevron(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(.black.opacity(0.6))
    }

    /// Which handle (if any) is under `x0`. Generous hit zones, nearest wins.
    private func handle(at x0: CGFloat, width: CGFloat) -> TrimMouseArea.Hit {
        guard model.canEdit else { return .none }
        let hw = Self.handleWidth
        let xs = x(model.keptStart, width: width), xe = x(model.keptEnd, width: width)
        let toStart = abs(x0 - (xs - hw / 2)), toEnd = abs(x0 - (xe + hw / 2))
        guard min(toStart, toEnd) <= hw * 1.5 else { return .none }
        let pickStart = toStart == toEnd ? x0 < (xs + xe) / 2 : toStart < toEnd
        return pickStart ? .start : .end
    }

    private func begin(at x0: CGFloat, width: CGFloat) {
        guard model.canEdit else { return }
        let xs = x(model.keptStart, width: width), xe = x(model.keptEnd, width: width)
        switch handle(at: x0, width: width) {
        case .start: drag = .start(origin: xs - x0)
        case .end: drag = .end(origin: xe - x0)
        case .none: drag = .scrub
        }
        move(to: x0, width: width)
    }

    /// `origin` is the grab offset, so the handle doesn’t jump to the pointer.
    private func move(to x1: CGFloat, width: CGFloat) {
        guard model.canEdit, let grid = model.grid, let drag else { return }
        switch drag {
        case .start(let offset):
            model.setStart(boundary: grid.nearest(to: time(x1 + offset, width: width)))
        case .end(let offset):
            model.setEnd(boundary: grid.nearest(to: time(x1 + offset, width: width)))
        case .scrub:
            model.scrub(to: time(x1, width: width))
        }
    }

    // MARK: Labels

    @ViewBuilder
    private func labels(width: CGFloat) -> some View {
        if model.phase == .ready {
            let xs = x(model.keptStart, width: width), xe = x(model.keptEnd, width: width)
            let inset: CGFloat = 26
            ZStack {
                if xe - xs < 80 {
                    label("\(model.stamp(model.keptStart)) – \(model.stamp(model.keptEnd))")
                        .position(x: min(max((xs + xe) / 2, inset * 2), width - inset * 2), y: Self.labelHeight / 2)
                } else {
                    label(model.stamp(model.keptStart))
                        .position(x: min(max(xs, inset), width - inset), y: Self.labelHeight / 2)
                    label(model.stamp(model.keptEnd))
                        .position(x: min(max(xe, inset), width - inset), y: Self.labelHeight / 2)
                }
            }
            .frame(width: width, height: Self.labelHeight)
        } else {
            Color.clear.frame(width: width, height: Self.labelHeight)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize()
    }
}

/// The sound as mirrored bars, one per peak, full strength inside the cut and faint outside.
/// Bar heights follow the square root of the peak level, roughly how loud it sounds, so quiet
/// passages stay visible next to loud ones. Silence is a row of dots on the centre line.
private struct WaveformShape: View {
    let peaks: [Float]
    /// x positions within the track where the cut starts and ends.
    let keptFrom: CGFloat
    let to: CGFloat

    var body: some View {
        Canvas { context, size in
            let mid = size.height / 2
            let room = size.height / 2 - 6
            guard !peaks.isEmpty else {
                let line = Path(CGRect(x: 0, y: mid - 0.5, width: size.width, height: 1))
                context.fill(line, with: .color(.primary.opacity(0.2)))
                return
            }
            let pitch = size.width / CGFloat(peaks.count)
            let barWidth = max(1, min(2, pitch - 1))
            var inside = Path(), outside = Path()
            for (i, peak) in peaks.enumerated() {
                let center = (CGFloat(i) + 0.5) * pitch
                let half = max(1, CGFloat(sqrt(max(0, min(1, peak)))) * room)
                let bar = Path(roundedRect: CGRect(x: center - barWidth / 2, y: mid - half, width: barWidth, height: 2 * half),
                               cornerRadius: barWidth / 2)
                if center >= keptFrom && center <= to { inside.addPath(bar) } else { outside.addPath(bar) }
            }
            context.fill(inside, with: .color(.primary.opacity(0.6)))
            context.fill(outside, with: .color(.primary.opacity(0.22)))
        }
        .accessibilityLabel("Waveform")
    }
}

/// Transparent AppKit layer over the trim strip that turns mouse events into x positions.
private struct TrimMouseArea: NSViewRepresentable {
    enum Hit { case start, end, none }

    var hit: (CGFloat) -> Hit
    var began: (CGFloat) -> Void
    var moved: (CGFloat) -> Void
    var ended: () -> Void

    func makeNSView(context: Context) -> TrimMouseView { update(TrimMouseView()) }
    func updateNSView(_ view: TrimMouseView, context: Context) { _ = update(view) }

    private func update(_ view: TrimMouseView) -> TrimMouseView {
        view.hit = hit
        view.began = began
        view.moved = moved
        view.ended = ended
        return view
    }
}

final class TrimMouseView: NSView {
    fileprivate var hit: (CGFloat) -> TrimMouseArea.Hit = { _ in .none }
    fileprivate var began: (CGFloat) -> Void = { _ in }
    fileprivate var moved: (CGFloat) -> Void = { _ in }
    fileprivate var ended: () -> Void = {}

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
    }

    override func mouseDown(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        began(x)
        updateCursor(dragging: hit(x))
    }

    override func mouseDragged(with event: NSEvent) {
        moved(convert(event.locationInWindow, from: nil).x)
    }

    override func mouseUp(with event: NSEvent) {
        ended()
        updateCursor(dragging: nil)
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor(dragging: nil, event: event) }
    override func mouseMoved(with event: NSEvent) { updateCursor(dragging: nil, event: event) }

    private func updateCursor(dragging: TrimMouseArea.Hit?, event: NSEvent? = nil) {
        let x = convert((event ?? NSApp.currentEvent)?.locationInWindow ?? .zero, from: nil).x
        switch dragging ?? hit(x) {
        case .start, .end: NSCursor.resizeLeftRight.set()
        case .none: NSCursor.arrow.set()
        }
    }
}
