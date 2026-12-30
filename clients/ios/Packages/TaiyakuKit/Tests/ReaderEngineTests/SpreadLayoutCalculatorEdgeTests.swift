import CoreModels
import Testing
@testable import ReaderEngine

@Suite(.timeLimit(.minutes(1)))
struct SpreadLayoutCalculatorEdgeTests {
    private func slots(landscape: Set<Int>) -> [PageSlot] {
        SpreadLayoutCalculator.buildSlots(pageCount: 8, landscapePages: landscape, mode: .doubleSpread)
    }

    @Test func onlyTheSlotsThatChangedAreReplacedAroundTheReadersPage() throws {
        // [0, 1–2, 3–4, 5–6, 7] becomes [0, 1–2, 3, 4, 5–6, 7].
        let diff = try #require(SpreadLayoutCalculator.anchorPreservingDisplayDiff(
            from: slots(landscape: []),
            to: slots(landscape: [4]),
            anchorPage: 7,
            direction: .ltr,
            mode: .doubleSpread
        ))
        #expect(diff.deletedDisplayIndices == [2])
        #expect(diff.insertedDisplayIndices == [2, 3])
        #expect(diff.displayIndexDelta == 1)
        #expect(diff.hasChanges)
    }

    @Test func slotsThatStayedTheSameNeedNoUpdate() throws {
        let diff = try #require(SpreadLayoutCalculator.anchorPreservingDisplayDiff(
            from: slots(landscape: [4]),
            to: slots(landscape: [4]),
            anchorPage: 7,
            direction: .rtl,
            mode: .doubleSpread
        ))
        #expect(!diff.hasChanges)
    }

    @Test(arguments: [-1, 8])
    func aPageOutsideTheVolumeRegroupsNothing(page: Int) {
        #expect(SpreadLayoutCalculator.toggleRegroup(at: page, pageCount: 8, currentBreakpoints: [4]) == [4])
    }

    @Test func aVolumeWhoseSlotsAreNotBuiltYetIsReadOnItsLastPageOnly() {
        #expect(!SpreadLayoutCalculator.isCompleted(pageIndex: 6, pageCount: 8, in: []))
        #expect(SpreadLayoutCalculator.isCompleted(pageIndex: 7, pageCount: 8, in: []))
    }
}
