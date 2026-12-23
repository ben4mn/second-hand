import AppKit
import Foundation
import SecondHandProtocol
import SecondHandRuntime
import SecondHandVoice

// `secondhand`: run a task, grade a setup, or print permissions. Same libraries as
// the app; meant for automated end-to-end runs (for example in the test VM over SSH).

setvbuf(stdout, nil, _IOLBF, 0)

func writeErr(_ s: String) {
    FileHandle.standardError.write(Data((s + "\n").utf8))
}

let command: CLICommand
do {
    command = try CLIParser.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    writeErr("secondhand: \(error.message)\n\n\(CLIParser.usage)")
    exit(CLIParser.usageExitCode)
}

func loadCatalog() -> ModelCatalog {
    do {
        return try RuntimeCatalog.load()
    } catch {
        writeErr("secondhand: could not load the model catalog: \(error)")
        exit(1)
    }
}

/// Someone can answer prompts only if both stdin and stderr are a terminal.
let interactive = isatty(STDIN_FILENO) != 0 && isatty(STDERR_FILENO) != 0

let runner = {
    CLIRunner(catalog: loadCatalog(), interactive: interactive, readAnswer: { question in
        FileHandle.standardError.write(Data(question.utf8))
        return await Task.detached { readLine() }.value
    }, log: { writeErr($0) }, print: { Swift.print($0) })
}

/// Ctrl-C and SIGTERM stop the session cleanly (inputs released, overlay hidden).
final class SignalStopper: @unchecked Sendable {
    private var sources: [DispatchSourceSignal] = []
    private let lock = NSLock()
    private var session: Session?

    func install() {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            s.setEventHandler { [weak self] in
                guard let self else { return }
                let session = self.lock.withLock { self.session }
                guard let session else { exit(3) }
                writeErr("secondhand: stopping")
                Task { await session.stop() }
            }
            s.resume()
            sources.append(s)
        }
    }

    func register(_ s: Session) { lock.withLock { session = s } }
}

/// Download progress on stderr, every 10%.
final class PercentLog: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1
    func report(_ fraction: Double) {
        let step = Int(fraction * 10)
        let show: Bool = lock.withLock {
            guard step > last else { return false }
            last = step
            return true
        }
        if show { writeErr("  \(step * 10)%") }
    }
}

switch command {
case .help:
    print(CLIParser.usage)
    exit(0)

case .permissions:
    let report = PermissionReport.current()
    report.lines.forEach { print($0) }
    exit(report.allGranted ? 0 : 1)

case .checkSetup(let args):
    Task {
        let code = await runner().checkSetup(args)
        exit(code)
    }
    dispatchMain()

case .transcribe(let args):
    // On-device speech on a file: prints timed partial and final results, so the real
    // transcriber can be checked from Terminal. Needs no microphone.
    guard #available(macOS 26.0, *) else {
        writeErr("secondhand: on-device speech needs macOS 26")
        exit(1)
    }
    let url = URL(fileURLWithPath: (args.file as NSString).expandingTildeInPath)
    guard FileManager.default.isReadableFile(atPath: url.path) else {
        writeErr("secondhand: cannot read \(args.file)")
        exit(1)
    }
    let locale = args.locale.map { Locale(identifier: $0) } ?? .current
    Task {
        var availability = await OnDeviceTranscriber.availability(locale: locale)
        if availability == .needsDownload || availability == .preparing(progress: nil) {
            writeErr("secondhand: downloading the on-device speech model (once)")
            let shown = PercentLog()
            do {
                availability = try await OnDeviceTranscriber.installAssets(locale: locale) { p in shown.report(p) }
            } catch {
                writeErr("secondhand: the speech model could not be downloaded: \(error.localizedDescription)")
                exit(1)
            }
        }
        guard availability == .ready else {
            writeErr("secondhand: \(availability.summary)")
            exit(1)
        }
        let code = await runner().transcribe(OnDeviceTranscriber.transcribe(file: url, locale: locale))
        exit(code)
    }
    dispatchMain()

case .elements(let args):
    // One snapshot of the front window, read only (Accessibility); nothing is sent anywhere.
    Task {
        let code = await runner().elements(args, source: CLIRunner.readOnlyElementSource())
        exit(code)
    }
    // The main run loop, as for `run`: the workspace's frontmost app refreshes only when it turns.
    RunLoop.main.add(Port(), forMode: .default)
    RunLoop.main.run()

case .run(let args):
    let r = runner()
    let stopper = SignalStopper()
    stopper.install()
    let env = LiveEnvironment(configuration: r.liveConfiguration(baseURL: args.baseURL, audit: args.audit, showOverlay: args.showOverlay,
                                                                 setup: args.setup, doneUnseen: args.doneUnseen,
                                                                 staysOpen: !args.then.isEmpty, requestCanApprove: args.requestCanApprove))
    Task {
        let code = await r.run(args, environment: env, register: { stopper.register($0) })
        exit(code)
    }
    if args.showOverlay {
        // The overlay is AppKit panels: run a real application loop (no Dock icon).
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.run()
    } else {
        // The main run loop, not `dispatchMain()`: the workspace's facts (the frontmost app,
        // the running apps) refresh only when it turns. The port keeps it from returning.
        RunLoop.main.add(Port(), forMode: .default)
        RunLoop.main.run()
    }
}
