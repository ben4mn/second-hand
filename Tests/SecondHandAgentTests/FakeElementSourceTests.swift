import CoreGraphics
import SecondHandCore
import SecondHandTesting
import Testing

// The scripted element source the loop's tests will use.

@Suite struct FakeElementSourceTests {
    private let snap = FakeElementSource.makeSnapshot([
        (.button, "All Clear", CGRect(x: 10, y: 10, width: 40, height: 30)),
        (.button, "4", CGRect(x: 10, y: 50, width: 40, height: 30)),
    ])

    @Test func itAnswersWithItsSnapshotAndRecordsTheCall() async {
        let fake = FakeElementSource(snapshot: snap)
        #expect(await fake.snapshot() == snap)
        let capped = await fake.snapshot(budgetMs: 40, maxElements: 1)
        #expect(capped?.elements.map(\.label) == ["All Clear"] && capped?.truncated == true)
        let cappedDropped: Int? = capped?.dropped
        let cappedSeen: Int? = capped?.seen
        #expect(cappedDropped == 1, "the cap's cut is counted")
        #expect(cappedSeen == 2)
        #expect(fake.snapshotCalls.map(\.budgetMs) == [80, 40] && fake.snapshotCalls.map(\.maxElements) == [150, 1])
        fake.setSnapshot(nil)
        #expect(await fake.snapshot() == nil)
    }

    @Test func itFindsElementsWhereTheSnapshotListedThem() async {
        let fake = FakeElementSource(snapshot: snap)
        #expect(await fake.locate(ElementID(2), in: snap) == .success(CGRect(x: 10, y: 50, width: 40, height: 30)))
        #expect(await fake.locate(ElementID(3), in: snap) == .failure(.notListed))
        fake.setLocation(ElementID(1), .failure(.covered))
        #expect(await fake.locate(ElementID(1), in: snap) == .failure(.covered))
        #expect(fake.locateCalls == [ElementID(2), ElementID(3), ElementID(1)])
        var disabled = snap
        disabled.elements[1].enabled = false
        #expect(await fake.locate(ElementID(2), in: disabled) == .failure(.disabled))
    }
}
