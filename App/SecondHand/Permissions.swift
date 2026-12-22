import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import SecondHandCore
import SecondHandRuntime

/// The real system calls behind `PermissionCenter`.
///
/// Rests on Apple's documented behaviour: the `CGRequest*` calls,
/// `AXIsProcessTrustedWithOptions` with the prompt option and
/// `AVCaptureDevice.requestAccess` show the system's own request; the `CGPreflight*`
/// calls answer without prompting. The owner must check on a real build that a grant
/// made while the app runs shows as "restart needed" (the live probe below), that the
/// restart brings the window back, and that after `tccutil reset` the request calls show
/// the system's request again in the same process.
@MainActor
final class SystemPermissions: PermissionSystem {
    /// What the calling process can use. Also the answer of `--permission-probe`.
    nonisolated static func check(_ p: AppPermission) -> Bool {
        switch p {
        case .screenRecording: CGPreflightScreenCaptureAccess()
        // Hands need both (`SystemHandsPermissions`); macOS lists posting events under Accessibility.
        case .accessibility: AXIsProcessTrusted() && CGPreflightPostEventAccess()
        case .inputMonitoring: CGPreflightListenEventAccess()
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        }
    }

    func isUsable(_ p: AppPermission) -> Bool { Self.check(p) }

    /// Runs this app's own executable with `--permission-probe <kind>`: a fresh process
    /// has no cached answer, so it sees a grant this process cannot use yet. It exits
    /// before the app starts (see `Launcher`).
    func liveState(_ p: AppPermission) async -> Bool? {
        guard p.hasLiveProbe, let exe = Bundle.main.executableURL else { return nil }
        let kind = p.rawValue
        return await Task.detached { Self.runProbe(executable: exe, kind: kind) }.value
    }

    nonisolated private static func runProbe(executable: URL, kind: String) -> Bool? {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = ["--permission-probe", kind]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(3)
        while proc.isRunning, Date() < deadline { usleep(20_000) }
        if proc.isRunning {
            proc.terminate()
            return nil
        }
        switch proc.terminationStatus {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }

    func neverAsked(_ p: AppPermission) -> Bool? {
        p == .microphone ? AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined : nil
    }

    func showSystemRequest(_ p: AppPermission) {
        Log.app.info("Showing the system request for: \(p.rawValue, privacy: .public)")
        switch p {
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
        case .accessibility:
            // Literal value of kAXTrustedCheckOptionPrompt; avoids a non-Sendable global.
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .inputMonitoring:
            _ = CGRequestListenEventAccess()
        case .microphone:
            AVCaptureDevice.requestAccess(for: .audio) { _ in } // the center's poll picks up the answer
        }
    }

    func openSettings(_ p: AppPermission) {
        NSWorkspace.shared.open(p.settingsURL)
    }

    /// `tccutil reset <service> <bundle id>` for this permission and this app only.
    func reset(_ p: AppPermission, bundleID: String) async -> Bool {
        // `tccutil reset <service>` without a bundle id clears every app's decision.
        guard PermissionReset.isValid(bundleID: bundleID) else { return false }
        let services = p.tccServices
        return await Task.detached {
            services.allSatisfy { service in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                proc.arguments = ["reset", service, bundleID]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                do { try proc.run() } catch { return false }
                proc.waitUntilExit()
                return proc.terminationStatus == 0
            }
        }.value
    }
}

/// Relaunches the app: a small shell waits for this process to exit, then opens the
/// bundle again. `resume` says which window to reopen.
@MainActor
enum AppRestart {
    static func relaunch(resume: ResumePoint?) {
        if let resume { ResumeStore().save(resume) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$2\"",
                          "sh", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        do {
            try proc.run()
        } catch {
            Log.app.error("Restart failed: \(String(describing: error), privacy: .public)")
            return
        }
        WindowManager.shared.isTerminating = true
        NSApp.terminate(nil)
    }
}
