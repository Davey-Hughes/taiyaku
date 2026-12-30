import CoreModels
import Testing
@testable import ReaderEngine

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ServerPositionOfferStateTests {
    @Test func beforeAReaderIsThereToAskNoPositionIsOnScreenAndNothingHasBeenScrolled() {
        let probe = ReaderPositionProbe()
        #expect(!probe.isShowing(ReadingProgress(volumeID: "v", editionKey: "raw", pageIndex: 0, totalPages: 10)))
        #expect(!probe.hasBeenScrolled)
    }

    @Test func theProbePassesOnWhatTheReaderSaysAtThatMomentOfThePositionAskedFor() {
        let probe = ReaderPositionProbe()
        var page = 3
        var isScrolled = false
        probe.check = { $0.pageIndex == page }
        probe.checkScrolled = { isScrolled }
        func isShowing(_ index: Int) -> Bool {
            probe.isShowing(ReadingProgress(volumeID: "v", editionKey: "raw", pageIndex: index, totalPages: 10))
        }
        #expect(isShowing(3) && !isShowing(4))
        #expect(!probe.hasBeenScrolled)
        page = 4
        isScrolled = true
        #expect(!isShowing(3) && isShowing(4))
        #expect(probe.hasBeenScrolled)
    }

    @Test func untilTheScreenHasBeenMeasuredTheOfferGoesBetweenTheBarsAndNotInPlaceOfTheTitle() {
        #expect(ServerPositionOfferRoom().fitsBetweenBars(top: 2000, bottom: 2000))
    }

    @Test func untilTheOfferHasBeenMeasuredItCountsAsOneLineHigh() {
        // 60 and 255 for the bars, 44 for the line, and 8 above and below it.
        #expect(ServerPositionOfferRoom(stageHeight: 375).fitsBetweenBars(top: 60, bottom: 255))
        #expect(!ServerPositionOfferRoom(stageHeight: 374).fitsBetweenBars(top: 60, bottom: 255))
    }
}
