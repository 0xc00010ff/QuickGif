import AVFoundation
import AppKit
import SwiftUI

/// The review window’s content: the preview (if the recording has a picture), the trim strip,
/// then play/pause, the readout, Trash and Save.
struct ReviewView: View {
    let model: ReviewModel

    var body: some View {
        VStack(spacing: 0) {
            if model.kind.hasPreview {
                preview
                    .frame(width: model.contentWidth, height: model.previewAreaHeight)
                    .background(Color(nsColor: .underPageBackgroundColor))
                Divider()
            }
            VStack(spacing: 12) {
                TrimStrip(model: model)
                    .frame(width: model.contentWidth - 2 * ReviewModel.padding, height: TrimStrip.totalHeight(for: model.kind))
                controls
            }
            .padding(ReviewModel.padding)
        }
        .frame(width: model.contentWidth)
    }

    @ViewBuilder
    private var preview: some View {
        switch model.phase {
        case .loading:
            ProgressView().controlSize(.small)
        case .failed(let message):
            PreviewFailure(message: message)
        case .ready:
            if let player = model.videoPlayer {
                PlayerPreview(player: player, onClick: { model.togglePlay() })
                    .frame(width: model.previewSize.width, height: model.previewSize.height)
                    .help(model.isPlaying ? "Pause (Space)" : "Play (Space)")
                    .accessibilityLabel("Preview")
            } else if let image = model.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: model.previewSize.width, height: model.previewSize.height)
                    .contentShape(Rectangle())
                    .onTapGesture { model.togglePlay() }
                    .help(model.isPlaying ? "Pause (Space)" : "Play (Space)")
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.borderless)
            .disabled(!model.canEdit)
            .help(model.isPlaying ? "Pause (Space)" : "Play (Space)")
            .accessibilityLabel(model.isPlaying ? "Pause" : "Play")

            if model.isSaving {
                ProgressView(value: model.saveProgress)
                    .frame(width: 120)
                    .accessibilityLabel("Saving")
                Text("Saving…").foregroundStyle(.secondary)
            } else {
                Text(model.readout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button("Trash") { model.onTrash() }
                .keyboardShortcut(.delete, modifiers: .command)
                .help("Discard this recording (⌘⌫)")
            Button("Save") { model.onSave() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .help(model.saveHelp)
        }
        .disabled(model.isSaving)
    }
}

/// Why there’s no preview, and that saving still works.
struct PreviewFailure: View {
    let message: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("Can’t preview this recording").font(.headline)
            Text("\(message) You can still save it as recorded.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
    }
}

/// A movie preview: the player’s video layer, toggling playback on click.
struct PlayerPreview: NSViewRepresentable {
    let player: AVPlayer
    var onClick: () -> Void

    func makeNSView(context: Context) -> PlayerPreviewView {
        let view = PlayerPreviewView()
        view.playerLayer.player = player
        view.onClick = onClick
        return view
    }

    func updateNSView(_ view: PlayerPreviewView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        view.onClick = onClick
    }

    static func dismantleNSView(_ view: PlayerPreviewView, coordinator: ()) {
        view.playerLayer.player = nil
    }
}

final class PlayerPreviewView: NSView {
    var onClick: () -> Void = {}
    let playerLayer = AVPlayerLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick() }
}
