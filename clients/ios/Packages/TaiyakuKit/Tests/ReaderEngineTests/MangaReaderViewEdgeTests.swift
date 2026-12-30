import CoreModels
import Testing
@testable import ReaderEngine
#if canImport(AppKit)
import AppKit
#endif

@Suite(.timeLimit(.minutes(1)))
struct MangaReaderViewEdgeTests {
    @Test func aDirectionIsPinnedUntilAutomaticIsChosen() {
        var state = MangaReaderDirectionState(choice: DirectionChoice(inherited: .rtl))
        #expect(!state.isPinned)
        // The direction it would have anyway is a choice too.
        state.select(.rtl)
        #expect(state.isPinned)
        state.select(nil)
        #expect(!state.isPinned)
    }

    @Test func eachLayoutHasItsTitleAndItsIcon() {
        let modes: [PageLayoutMode] = [.single, .doubleSpread, .vertical]
        // The app's tests check Compare's, in `MangaCompareSessionTests`.
        #expect(Set(modes + [.compare]) == Set(PageLayoutMode.allCases))
        #expect(modes.map(MangaReaderLayoutMenu.layoutModeTitle) == ["Single", "Spread", "Vertical"])
        #expect(modes.map(MangaReaderLayoutMenu.layoutModeIcon)
            == ["doc", "book.pages", "arrow.up.and.down.text.horizontal"])
    }

    #if canImport(AppKit)
    @Test(arguments: PageLayoutMode.allCases)
    func theIconOfALayoutIsOneTheSystemHas(mode: PageLayoutMode) {
        let icon = MangaReaderLayoutMenu.layoutModeIcon(mode)
        #expect(NSImage(systemSymbolName: icon, accessibilityDescription: nil) != nil)
    }
    #endif
}
