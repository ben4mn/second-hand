import Foundation
import SecondHandAgent
import SecondHandInput
import SecondHandVoice
import Synchronization

/// The installed apps' names, where any thread can read them: the speech shape is asked from
/// the audio side (`QuickSpeechShape`), and the early `open-app` reads them too
/// (`LiveContext.installedAppNames`). Filled when the command bar opens or listening starts
/// (`refresh`, off the main thread), and whenever a session's lookups read the Applications
/// folders afresh (`listener`). Nil until then: no open-app request then ends early.
public final class InstalledAppNames: Sendable {
    /// The app's one copy.
    public static let shared = InstalledAppNames()

    private let box: NamesBox
    /// Its own lookups, through a cache that reads the folders once a minute at most.
    private let opener: AppOpener

    public init() {
        let box = NamesBox()
        self.box = box
        opener = AppOpener(cache: InstalledAppCache(onRefresh: { box.set(AppOpener.names(of: $0)) }))
    }

    /// The names, one entry per app and name (`AppOpener.names(of:)`); nil while not known.
    public var current: [String]? { box.value }

    public func set(_ names: [String]) { box.set(names) }

    /// Reads the installed apps now (from the cache's copy when it is under a minute old). It
    /// reads bundles: call it off the main thread.
    public func refresh() { box.set(opener.installedAppNames()) }

    /// For a session's own app cache (`InstalledAppCache.onRefresh`): its fresh reads land here.
    public func listener() -> @Sendable ([AppOpener.Candidate]) -> Void {
        { [box] in box.set(AppOpener.names(of: $0)) }
    }
}

private final class NamesBox: Sendable {
    private let names = Mutex<[String]?>(nil)
    var value: [String]? { names.withLock { $0 } }
    func set(_ n: [String]) { names.withLock { $0 = n } }
}

/// Whether spoken words look like a finished request, for the end of an utterance
/// (`UtteranceTracker.Settings.shape`): `.complete` (a short pause ends it) only for a whole
/// quick request (`QuickRequests.looksComplete`) with no `type` part (people pause while they
/// dictate) and no click by label (the label may go on), whose every app is exactly one
/// installed app by that name with no longer installed name that begins with it ("open Safari"
/// while "Safari Technology Preview" is installed, `EarlyStart.isNamePrefixOfLonger`); with the
/// names not known, a request that opens an app is never `.complete`. Anything else: the speech
/// module's own rule (`SpeechShape.trailingConnective`). Pure, cheap, and safe on any thread;
/// it never logs the words.
public enum QuickSpeechShape {
    public static func shape(_ text: String, installed: [String]?) -> SpeechShape {
        isFinishedQuickRequest(text, installed: installed) ? .complete : SpeechShape.trailingConnective(text)
    }

    /// The shape with the names read when it is asked (`InstalledAppNames.current`).
    public static func make(names: @escaping @Sendable () -> [String]?) -> @Sendable (String) -> SpeechShape {
        { text in shape(text, installed: names()) }
    }

    static func isFinishedQuickRequest(_ text: String, installed: [String]?) -> Bool {
        guard QuickRequests.looksComplete(text), let steps = QuickRequests.parse(text) else { return false }
        for step in steps {
            switch step {
            case .type, .click:
                return false
            case .key, .scroll:
                continue
            case .openApp(let names):
                guard let installed, isOneApp(names, installed) else { return false }
            }
        }
        return true
    }

    /// As the quick request's lookup reads `names` (the first one with any match counts): that
    /// name is exactly one installed app's, and no longer installed name begins with it.
    static func isOneApp(_ names: [String], _ installed: [String]) -> Bool {
        for name in names {
            let count = installed.filter { $0.caseInsensitiveCompare(name) == .orderedSame }.count
            guard count > 0 else { continue }
            return count == 1 && !EarlyStart.isNamePrefixOfLonger(name, installed: installed)
        }
        return false
    }
}
