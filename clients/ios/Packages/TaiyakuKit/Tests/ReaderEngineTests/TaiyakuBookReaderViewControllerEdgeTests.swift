import CoreModels
import Testing
@testable import ReaderEngine

@Suite(.timeLimit(.minutes(1)))
struct TaiyakuBookReaderViewControllerEdgeTests {
    private func snapshot(
        block: Int = 0,
        blockCount: Int = 10,
        page: Int = 0,
        pageCount: Int = 5,
        progress: Double = 0
    ) -> TaiyakuBookSnapshot {
        TaiyakuBookSnapshot(
            bookTitle: "Book",
            activeEditionKey: "en",
            activeEditionLabel: "English",
            companionEditionKey: nil,
            companionEditionLabel: nil,
            selectableEditions: [],
            preferredViewMode: .oneEdition,
            effectiveViewMode: .oneEdition,
            hideInterlinearTranslation: false,
            blockIndex: block,
            blockCount: blockCount,
            chapterTitle: nil,
            pageIndex: page,
            pageCount: pageCount,
            bookProgress: progress,
            isRTL: false,
            isVertical: false,
            isActiveJapanese: false,
            showsFuriganaToggle: false,
            canGoBack: false,
            hasHighlightedSentencePair: false,
            isHighlightMatchModeOn: false
        )
    }

    @Test func theMenuNeverShowsAPageBeforeTheFirstOrABookWithoutPages() {
        let state = snapshot(block: -1, blockCount: -1, page: -1, pageCount: 0)
        #expect(state.pageIndex == 0)
        #expect(state.pageCount == 1)
        #expect(state.blockIndex == 0)
        #expect(state.blockCount == 0)
        #expect(snapshot(page: 3).pageIndex == 3)
    }

    @Test(arguments: [(-0.1, 0.0), (0.4, 0.4), (1.7, 1), (.nan, 0), (.infinity, 0)])
    func theProgressOfABookStaysBetweenItsEnds(measured: Double, shown: Double) {
        #expect(snapshot(progress: measured).bookProgress == shown)
    }

    @Test func aPlaceInABookIsNeverBeforeItsBeginning() {
        #expect(TaiyakuBookAnchor(editionKey: "en", blockIndex: -2, charOffsetInBlock: -5)
            == TaiyakuBookAnchor(editionKey: "en", blockIndex: 0))
        #expect(TaiyakuBookAnchor(editionKey: "en", blockIndex: 2, charOffsetInBlock: 5).charOffsetInBlock == 5)
    }
}
