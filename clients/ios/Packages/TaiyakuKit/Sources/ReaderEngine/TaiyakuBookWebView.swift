#if canImport(UIKit)
import UIKit
import WebKit

/// The `/book` reader's web view, which adds the reader's own item to the system's menu over selected text.
class TaiyakuBookWebView: WKWebView {
    static let highlightMatchTitle = "Highlight match"

    /// Asked each time a menu is built, so that the item goes with the view it belongs to.
    var offersHighlightMatch: () -> Bool = { false }
    var onHighlightMatch: () -> Void = {}

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        // The main system builds the menu bar, which has no selection of the page's to act on.
        guard builder.system == .context, offersHighlightMatch() else { return }
        let highlight = UIAction(title: Self.highlightMatchTitle) { [weak self] _ in self?.onHighlightMatch() }
        builder.insertSibling(UIMenu(options: .displayInline, children: [highlight]), afterMenu: .standardEdit)
    }
}
#endif
