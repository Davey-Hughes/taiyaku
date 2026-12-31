#if canImport(UIKit)
import ArchiveReader
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import ReaderEngine

@MainActor
struct SearchPanelFieldTests {
    @Test("The search box of an EPUB keeps its height when it gets text", arguments: DynamicTypeSize.allCases)
    func epubSearchKeepsItsHeight(textSize: DynamicTypeSize) {
        // A space brings the clear button, and leaves the lines below the box as they were.
        let empty = height(of: epubPanel(query: ""), textSize: textSize)
        let filled = height(of: epubPanel(query: " "), textSize: textSize)
        #expect(filled == empty)
    }

    @Test("The search box of a Taiyaku book keeps its height when it gets text", arguments: DynamicTypeSize.allCases)
    func bookSearchKeepsItsHeight(textSize: DynamicTypeSize) {
        let empty = height(of: bookPanel(query: ""), textSize: textSize)
        let filled = height(of: bookPanel(query: " "), textSize: textSize)
        #expect(filled == empty)
    }

    private func epubPanel(query: String) -> BookSearchPanelView {
        let controller = BookSearchController(archiveURL: URL(fileURLWithPath: "/tmp/book.epub")) { .empty(query: $0) }
        controller.scheduleSearch(query: query, debounceNanoseconds: 0)
        return BookSearchPanelView(
            controller: controller, focusOnAppear: false, focusTrigger: 0, isDocked: true,
            choiceCount: 0, canReturnToStart: false,
            onSelectMatch: { _ in }, onSubmitSearch: {}, onReturnToStart: {}, onClose: {}
        )
    }

    private func bookPanel(query: String) -> TaiyakuBookSearchPanelView {
        let controller = TaiyakuBookSearchController()
        controller.setQuery(query)
        return TaiyakuBookSearchPanelView(
            controller: controller, tocEntries: [], focusOnAppear: false, focusTrigger: 0, isDocked: true,
            choiceCount: 0, canReturnToStart: false,
            onSelectHit: { _ in }, onSubmitSearch: {}, onReturnToStart: {}, onClose: {}
        )
    }

    /// The height a panel needs. `fixedSize` keeps its empty state from filling a height on offer.
    private func height(of panel: some View, textSize: DynamicTypeSize) -> CGFloat {
        UIHostingController(
            rootView: panel.fixedSize(horizontal: false, vertical: true).environment(\.dynamicTypeSize, textSize)
        ).sizeThatFits(in: CGSize(width: 402, height: CGFloat.infinity)).height
    }
}
#endif
