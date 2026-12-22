import Foundation
import Synchronization
import Testing
@testable import SecondHandInput

// The app in front is read from Accessibility first: the workspace's frontmost app is updated
// by main-run-loop notifications and, live in the command-line tool, did not catch up after
// `open-app` (docs/hands.md, "The app in front"). No real Accessibility calls here.

@Suite struct FrontAppTests {
    /// The workspace-style source never updates; the Accessibility-style source does.
    @Test func theAccessibilityReadingWinsOverAWorkspaceReadingThatNeverUpdates() {
        let focused = Mutex<pid_t?>(10)
        let reader = FrontAppReader(accessibility: { focused.withLock { $0 } }, workspace: { 10 })
        #expect(reader.pid() == 10)
        focused.withLock { $0 = 41 } // open-app brought pid 41 forward; the workspace still says 10
        #expect(reader.pid() == 41)
        let backend = SystemAXBackend(frontApp: reader)
        #expect(backend.frontmostPID() == 41, "the backend's target and policy readings use it")
    }

    @Test func theWorkspaceReadingIsOnlyTheFallback() {
        let unreadable = FrontAppReader(accessibility: { nil }, workspace: { 10 })
        #expect(unreadable.pid() == 10, "Accessibility cannot be read: the workspace's answer")
        let bad = FrontAppReader(accessibility: { 0 }, workspace: { 10 })
        #expect(bad.pid() == 10, "no pid 0")
        let neither = FrontAppReader(accessibility: { nil }, workspace: { nil })
        #expect(neither.pid() == nil && neither.app() == nil)
    }

    @Test func everyLiveReaderOfTheAppInFrontUsesIt() {
        // The defaults: the live reader in the backend (targets, the safety policy's front app,
        // the audit) and in the element list.
        let reader = FrontAppReader(accessibility: { 7 }, workspace: { 3 })
        #expect(SystemAXBackend(frontApp: reader).frontApp.pid() == 7)
        #expect(AXElementSource(frontApp: reader).frontApp.pid() == 7)
    }
}

/// Review 22 Dec: a non-activating panel (Second Hand's command bar or HUD) can hold key focus
/// while another app is in front. Our own process is the app in front only when the
/// workspace says so too.
@Suite struct FrontAppOwnProcessTests {
    @Test func ourOwnProcessIsNotTheAppInFrontWhenTheWorkspaceNamesAnother() {
        let own: pid_t = 500
        #expect(FrontAppReader(accessibility: { own }, workspace: { 41 }, ownPID: own).pid() == 41, "own panel holds key: the workspace's app")
        #expect(FrontAppReader(accessibility: { own }, workspace: { own }, ownPID: own).pid() == own, "both name us: us")
        #expect(FrontAppReader(accessibility: { own }, workspace: { nil }, ownPID: own).pid() == own)
        #expect(FrontAppReader(accessibility: { nil }, workspace: { own }, ownPID: own).pid() == own)
        #expect(FrontAppReader(accessibility: { nil }, workspace: { nil }, ownPID: own).pid() == nil)
        #expect(FrontAppReader(accessibility: { 30 }, workspace: { 41 }, ownPID: own).pid() == 30, "another app: Accessibility's")
        #expect(FrontAppReader.live.ownPID == ProcessInfo.processInfo.processIdentifier)
    }
}
