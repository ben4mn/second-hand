// Second Hand VM smoke test.
// Proves, inside a test VM, that a signed app has the permissions a live
// computer-use agent needs:
//   1. capture one ScreenCaptureKit frame and save it as PNG
//   2. post a synthetic click and typed text into TextEdit
//   3. read the text back through Accessibility and from the saved file
// Usage: SecondHandSmoke.app/Contents/MacOS/SecondHandSmoke --out <dir>
// (normally launched with `open -W -n SecondHandSmoke.app --args --out <dir>`)
// Writes <dir>/smoke.json, <dir>/smoke.log, <dir>/frame.png. Exit 0 = pass.

import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import ScreenCaptureKit

let args = CommandLine.arguments
let outDir: URL = {
    if let i = args.firstIndex(of: "--out"), i + 1 < args.count {
        return URL(fileURLWithPath: args[i + 1])
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("results")
}()
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

var logLines: [String] = []
func log(_ s: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)"
    logLines.append(line)
    FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
    try? logLines.joined(separator: "\n").write(to: outDir.appendingPathComponent("smoke.log"), atomically: true, encoding: .utf8)
}

var results: [String: Any] = [:]

func finish(_ ok: Bool) -> Never {
    results["pass"] = ok
    results["bundleID"] = Bundle.main.bundleIdentifier ?? "?"
    if let data = try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: outDir.appendingPathComponent("smoke.json"))
    }
    log(ok ? "SMOKE PASS" : "SMOKE FAIL")
    exit(ok ? 0 : 1)
}

// MARK: permission preflight (no prompts)
let micStatus: String = {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: return "authorized"
    case .denied: return "denied"
    case .restricted: return "restricted"
    case .notDetermined: return "notDetermined"
    @unknown default: return "unknown"
    }
}()
let perms: [String: Any] = [
    "screenCapture": CGPreflightScreenCaptureAccess(),
    "accessibility": AXIsProcessTrusted(),
    "postEvent": CGPreflightPostEventAccess(),
    "listenEvent": CGPreflightListenEventAccess(),
    "microphone": micStatus,
    "microphoneDevicePresent": AVCaptureDevice.default(for: .audio) != nil,
]
results["permissions"] = perms
log("permissions: \(perms)")

// MARK: 1. ScreenCaptureKit frame -> PNG
func captureFrame() async throws -> (Int, Int) {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    guard let display = content.displays.first else { throw NSError(domain: "smoke", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display"]) }
    let filter = SCContentFilter(display: display, excludingWindows: [])
    let cfg = SCStreamConfiguration()
    cfg.width = display.width
    cfg.height = display.height
    cfg.showsCursor = true
    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    let rep = NSBitmapImageRep(cgImage: image)
    guard let png = rep.representation(using: .png, properties: [:]) else { throw NSError(domain: "smoke", code: 2) }
    try png.write(to: outDir.appendingPathComponent("frame.png"))
    return (image.width, image.height)
}

// MARK: helpers
func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}
func findTextArea(_ el: AXUIElement, depth: Int = 0) -> AXUIElement? {
    if (axAttr(el, kAXRoleAttribute) as? String) == kAXTextAreaRole { return el }
    guard depth < 8, let kids = axAttr(el, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
    for k in kids { if let f = findTextArea(k, depth: depth + 1) { return f } }
    return nil
}
func frameOf(_ el: AXUIElement) -> CGRect? {
    guard let pv = axAttr(el, kAXPositionAttribute), let sv = axAttr(el, kAXSizeAttribute) else { return nil }
    var p = CGPoint.zero, s = CGSize.zero
    AXValueGetValue(pv as! AXValue, .cgPoint, &p)
    AXValueGetValue(sv as! AXValue, .cgSize, &s)
    return CGRect(origin: p, size: s)
}
let src = CGEventSource(stateID: .hidSystemState)
func click(_ p: CGPoint) {
    CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(100_000)
    CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(60_000)
    CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
}
func typeText(_ s: String) {
    for ch in s.utf16 {
        var c = ch
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down)
            e?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &c)
            e?.post(tap: .cghidEventTap)
        }
        usleep(20_000)
    }
}
func keyCombo(_ key: CGKeyCode, flags: CGEventFlags) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down)
        e?.flags = flags
        e?.post(tap: .cghidEventTap)
        usleep(50_000)
    }
}
func wait(_ secs: Double, _ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(secs)
    while Date() < end { if cond() { return true }; usleep(200_000) }
    return cond()
}

// MARK: run
Task {
    var ok = true
    do {
        let (w, h) = try await captureFrame()
        results["capture"] = ["ok": true, "width": w, "height": h, "png": "frame.png"]
        log("captured SCK frame \(w)x\(h)")
    } catch {
        ok = false
        results["capture"] = ["ok": false, "error": "\(error)"]
        log("capture failed: \(error)")
    }

    // 2. TextEdit: open a fresh plain-text file, click into it, type.
    let token = "second-hand smoke \(UUID().uuidString.prefix(8))"
    let doc = outDir.appendingPathComponent("smoke-textedit.txt")
    try? "".write(to: doc, atomically: true, encoding: .utf8)
    let te = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = true
    var app: NSRunningApplication?
    do { app = try await NSWorkspace.shared.open([doc], withApplicationAt: te, configuration: cfg) }
    catch { log("open TextEdit error: \(error)") }
    var typed: [String: Any] = ["token": token]
    if let app {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var area: AXUIElement?
        _ = wait(15) {
            if let wins = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement], let w = wins.first { area = findTextArea(w) }
            return area != nil
        }
        if let area, let f = frameOf(area) {
            let p = CGPoint(x: f.midX, y: f.minY + min(40, f.height / 2))
            typed["clickPoint"] = ["x": p.x, "y": p.y]
            app.activate()
            usleep(500_000)
            click(p)
            usleep(400_000)
            typeText(token)
            log("typed token into TextEdit at \(p)")
            // 3a. read back over AX
            var axValue = ""
            let axOK = wait(5) {
                axValue = (axAttr(area, kAXValueAttribute) as? String) ?? ""
                return axValue.contains(token)
            }
            typed["axReadback"] = axOK
            typed["axValue"] = axValue
            // 3b. save (cmd-S) and read back the file
            keyCombo(1, flags: .maskCommand) // kVK_ANSI_S
            var fileText = ""
            let fileOK = wait(8) {
                fileText = (try? String(contentsOf: doc, encoding: .utf8)) ?? ""
                return fileText.contains(token)
            }
            typed["fileReadback"] = fileOK
            typed["fileText"] = fileText
            log("AX readback=\(axOK) file readback=\(fileOK)")
            if !(axOK && fileOK) { ok = false }
            // Post-typing frame for the record.
            if let (w, h) = try? await captureFrame() { log("post-type frame \(w)x\(h)") }
            app.terminate()
        } else {
            ok = false
            typed["error"] = "no TextEdit text area via AX (accessibility=\(AXIsProcessTrusted()))"
            log("no text area found")
        }
    } else {
        ok = false
        typed["error"] = "TextEdit did not launch"
    }
    results["textedit"] = typed
    finish(ok)
}

// Safety net: never hang a test run.
DispatchQueue.main.asyncAfter(deadline: .now() + 90) { log("timeout"); finish(false) }
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
