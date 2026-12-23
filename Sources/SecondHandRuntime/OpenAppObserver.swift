import SecondHandAgent
import SecondHandCore
import SecondHandProtocol

/// Reports `open-app` to the session; the real launcher does the work.
///
/// The loop runs `open-app` itself, not through Hands, so no executor reports it. This
/// wrapper does: the step line when the loop looks the app up (`.command`, as for every
/// other command), and, when the app is in front, the loop's own success note
/// (`.stepDone`): "Opened X." after it started or switched to it, "X was already in
/// front." when it was. Failures come in the receipt, as for any command.
actor ObservingLauncher: AppLauncher {
    let inner: any AppLauncher
    private let emit: @Sendable (SessionEvent) -> Void
    /// The app the loop asked to open in this `open-app`, if it did.
    private var asked: LaunchableApp?

    init(inner: any AppLauncher, emit: @escaping @Sendable (SessionEvent) -> Void) {
        self.inner = inner
        self.emit = emit
    }

    func apps(named name: String) async -> [LaunchableApp] {
        let found = await inner.apps(named: name)
        report(name, found)
        return found
    }

    /// A quick request's check (`QuickRequests`): nothing runs, so no step line.
    func candidates(named name: String) async -> [LaunchableApp] { await inner.candidates(named: name) }

    /// A quick request's `open-app`, with its check's apps: the step line, as for `apps(named:)`.
    func reuse(_ found: [LaunchableApp], named name: String) async -> [LaunchableApp] {
        let apps = await inner.reuse(found, named: name)
        report(name, apps)
        return apps
    }

    private func report(_ name: String, _ found: [LaunchableApp]) {
        asked = nil
        emit(.command(ParsedCommand(seq: 0, frame: nil, sourceLine: Command.openApp(name).line,
                                    command: .openApp(found.first?.name ?? name))))
    }

    func open(_ app: LaunchableApp) async -> Bool {
        asked = app
        return await inner.open(app)
    }

    /// Passed on: without it the protocol's default (false) would turn the loop's
    /// Accessibility fallback off for every `open-app` in the app and the CLI.
    func activate(_ app: LaunchableApp) async -> Bool { await inner.activate(app) }

    /// Passed on: without it the protocol's default (nil) would keep the early `open-app` from
    /// ever opening after a pause.
    func installedAppNames() async -> [String]? { await inner.installedAppNames() }

    func isInFront(_ app: LaunchableApp) async -> Bool {
        let front = await inner.isInFront(app)
        // In front ends the command with `.ok` at once (`AgentLoop.runOpenApp`).
        if front {
            emit(.stepDone(asked == app ? AgentLoop.opened(app.name) : AgentLoop.alreadyInFront(app.name)))
            asked = nil
        }
        return front
    }
}
