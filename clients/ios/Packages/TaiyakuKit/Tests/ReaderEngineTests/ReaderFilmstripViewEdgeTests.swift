import CoreModels
import Testing
@testable import ReaderEngine

@Suite(.timeLimit(.minutes(1)))
struct ReaderFilmstripViewEdgeTests {
    private func slots(_ pageCount: Int, landscape: Set<Int> = [], regrouped: Set<Int> = []) -> [PageSlot] {
        SpreadLayoutCalculator.buildSlots(
            pageCount: pageCount, landscapePages: landscape, mode: .doubleSpread, regroupBreakpoints: regrouped
        )
    }

    /// The items of the menu below the pages for the reader's page.
    private func menu(
        at page: Int,
        of pageCount: Int,
        landscape: Set<Int> = [],
        regrouped: Set<Int> = []
    ) -> [FilmstripRegroupAction] {
        FilmstripPresentationBuilder.currentSlotRegroupActions(
            currentPageIndex: page,
            slots: slots(pageCount, landscape: landscape, regrouped: regrouped),
            pageCount: pageCount,
            landscapePages: landscape,
            regroupBreakpoints: regrouped
        )
    }

    @Test func theCoverCanBePairedAndLetGoOfAgain() {
        #expect(slots(5).first == .single(0))
        #expect(menu(at: 0, of: 5).map(\.kind) == [.regroupFromPage(0)])
        #expect(menu(at: 0, of: 5).map(\.title) == ["Regroup from this page"])

        #expect(slots(5, regrouped: [0]).first == .pair(leading: 0, trailing: 1))
        for page in 0...1 {
            #expect(menu(at: page, of: 5, regrouped: [0]).map(\.kind) == [.clearBreakpoint(0)])
            #expect(menu(at: page, of: 5, regrouped: [0]).map(\.title) == ["Un-regroup this page"])
        }
    }

    @Test(arguments: [Set([0]), Set([1])])
    func aCoverThatCannotBePairedIsNotOfferedToBe(landscape: Set<Int>) {
        #expect(menu(at: 0, of: 5, landscape: landscape).isEmpty)
        #expect(menu(at: 0, of: 1).isEmpty)
    }

    @Test func aLastPageSplitFromItsPairCanBeJoinedToItAgain() {
        #expect(slots(5).last == .pair(leading: 3, trailing: 4))
        #expect(slots(5, regrouped: [4]).suffix(2) == [.single(3), .single(4)])
        for page in 3...4 {
            #expect(menu(at: page, of: 5, regrouped: [4]).map(\.kind) == [.clearBreakpoint(4)])
            #expect(menu(at: page, of: 5, regrouped: [4]).map(\.title) == ["Un-regroup this page"])
        }
    }

    @Test func aCoverRegroupedBesideAWidePageOffersToUndoIt() {
        let actions = FilmstripPresentationBuilder.contextActions(
            for: .single(0),
            pageCount: 5,
            landscapePages: [1],
            regroupBreakpoints: [0],
            mode: .doubleSpread
        )
        #expect(actions.map(\.kind) == [.clearBreakpoint(0), .resetAll])
        #expect(actions.map(\.isDestructive) == [false, true])
    }
}
