import Foundation
import Testing
@testable import SecondHandInput

/// Which apps `open-app` may start (review 6, item 1).
@Suite struct AppOpenerTests {
    let home = "/Users/person"

    @Test func onlyApplicationsFoldersCount() {
        let table: [(String, Bool)] = [
            ("/Applications/Calculator.app", true), ("/Applications/Setapp/Tool.app", true), ("/Applications/Utilities/Disk Utility.app", true),
            ("/System/Applications/Calculator.app", true), ("/System/Applications/Utilities/Terminal.app", true),
            ("/System/Library/CoreServices/Finder.app", true), ("/Users/person/Applications/Tool.app", true),
            ("/Users/person/Downloads/Tool.app", false), ("/Volumes/Tool/Tool.app", false), ("/private/tmp/Tool.app", false),
            ("/Applications/../Users/person/Downloads/Tool.app", false), ("/Applicationsfoo/Tool.app", false), ("/Applications", false),
        ]
        for (path, allowed) in table { #expect(AppOpener.isInApplicationsFolder(path, home: home) == allowed, "\(path)") }
    }

    /// Safari lives in the system's app cryptex: `/Applications/Safari.app` is a symbolic link
    /// into it, and the link is resolved before the check.
    @Test func safariInTheAppCryptexIsInAnApplicationsFolder() {
        let table: [(String, Bool)] = [
            ("/Applications/Safari.app", true),
            ("/System/Cryptexes/App/System/Applications/Safari.app", true),
            ("/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app", true),
            ("/System/Volumes/Preboot/Cryptexes/App/usr/bin/x.app", false), ("/System/Volumes/Preboot/evil/Applications/x.app", false),
            ("/tmp/Applications/x.app", false), ("/System/Volumes/Preboot/Cryptexes/App/System/Applicationsfoo/x.app", false),
            ("/System/Cryptexes/App/System/Applications/../../usr/x.app", false), ("/System/Cryptexes/App/System/Applications", false),
        ]
        for (path, allowed) in table { #expect(AppOpener.isInApplicationsFolder(path, home: home) == allowed, "\(path)") }
    }

    @Test func aQuarantineWithoutTheUserApprovedFlagIsRefused() {
        #expect(AppOpener.isUnapprovedQuarantine("0083;676a1b2c;Safari;ABC"), "downloaded, never opened")
        #expect(!AppOpener.isUnapprovedQuarantine("00c3;676a1b2c;Safari;ABC"), "opened and approved by the person")
        #expect(AppOpener.isUnapprovedQuarantine(""), "unreadable: refused")
    }

    private func candidate(_ path: String, running: Bool = false, quarantine: String? = nil, rank: Int = 0) -> AppOpener.Candidate {
        AppOpener.Candidate(url: URL(fileURLWithPath: path), names: ["Tool"], bundleID: "com.example.tool", isRunning: running,
                            quarantine: quarantine, rank: rank)
    }

    private func choose(_ cs: [AppOpener.Candidate]) -> [InstalledApp] {
        AppOpener.choose("Tool", from: cs, ownPath: "/Applications/Second Hand.app", ownID: "org.example.secondhand", home: home)
    }

    @Test func aCopyInDownloadsMayOnlyBeBroughtToTheFrontIfItRuns() {
        #expect(choose([candidate("/Users/person/Downloads/Tool.app")]).first?.refusal == .notInApplicationsFolder)
        #expect(choose([candidate("/Users/person/Downloads/Tool.app", running: true)]).first?.refusal == nil, "the person started it")
    }

    @Test func aQuarantinedCopyInApplicationsIsRefused() {
        #expect(choose([candidate("/Applications/Tool.app", quarantine: "0083;0;Safari;x")]).first?.refusal == .quarantined)
        #expect(choose([candidate("/Applications/Tool.app", quarantine: "00c3;0;Safari;x")]).first?.refusal == nil)
    }

    @Test func aDiskImageIsNotAnApplicationsFolder() {
        #expect(choose([candidate("/Volumes/Tool 2.0/Tool.app")]).first?.refusal == .notInApplicationsFolder)
    }

    @Test func ofTwoCopiesTheAllowedOneComesFirst() {
        let apps = choose([candidate("/Users/person/Downloads/Tool.app", rank: 0), candidate("/Applications/Tool.app", rank: 5)])
        #expect(apps.map(\.url.path) == ["/Applications/Tool.app", "/Users/person/Downloads/Tool.app"])
        #expect(apps.map(\.refusal) == [nil, .notInApplicationsFolder])
    }

    @Test func aHelperInsideSecondHandIsOwn() {
        let helper = AppOpener.Candidate(url: URL(fileURLWithPath: "/Applications/Second Hand.app/Contents/Helpers/Tool.app"), names: ["Tool"],
                                         bundleID: "org.example.helper", isRunning: false)
        #expect(choose([helper]).first?.isOwn == true)
    }

    /// L1: the running app in front is matched by its bundle location (with or without the
    /// trailing slash a directory URL gets) or its bundle id.
    @Test func theAppInFrontIsMatchedByLocationOrBundleID() {
        let app = InstalledApp(name: "Calculator", bundleID: "com.apple.calculator", url: URL(fileURLWithPath: "/System/Applications/Calculator.app"),
                               isRunning: true, isOwn: false)
        #expect(AppOpener.isSame(app, url: URL(string: "file:///System/Applications/Calculator.app/"), bundleID: nil))
        #expect(AppOpener.isSame(app, url: URL(string: "file:///Volumes/Other/Calculator.app/"), bundleID: "com.apple.calculator"))
        #expect(!AppOpener.isSame(app, url: URL(string: "file:///System/Applications/TextEdit.app/"), bundleID: "com.apple.TextEdit"))
        var noID = app
        noID.bundleID = nil
        #expect(!AppOpener.isSame(noID, url: nil, bundleID: nil), "no facts: not the same")
    }
}
