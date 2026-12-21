import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Observation
import SecondHandCore
import SecondHandRuntime

enum PermissionKind: String, CaseIterable, Identifiable {
    case screenRecording
    case accessibility
    case microphone
    case inputMonitoring

    var id: String { rawValue }

    init(_ p: RunPermission) {
        switch p {
        case .screenRecording: self = .screenRecording
        case .accessibility: self = .accessibility
        case .inputMonitoring: self = .inputMonitoring
        }
    }

    var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        case .microphone: "Microphone"
        case .inputMonitoring: "Input Monitoring"
        }
    }

    var detail: String {
        switch self {
        case .screenRecording: "Lets the agent see the screen."
        case .accessibility: "Lets the agent move the pointer and type."
        case .microphone: "Lets you talk to the agent (macOS 26 or later)."
        case .inputMonitoring: "Lets your own mouse and keyboard interrupt the agent."
        }
    }

    var symbol: String {
        switch self {
        case .screenRecording: "rectangle.dashed.badge.record"
        case .accessibility: "accessibility"
        case .microphone: "mic"
        case .inputMonitoring: "keyboard"
        }
    }

    var settingsURL: URL {
        let anchor = switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        case .microphone: "Privacy_Microphone"
        case .inputMonitoring: "Privacy_ListenEvent"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }
}

enum PermissionState: Equatable {
    case granted
    case denied
    case notDetermined

    var label: String {
        switch self {
        case .granted: "Granted"
        case .denied: "Not granted"
        case .notDetermined: "Not asked yet"
        }
    }
}

/// Permission state. It is polled once a second only while a window that shows it live
/// is open (onboarding, the Permissions window). Otherwise it is checked when the app
/// becomes active, when the command bar opens and just before a run.
@MainActor
@Observable
final class PermissionsModel {
    private(set) var states: [PermissionKind: PermissionState] = [:]
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var liveViewers: Set<String> = []
    @ObservationIgnored private var activeObserver: NSObjectProtocol?

    /// Fixed states (`--render-screens`): no system calls, no polling, no observers.
    @ObservationIgnored private let fixed: Bool

    init() {
        fixed = false
        refresh()
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    init(fixed states: [PermissionKind: PermissionState]) {
        fixed = true
        self.states = states
    }

    /// A window that shows permission state live opened (`on`) or closed.
    func setLive(_ on: Bool, for viewer: String) {
        guard !fixed else { return }
        if on { liveViewers.insert(viewer) } else { liveViewers.remove(viewer) }
        if liveViewers.isEmpty {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            refresh()
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    var allGranted: Bool {
        PermissionKind.allCases.allSatisfy { states[$0] == .granted }
    }

    /// What a run cannot start without, as of the last `refresh()`.
    var missingForRun: [RunPermission] {
        RunPreflight.missing { state(PermissionKind($0)) == .granted }
    }

    func state(_ kind: PermissionKind) -> PermissionState {
        states[kind] ?? .notDetermined
    }

    func refresh() {
        guard !fixed else { return }
        var next: [PermissionKind: PermissionState] = [:]
        next[.screenRecording] = CGPreflightScreenCaptureAccess() ? .granted : .denied
        // Hands need both (`SystemHandsPermissions`); macOS lists posting events under Accessibility.
        next[.accessibility] = AXIsProcessTrusted() && CGPreflightPostEventAccess() ? .granted : .denied
        next[.inputMonitoring] = CGPreflightListenEventAccess() ? .granted : .denied
        next[.microphone] = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        default: .denied
        }
        if next != states { states = next }
    }

    func request(_ kind: PermissionKind) {
        guard !fixed else { return }
        Log.app.info("Requesting permission: \(kind.rawValue, privacy: .public)")
        switch kind {
        case .screenRecording:
            if !CGRequestScreenCaptureAccess() { openSettings(kind) }
        case .accessibility:
            // Literal value of kAXTrustedCheckOptionPrompt; avoids a non-Sendable global.
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            if !AXIsProcessTrustedWithOptions(options) { openSettings(kind) }
        case .inputMonitoring:
            if !CGRequestListenEventAccess() { openSettings(kind) }
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in
                    Task { @MainActor in self.refresh() }
                }
            } else {
                openSettings(kind)
            }
        }
        refresh()
    }

    func openSettings(_ kind: PermissionKind) {
        guard !fixed else { return }
        NSWorkspace.shared.open(kind.settingsURL)
    }
}
