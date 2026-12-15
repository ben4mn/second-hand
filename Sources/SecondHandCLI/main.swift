import AppKit
import Foundation
import SecondHandProtocol
import SecondHandRuntime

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

case .run(let args):
    let r = runner()
    let stopper = SignalStopper()
    stopper.install()
    let env = LiveEnvironment(configuration: r.liveConfiguration(baseURL: args.baseURL, audit: args.audit, showOverlay: args.showOverlay))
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
        dispatchMain()
    }
}
