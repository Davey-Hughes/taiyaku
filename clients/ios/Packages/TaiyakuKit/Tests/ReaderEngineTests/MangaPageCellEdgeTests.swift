import CoreModels
import Testing
@testable import ReaderEngine

@Suite(.timeLimit(.minutes(1)))
struct MangaPageCellEdgeTests {
    private func state(
        _ slot: PageSlot,
        _ direction: ReadingDirection = .ltr,
        leading: Bool = false,
        trailing: Bool = false
    ) -> PageSlotStatusState {
        var state = PageSlotStatusState()
        state.configure(slot: slot, readingDirection: direction, hasLeadingImage: leading, hasTrailingImage: trailing)
        return state
    }

    private let compared = PageSlot.compare(activePage: 3, companion: .aligned(pageIndex: 5, label: "EN"))

    @Test func aPageShowsSomethingOnceItHasLoadedOrFailed() {
        #expect(state(.single(3), leading: true).showsSomething)

        var loaded = state(.single(3))
        #expect(!loaded.showsSomething)
        loaded.markLoaded(side: .left)
        #expect(loaded.showsSomething)

        var failed = state(.single(3))
        failed.markError("Unable to load page 4.", side: .left)
        #expect(failed.showsSomething)
    }

    @Test func aPairShowsNothingUntilBothPagesAreThere() {
        var pair = state(.pair(leading: 1, trailing: 2))
        pair.markLoaded(side: .left)
        #expect(!pair.showsSomething)
        pair.markLoaded(side: .right)
        #expect(pair.showsSomething)
    }

    @Test(arguments: [ReadingDirection.ltr, .rtl])
    func theErrorOfTheOtherEditionAloneIsNotYetAPage(direction: ReadingDirection) {
        var cell = state(compared, direction)
        cell.markError("Not on this device.", side: cell.companionSide(for: direction))
        #expect(!cell.showsSomething)

        var failed = cell
        failed.markError("Unable to load page 4.", side: failed.activeSide(for: direction))
        #expect(failed.showsSomething)

        cell.markLoaded(side: cell.activeSide(for: direction))
        #expect(cell.showsSomething)
    }

    @Test(arguments: [ReadingDirection.ltr, .rtl])
    func comparedPagesAtHandAreShownWithoutASpinner(direction: ReadingDirection) {
        let both = state(compared, direction, leading: true, trailing: true)
        #expect(both.showsSomething)
        #expect(!both.showsSpinner(on: .left))
        #expect(!both.showsSpinner(on: .right))

        let active = state(compared, direction, leading: true)
        #expect(!active.showsSpinner(on: active.activeSide(for: direction)))
        #expect(active.showsSpinner(on: active.companionSide(for: direction)))
    }

    @Test func aPageThatIsNotInTheCellChangesNothingThere() {
        var pair = state(.pair(leading: 1, trailing: 2))
        let before = pair
        #expect(pair.markLoaded(pageIndex: 9) == nil)
        #expect(pair.markFailed("Unable to load page 10.", pageIndex: 9) == nil)
        #expect(pair == before)
        #expect(state(.single(3)).pageIndex(for: .right) == nil)
    }
}
