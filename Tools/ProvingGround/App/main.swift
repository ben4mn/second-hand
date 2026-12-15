import AppKit
import ProvingGroundKit

/// Logs every event the app dequeues, including those consumed by control tracking loops
/// (a button's mouse-up never reaches sendEvent, but it does pass through nextEvent).
final class PGApplication: NSApplication {
    var recorder: Recorder?

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?,
                            inMode mode: RunLoop.Mode, dequeue deqFlag: Bool) -> NSEvent? {
        let ev = super.nextEvent(matching: mask, until: expiration, inMode: mode, dequeue: deqFlag)
        if deqFlag, let ev { recorder?.record(ev) }
        return ev
    }
}

let options: CLIOptions
do {
    options = try CLIOptions.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n\(CLIOptions.usage)\n".utf8))
    exit(3)
}

let app = PGApplication.shared as! PGApplication
let delegate = AppDelegate(options: options)
app.recorder = delegate.recorder
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
