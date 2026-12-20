import AVFoundation
import AppKit

/// Microphone (TCC) permission helpers. Only `request()` can show the system prompt.
enum MicrophonePermission {
    enum Status {
        /// Never asked: `request()` will show the system prompt.
        case notDetermined
        case granted
        /// Turned off in System Settings; only the user can change it there.
        case denied
        /// Blocked by a device-management profile.
        case restricted
    }

    /// The current state. Does not prompt.
    static var status: Status {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }

    static var isGranted: Bool { status == .granted }

    /// Shows the system prompt if the user has never been asked; otherwise returns the
    /// current answer at once. Resumes on an arbitrary queue.
    static func request() async -> Bool {
        if status != .notDetermined { return isGranted }
        return await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// Opens System Settings → Privacy & Security → Microphone.
    static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}
