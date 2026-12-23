import CoreGraphics
import Testing
@testable import SecondHandCore

@Suite struct ElementSnapshotTests {
    private func element(_ n: Int, _ label: String) -> ScreenElement {
        ScreenElement(id: ElementID(n), role: .button, label: label, frame: CGRect(x: CGFloat(n) * 10, y: 0, width: 8, height: 8))
    }

    @Test func idsReadAsTheModelWritesThem() {
        #expect(ElementID(7).description == "e7")
        #expect(ElementID(2) < ElementID(10))
    }

    @Test func snapshotsFindTheirElementsById() {
        let s = ElementSnapshot(serial: 3, pid: 1, appName: "Notes", elements: [element(1, "a"), element(2, "b"), element(3, "c")])
        #expect(s.element(ElementID(2))?.label == "b")
        #expect(s.element(ElementID(4)) == nil && s.element(ElementID(0)) == nil)
        // Ids need not be 1...n (a caller may filter a snapshot): found by id all the same.
        let gaps = ElementSnapshot(serial: 4, pid: 1, appName: "Notes", elements: [element(2, "b"), element(5, "e")])
        #expect(gaps.element(ElementID(5))?.label == "e" && gaps.element(ElementID(1)) == nil)
    }

    /// What the walk found counts the listed elements and the ones the cut left out.
    @Test func aSnapshotCountsWhatWasSeenAndDropped() {
        let full = ElementSnapshot(serial: 1, pid: 1, appName: "Notes", elements: [element(1, "a"), element(2, "b")])
        #expect(full.dropped == 0 && full.seen == 2)
        let cut = ElementSnapshot(serial: 2, pid: 1, appName: "Notes", elements: [element(1, "a")], truncated: true, dropped: 5)
        #expect(cut.dropped == 5 && cut.seen == 6)
        #expect(ElementRole.search.rawValue == "search")
    }

    @Test func elementsClickAtTheirCenter() {
        let e = ScreenElement(id: ElementID(1), role: .field, label: "(empty)", frame: CGRect(x: 100, y: 40, width: 200, height: 24))
        #expect(e.center == CGPoint(x: 200, y: 52))
        #expect(e.enabled)
    }

    @Test func missesSayWhy() {
        #expect(ElementMiss.allCases.map(\.words) == ["is not in the element list", "is gone", "is disabled", "is covered by something else", "is off screen"])
        #expect(ElementSnapshotDefaults.budgetMs == 80 && ElementSnapshotDefaults.maxElements == 150 && ElementSnapshotDefaults.maxRows == 30)
    }
}
