import AppKit
import SwiftUI

/// Rows shared by the options panel under a selection and the audio options panel,
/// so the two read as one design.

/// What the panels know about microphone access. Reading the status never prompts;
/// only ticking Microphone while it is undetermined does.
@MainActor
@Observable
final class MicrophoneAccess {
    static let shared = MicrophoneAccess()

    private(set) var status = MicrophonePermission.status

    private init() {
        // Coming back from System Settings: pick up the new answer.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { MicrophoneAccess.shared.refresh() }
        }
    }

    func refresh() {
        let current = MicrophonePermission.status
        if current != status { status = current }
    }

    /// Access was refused (or is blocked); only System Settings can change it.
    var isBlocked: Bool { status == .denied || status == .restricted }
}

/// Record · Review before saving · Delay. `leading` sits before Record (the audio panel's ✕).
struct StartRow<Leading: View>: View {
    @Bindable var prefs: Preferences
    /// False disables Record and the delays; `disabledReason` then explains why.
    var canStart = true
    var disabledReason = ""
    let onStart: (StartDelay) -> Void
    @ViewBuilder var leading: Leading

    var body: some View {
        HStack(spacing: 8) {
            leading

            Button { onStart(.now) } label: {
                Label("Record", systemImage: "record.circle")
                    .padding(.horizontal, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            .fixedSize()
            .disabled(!canStart)
            .help(canStart ? "Start recording now (Return)" : disabledReason)

            Toggle("Review before saving", isOn: $prefs.options.reviewBeforeSaving)
                .toggleStyle(.checkbox)
                .fixedSize()
                .padding(.leading, 4)
                .help("After Stop, trim the recording before it is saved")

            Spacer(minLength: 16)

            Text("Delay").foregroundStyle(.secondary).fixedSize()
            ForEach(StartDelay.allCases.filter { $0 != .now }) { delay in
                Button(delay.label) { onStart(delay) }
                    .disabled(!canStart)
                    .help(canStart ? "Start recording in \(delay.rawValue) seconds" : disabledReason)
            }
        }
    }
}

extension StartRow where Leading == EmptyView {
    init(prefs: Preferences, canStart: Bool = true, disabledReason: String = "", onStart: @escaping (StartDelay) -> Void) {
        self.init(prefs: prefs, canStart: canStart, disabledReason: disabledReason, onStart: onStart) { EmptyView() }
    }
}

/// Sound: Computer audio · Microphone, with a note when microphone access is off.
struct SoundRow: View {
    @Binding var sources: AudioSources
    let access: MicrophoneAccess
    /// Shows the system prompt (the host first moves anything that would cover it) and
    /// calls back with the answer on the main queue.
    let requestMicrophone: (@escaping (Bool) -> Void) -> Void
    /// The note's Open Settings… action. Under a selection the host first gets its
    /// screen-covering overlays out of the way.
    var openSettings: () -> Void = { MicrophonePermission.openSystemSettings() }

    var body: some View {
        HStack(spacing: 8) {
            OptionsRowLabel("Sound")
            Toggle("Computer audio", isOn: $sources.systemAudio)
                .toggleStyle(.checkbox)
                .fixedSize()
                .help("Record what the Mac plays")
            Toggle("Microphone", isOn: microphone)
                .toggleStyle(.checkbox)
                .fixedSize()
                .padding(.leading, 8)
                .help(access.isBlocked ? "QuickGif isn’t allowed to use the microphone" : "Record your voice")

            if showsNote {
                MicrophoneNote(openSettings: openSettings)
                    .padding(.leading, 6)
            }
            Spacer(minLength: 0)
        }
    }

    /// The note shows while the microphone is wanted but access is off.
    private var showsNote: Bool { sources.microphone && access.isBlocked }

    /// Shows on only while access is granted. Ticking it while undetermined asks; while
    /// blocked it records the wish (which shows the note) and a second click withdraws it.
    private var microphone: Binding<Bool> {
        Binding(
            get: { sources.microphone && access.status == .granted },
            set: { on in
                access.refresh()
                switch access.status {
                case .granted:
                    sources.microphone = on
                case .denied, .restricted:
                    sources.microphone.toggle()
                case .notDetermined:
                    guard on else { sources.microphone = false; return }
                    requestMicrophone { _ in
                        access.refresh()
                        // Granted: on. Refused: kept as a wish, so the note explains why it is off.
                        sources.microphone = true
                    }
                }
            }
        )
    }
}

/// “Microphone access is off. Open Settings…”
private struct MicrophoneNote: View {
    let openSettings: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .imageScale(.small)
            Text("No access.")
                .foregroundStyle(.secondary)
                .fixedSize()
            Button("Open Settings…", action: openSettings)
                .buttonStyle(.link)
                .fixedSize()
                .help("Allow QuickGif under Privacy & Security › Microphone")
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Microphone access is off. Open Settings to allow it.")
    }
}

private enum TimerChoice: Hashable {
    case preset(MaxDuration)
    case custom
}

/// Timer: Off · 3s · 6s · 30s · 60s · Custom [ ] sec.
struct TimerRow: View {
    @Bindable var prefs: Preferences

    private static let customSecondsKey = "QuickGif.CustomTimerSeconds"
    @AppStorage(TimerRow.customSecondsKey) private var customSeconds = 45
    @State private var customSelected: Bool
    @State private var customText: String
    @FocusState private var customFocused: Bool

    init(prefs: Preferences) {
        self.prefs = prefs
        let duration = prefs.options.maxDuration
        let remembered = UserDefaults.standard.object(forKey: TimerRow.customSecondsKey) as? Int ?? 45
        _customSelected = State(initialValue: !duration.isPreset)
        _customText = State(initialValue: String(duration.isPreset ? remembered : duration.seconds ?? remembered))
    }

    var body: some View {
        HStack(spacing: 8) {
            OptionsRowLabel("Timer")
            Picker("Timer", selection: timerChoice) {
                ForEach(MaxDuration.presets, id: \.self) { Text($0.label).tag(TimerChoice.preset($0)) }
                Text("Custom").tag(TimerChoice.custom)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Stop recording automatically")

            if customSelected {
                TextField("Seconds", text: $customText)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 52)
                    .focused($customFocused)
                    .onChange(of: customText) { applyCustomText() }
                    .onChange(of: customFocused) { if !customFocused { customText = String(customSeconds) } }
                    .help("Seconds to record before stopping")
                Text("sec").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var timerChoice: Binding<TimerChoice> {
        Binding(
            get: { customSelected ? .custom : .preset(prefs.options.maxDuration) },
            set: { choice in
                switch choice {
                case .preset(let duration):
                    customSelected = false
                    prefs.options.maxDuration = duration
                case .custom:
                    customSelected = true
                    customText = String(customSeconds)
                    prefs.options.maxDuration = .seconds(customSeconds)
                }
            }
        )
    }

    /// Applies the typed value live (clamped), so Return can start right away.
    private func applyCustomText() {
        guard let value = Int(customText.trimmingCharacters(in: .whitespaces)), value > 0 else { return }
        customSeconds = min(max(value, 1), 3600)
        prefs.options.maxDuration = .seconds(customSeconds)
    }
}

/// Save to [folder] · Name [ ] .ext
struct SaveRow: View {
    @Bindable var prefs: Preferences
    let format: OutputFormat
    let onChooseFolder: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            OptionsRowLabel("Save to")
            Menu {
                ForEach(Self.standardFolders, id: \.self) { url in
                    Button { prefs.options.saveDirectory = url } label: { folderLabel(url) }
                }
                Divider()
                Button("Choose…") { onChooseFolder() }
            } label: {
                folderLabel(prefs.options.saveDirectory)
            }
            .fixedSize()
            .help(prefs.options.saveDirectory.path)

            Text("Name").foregroundStyle(.secondary).padding(.leading, 8)
            TextField(RecordingOptions.autoFileName(), text: $prefs.options.fileName)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .help("File name; leave empty for the date and time")
            Text(".\(format.fileExtension)").foregroundStyle(.secondary)
        }
    }

    private func folderLabel(_ url: URL) -> some View {
        Label {
            Text(FileManager.default.displayName(atPath: url.path))
        } icon: {
            Image(nsImage: Self.icon(for: url))
        }
        .labelStyle(.titleAndIcon)
    }

    private static let standardFolders: [URL] = [
        FileManager.SearchPathDirectory.desktopDirectory, .downloadsDirectory, .picturesDirectory, .moviesDirectory,
        .musicDirectory,
    ].compactMap { FileManager.default.urls(for: $0, in: .userDomainMask).first }

    private static func icon(for url: URL) -> NSImage {
        let image = NSWorkspace.shared.icon(forFile: url.path).copy() as! NSImage
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}

/// The secondary label that starts a row, a fixed width so the rows' controls line up.
struct OptionsRowLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(width: 52, alignment: .leading)
    }
}

enum SaveFolderPanel {
    /// Asks where recordings go and stores the answer. Modal.
    @MainActor
    static func run() {
        let openPanel = NSOpenPanel()
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.canCreateDirectories = true
        openPanel.allowsMultipleSelection = false
        openPanel.prompt = "Choose"
        openPanel.message = "Choose where QuickGif saves recordings."
        openPanel.directoryURL = Preferences.shared.options.saveDirectory
        if openPanel.runModal() == .OK, let url = openPanel.url {
            Preferences.shared.options.saveDirectory = url
        }
    }
}
