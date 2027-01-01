import CoreModels
import Foundation
import TaiyakuAPI

/// What of a page's style depends on its size, its margins or its columns.
///
/// It is set inline on `html` and `body` and is not in the stylesheet: WebKit restyles every element of the book for
/// a stylesheet that is set anew, and for an inline declaration only the element that has it.
struct BookPageGeometry: Equatable, Sendable {
    /// Declarations by property. Only longhands, because WebKit lists an inline shorthand by its longhands, and the
    /// bridge takes out what it finds there and not here.
    let html: [String: String]
    let body: [String: String]
    /// Of every figure: how large its picture may get, as custom properties that the stylesheet reads. On `html` or
    /// `body` every element of the book would inherit them, and WebKit would restyle all of it when they change.
    let figures: [String: String]
}

/// Pure-Swift HTML, CSS, and JS bridge generator for sandboxed `/book` rendering inside `WKWebView`.
///
/// The emitted HTML carries a strict `script-src 'none'` CSP and contains no `<script>` tags; the
/// native host injects `makeBridgeScript()` via `WKUserScript` so book content can never execute code.
public enum TaiyakuBookHTMLGenerator: Sendable {
    public static let scheme = "taiyaku-book"
    public static let messageName = "taiyakuBookEngine"
    public static let styleElementID = "taiyaku-book-style"
    /// Hides the text until the document has loaded, so that WebKit does not lay out a part of the book for each part
    /// that has come. The bridge's `notifyLoaded` takes it out.
    static let loadingStyleElementID = "taiyaku-book-loading"
    public static let contentSecurityPolicy =
        "default-src 'none'; img-src taiyaku-book: data:; style-src 'unsafe-inline'; script-src 'none'; font-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none';"

    private static let pathSegmentAllowed: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "%/?#[]@!$&'()*+,;=\"<>\\")
        return allowed
    }()

    private struct NormalizedMark {
        enum Kind {
            case italic
            case bold
            case sup
            case sub
            case ruby(reading: String)
            case link(target: TaiyakuBookLinkTarget)
        }

        let start: Int
        let end: Int
        let kind: Kind
    }

    private struct NormalizedImage {
        let offset: Int
        let image: Int
        let alt: String
        let link: TaiyakuBookLinkTarget?
    }

    private struct NormalizedExcerpt {
        let text: String
        let marks: [TaiyakuBookMark]
    }

    private struct TextRun {
        let start: Int
        let end: Int
        let marks: [NormalizedMark]
        let rubyReading: String?
        let images: [NormalizedImage]
    }

    private struct BlockPiece {
        let sentenceIndex: Int?
        let runs: [TextRun]
    }

    /// Renders a complete self-contained HTML document for the given `/book` view mode.
    public static func renderDocument(
        book: TaiyakuBookDocument,
        mode: BookEditionViewMode,
        activeEditionKey: String,
        companionEditionKey: String?,
        preferences: BookReaderPreferences,
        viewport: BookViewportMetrics,
        isVertical: Bool,
        schemeHost: String,
        hideInterlinearTranslation: Bool,
        reduceMotion: Bool
    ) -> String {
        let effectiveVertical = (mode == .oneEdition) && isVertical
        let css = makeStyleCSS(
            mode: mode,
            preferences: preferences,
            viewport: viewport,
            isVertical: effectiveVertical,
            hideInterlinearTranslation: hideInterlinearTranslation,
            reduceMotion: reduceMotion
        )
        let geometry = makePageGeometry(
            mode: mode,
            preferences: preferences,
            viewport: viewport,
            isVertical: effectiveVertical
        )
        let figureStyle = styleAttribute(geometry.figures)
        let activeEdition = book.editions[activeEditionKey]
        let companionEdition = companionEditionKey.flatMap { book.editions[$0] }
        let bodyHTML: String

        switch mode {
        case .oneEdition:
            if let activeEdition {
                bodyHTML = renderSingleEditionBody(
                    edition: activeEdition,
                    editionKey: activeEditionKey,
                    schemeHost: schemeHost,
                    isVertical: effectiveVertical,
                    isPaged: preferences.layoutMode == .paged,
                    figureStyle: figureStyle,
                    interlinearProvider: nil
                )
            } else {
                bodyHTML = ""
            }
        case .compare:
            if let activeEdition, let companionKey = companionEditionKey, let companionEdition {
                bodyHTML = renderCompareBody(
                    book: book,
                    activeEditionKey: activeEditionKey,
                    activeEdition: activeEdition,
                    companionEditionKey: companionKey,
                    companionEdition: companionEdition,
                    schemeHost: schemeHost,
                    figureStyle: figureStyle
                )
            } else if let activeEdition {
                bodyHTML = renderSingleEditionBody(
                    edition: activeEdition,
                    editionKey: activeEditionKey,
                    schemeHost: schemeHost,
                    isVertical: false,
                    isPaged: preferences.layoutMode == .paged,
                    figureStyle: figureStyle,
                    interlinearProvider: nil
                )
            } else {
                bodyHTML = ""
            }
        case .interlinear:
            if let activeEdition, let companionKey = companionEditionKey, let companionEdition {
                let map = TaiyakuBookEngine.sentenceMap(in: book, from: activeEditionKey, to: companionKey)
                let excerpts = sentenceExcerpts(in: companionEdition)
                let companionLangAttr = languageAttribute(companionEdition.language)
                let hiddenAttr = hideInterlinearTranslation ? " data-hidden=\"1\"" : ""
                bodyHTML = renderSingleEditionBody(
                    edition: activeEdition,
                    editionKey: activeEditionKey,
                    schemeHost: schemeHost,
                    isVertical: false,
                    isPaged: preferences.layoutMode == .paged,
                    figureStyle: figureStyle,
                    interlinearProvider: { sentenceIndex in
                        guard let range = TaiyakuBookEngine.interlinearTranslationRange(
                            map: map,
                            sentenceIndex: sentenceIndex
                        ) else {
                            return nil
                        }
                        let lower = max(0, min(range.lowerBound, excerpts.count))
                        let upper = max(lower, min(range.upperBound, excerpts.count))
                        guard lower < upper else { return nil }
                        let renderedExcerpts = excerpts[lower..<upper].map { excerpt in
                            renderExcerptHTML(
                                excerpt,
                                editionKey: companionKey,
                                schemeHost: schemeHost,
                                isVertical: false
                            )
                        }.joined(separator: " ")
                        return "<span class=\"taiyaku-interlinear\" data-aside=\"1\" data-interlinear=\"\(sentenceIndex)\"\(hiddenAttr)\(companionLangAttr)>\(renderedExcerpts)</span>"
                    }
                )
            } else if let activeEdition {
                bodyHTML = renderSingleEditionBody(
                    edition: activeEdition,
                    editionKey: activeEditionKey,
                    schemeHost: schemeHost,
                    isVertical: false,
                    isPaged: preferences.layoutMode == .paged,
                    figureStyle: figureStyle,
                    interlinearProvider: nil
                )
            } else {
                bodyHTML = ""
            }
        }

        let rootLangAttr = languageAttribute(activeEdition?.language)
        var bodyAttributes = "data-mode=\"\(escapeHTML(mode.rawValue))\""
        if effectiveVertical {
            bodyAttributes += " data-vertical=\"1\""
        }
        if preferences.layoutMode == .paged {
            bodyAttributes += " data-paged=\"1\""
        }
        if mode == .interlinear && hideInterlinearTranslation {
            bodyAttributes += " data-hide-interlinear=\"1\""
        }
        bodyAttributes += styleAttribute(geometry.body)

        // No line break inside the style element: the bridge compares its text with the stylesheet it is given.
        return """
        <!DOCTYPE html>
        <html\(rootLangAttr)\(styleAttribute(geometry.html))>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
        <meta http-equiv="Content-Security-Policy" content="\(escapeHTML(contentSecurityPolicy))">
        <title>\(escapeHTML(book.title))</title>
        <style id="\(styleElementID)">\(css)</style>
        <style id="\(loadingStyleElementID)">body{display:none !important}</style>
        </head>
        <body \(bodyAttributes)>
        \(bodyHTML)
        </body>
        </html>
        """
    }

    /// Generates the stylesheet matching `BookTheme`, `BookFontFamily`, `BookTextAlignment`, paged/scroll
    /// layout, compare grid/stacked layout, interlinear bar, sentence highlight, search match, and upright number
    /// styling. The page's size and margins, and the limits they set to pictures, are in `makePageGeometry`.
    public static func makeStyleCSS(
        mode: BookEditionViewMode,
        preferences: BookReaderPreferences,
        viewport: BookViewportMetrics,
        isVertical: Bool,
        hideInterlinearTranslation: Bool,
        reduceMotion: Bool
    ) -> String {
        let theme = preferences.theme
        let effectiveVertical = (mode == .oneEdition) && isVertical
        let safeFontSize = finiteClamp(preferences.fontSize, range: BookReaderPreferences.fontSizeRange, fallback: 18.0)
        let safeLineSpacing = finiteClamp(preferences.lineSpacing, range: BookReaderPreferences.lineSpacingRange, fallback: 1.5)
        let fontSizeStr = format1(safeFontSize)
        let lineSpacingStr = format2(safeLineSpacing)
        let maxMediaInlineLimit = effectiveVertical ? "var(--figure-max-inline)" : "100%"

        let layoutCSS = makeLayoutCSS(layoutMode: preferences.layoutMode, isVertical: effectiveVertical)

        let fontCSS: String
        if let stack = preferences.fontFamily.cssFontFamily {
            fontCSS = """
            html, body {
              font-family: \(stack);
            }
            """
        } else {
            fontCSS = """
            html, body {
              font-family: ui-serif, Georgia, serif;
            }
            """
        }

        let alignmentCSS: String
        switch preferences.textAlignment {
        case .publisher:
            alignmentCSS = ""
        case .leading:
            alignmentCSS = """
            p, li, dd, blockquote {
              text-align: start;
              -webkit-hyphens: manual;
              hyphens: manual;
            }
            """
        case .justified:
            alignmentCSS = """
            p, li, dd, blockquote {
              text-align: justify;
              -webkit-hyphens: auto;
              hyphens: auto;
            }
            """
        }

        let searchHighlightBG = theme.isDark
            ? "rgba(232, 168, 72, 0.38)"
            : "rgba(255, 204, 64, 0.45)"
        let searchHighlightFG = theme.isDark ? "#FFFFFF" : "#1A1A1A"
        let darkMediaRule = theme.isDark ? "img { filter: brightness(0.92); }" : ""
        let furiganaHideCSS = preferences.showFurigana
            ? ""
            : "\nruby rt, ruby rp { display: none !important; }"
        let transitionValue = reduceMotion ? "none" : "background-color 300ms ease-out"

        let compareCSS: String
        if mode != .compare {
            compareCSS = ""
        } else if TaiyakuBookPolicy.usesSideBySideColumns(mode: mode, viewportWidth: viewport.width) {
            compareCSS = """
            .taiyaku-row {
              display: grid;
              grid-template-columns: minmax(0, 1fr) minmax(0, 1fr);
              gap: 24px;
              margin-block: 0 0.9em;
            }
            .taiyaku-cell {
              min-width: 0;
            }
            .taiyaku-cell > * {
              margin: 0 0 0.9em;
            }
            .taiyaku-row:not([data-pinned]) > .taiyaku-cell:not(:empty)::before {
              content: "";
              display: flow-root;
              break-after: avoid;
            }
            .taiyaku-row[data-pinned] > .taiyaku-cell:first-child {
              border-inline-start: 2px solid currentColor;
              padding-inline-start: 0.6em;
            }
            """
        } else {
            compareCSS = """
            .taiyaku-row {
              display: block;
              margin-block: 0 0.9em;
            }
            .taiyaku-cell {
              display: flow-root;
            }
            .taiyaku-cell > * {
              margin: 0 0 0.9em;
            }
            .taiyaku-cell:not(:first-child):not(:empty) {
              padding-inline-start: 0.8em;
              border-inline-start: 2px solid currentColor;
              font-size: 0.9em;
              color: color-mix(in srgb, currentColor 80%, transparent);
            }
            .taiyaku-cell:not(:first-child) img {
              opacity: 0.8;
            }
            """
        }

        let figurePageCSS: String
        if mode != .compare && preferences.layoutMode == .paged {
            let ratioCap = effectiveVertical
                ? "calc(var(--figure-max-block) / var(--figure-ratio))"
                : "calc(var(--figure-max-block) * var(--figure-ratio))"
            figurePageCSS = """
            .taiyaku-figure[data-page-image="1"] {
              display: flex;
              align-items: center;
              justify-content: center;
              block-size: var(--figure-max-block);
              margin-block: 0;
              break-inside: avoid;
              -webkit-column-break-inside: avoid;
            }
            .taiyaku-figure[data-page-image="1"] > a[data-link] {
              display: flex;
              align-items: center;
              justify-content: center;
              inline-size: 100%;
              block-size: 100%;
            }
            .taiyaku-figure[data-page-image="1"] img {
              max-inline-size: 100%;
              max-block-size: 100%;
              width: auto;
              height: auto;
              object-fit: contain;
            }
            .taiyaku-figure img[width][height] {
              aspect-ratio: var(--figure-ratio);
              max-inline-size: min(100%, \(ratioCap));
            }
            """
        } else {
            figurePageCSS = ""
        }

        let interlinearCSS: String
        if mode == .interlinear {
            interlinearCSS = """
            .taiyaku-interlinear {
              display: block;
              margin: 0.15em 0 0.4em;
              font-size: 0.85em;
              font-weight: normal;
              line-height: \(lineSpacingStr);
              text-align: start;
              text-indent: 0;
              color: color-mix(in srgb, currentColor 65%, transparent);
              -webkit-user-select: none;
              user-select: none;
            }
            .taiyaku-interlinear[data-hidden="1"] {
              color: transparent;
              background: color-mix(in srgb, \(theme.textHex) 7.8%, transparent);
              border-radius: 2px;
              cursor: pointer;
            }
            .taiyaku-interlinear img {
              opacity: 0.65;
            }
            .taiyaku-interlinear[data-hidden="1"] img {
              opacity: 0;
            }
            """
        } else {
            interlinearCSS = ""
        }

        return """
        \(layoutCSS)
        html, body {
          background-color: \(theme.backgroundHex);
          color: \(theme.textHex);
          font-size: \(fontSizeStr)px;
          line-height: \(lineSpacingStr);
          -webkit-font-smoothing: antialiased;
        }
        \(fontCSS)
        \(alignmentCSS)
        p, h2 {
          margin-block: 0 0.9em;
          line-height: \(lineSpacingStr);
          transition: \(transitionValue);
        }
        h2 {
          font-size: 1.35em;
          line-height: 1.3;
          margin-block-start: 1.6em;
          break-after: avoid;
          -webkit-column-break-after: avoid;
        }
        [data-sentence] {
          transition: \(transitionValue);
        }
        [data-lit="1"] {
          background-color: color-mix(in srgb, currentColor 14%, transparent);
          border-radius: 2px;
        }
        a[data-link] {
          color: \(theme.linkHex);
          text-decoration: underline;
          text-decoration-color: color-mix(in srgb, currentColor 50%, transparent);
        }
        a[data-link-note]:not(:has(sup)) {
          vertical-align: super;
          font-size: 0.75em;
          line-height: 0;
        }
        ruby rt {
          line-height: 1.0;
          -webkit-user-select: none;
          user-select: none;
        }\(furiganaHideCSS)
        .\(BookThemeCSSGenerator.uprightClassName) {
          text-combine-upright: all;
          -webkit-text-combine: horizontal;
        }
        .taiyaku-line-num {
          float: inline-start;
          display: flex;
          justify-content: flex-end;
          inline-size: 0;
          margin-inline: -0.8em 0.8em;
          white-space: nowrap;
          font-size: 0.7em;
          line-height: inherit;
          color: color-mix(in srgb, currentColor 55%, transparent);
          -webkit-user-select: none;
          user-select: none;
        }
        .taiyaku-inline-image {
          max-inline-size: 100%;
          vertical-align: middle;
        }
        .taiyaku-figure {
          margin-block: 0.9em;
          margin-inline: 0;
          break-inside: avoid;
          -webkit-column-break-inside: avoid;
        }
        .taiyaku-figure img {
          display: block;
          max-inline-size: \(maxMediaInlineLimit);
          max-block-size: var(--figure-max-block);
          width: auto;
          height: auto;
          margin-inline: auto;
          object-fit: contain;
        }
        \(figurePageCSS)
        \(compareCSS)
        \(interlinearCSS)
        mark.\(BookThemeCSSGenerator.searchHitClassName) {
          background-color: \(searchHighlightBG);
          color: \(searchHighlightFG);
          border-radius: 2px;
          padding: 0;
        }
        ::selection {
          background-color: \(theme.linkHex)38;
        }
        \(darkMediaRule)
        """
    }

    /// Lightweight JS bridge injected via `WKUserScript` (never embedded in the HTML document).
    public static func makeBridgeScript() -> String {
        """
        (function() {
          if (Object.prototype.hasOwnProperty.call(window, '__taiyakuBookBridge')) { return; }

          var state = {
            viewportWidth: window.innerWidth || 390,
            viewportHeight: window.innerHeight || 844,
            isPaged: false,
            isVertical: false,
            mode: 'oneEdition'
          };
          // The place the reader last went to, by a turn, a scroll or a jump. The book is laid out around it: a page
          // begins with other text at each size, so a place read from the page of the last layout would lie a
          // little nearer to the book's start each time. So would one read from a scrolling book, which shows a
          // little of the text before its place.
          var savedAnchor = null;
          // The text that the last `putFirst` kept on the page, and where it left the page and the text. A turn, a
          // scroll, a jump and a change of style end it.
          var heldText = null;
          var revealed = {};

          function post(type, payload) {
            try {
              var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(messageName);
              if (handler && typeof handler.postMessage === 'function') {
                handler.postMessage(Object.assign({ type: type }, payload || {}));
              }
            } catch (_) {}
          }

          function getViewportWidth() {
            return Math.max(1, state.viewportWidth || window.innerWidth || 1);
          }

          function getViewportHeight() {
            return Math.max(1, state.viewportHeight || window.innerHeight || 1);
          }

          function getScrollX() {
            return window.scrollX || (document.documentElement && document.documentElement.scrollLeft) || 0;
          }

          function getScrollY() {
            return window.scrollY || (document.documentElement && document.documentElement.scrollTop) || 0;
          }

          function getDocScrollWidth(w) {
            var rootSW = document.documentElement ? (document.documentElement.scrollWidth || 0) : 0;
            var bodySW = document.body ? (document.body.scrollWidth || 0) : 0;
            return Math.max(rootSW, bodySW, w);
          }

          function getDocScrollHeight() {
            var rootSH = document.documentElement ? (document.documentElement.scrollHeight || 0) : 0;
            var bodySH = document.body ? (document.body.scrollHeight || 0) : 0;
            return Math.max(rootSH, bodySH);
          }

          function makeAxis() {
            var w = getViewportWidth();
            var h = getViewportHeight();
            var isPaged = !!state.isPaged;
            var isVertical = !!state.isVertical;
            var isRTLAxis = isVertical;
            // Where a vertical book begins. The web page has the view's new width before the pages do.
            var rightEdge = window.innerWidth || w;
            return {
              w: w,
              h: h,
              isPaged: isPaged,
              isVertical: isVertical,
              isRTLAxis: isRTLAxis,
              extent: (isPaged || isVertical) ? w : h,
              readingOffset: function() {
                if (isRTLAxis) { return Math.max(0, -getScrollX()); }
                return isPaged ? Math.max(0, getScrollX()) : Math.max(0, getScrollY());
              },
              maxScroll: function() {
                if (isPaged) {
                  var pages = Math.max(1, Math.ceil((getDocScrollWidth(w) - 2) / w));
                  return Math.max(0, (pages - 1) * w);
                }
                return isVertical
                  ? Math.max(0, getDocScrollWidth(w) - w)
                  : Math.max(0, getDocScrollHeight() - h);
              },
              scrollToOffset: function(offset) {
                var val = Math.max(0, Number(offset) || 0);
                if (isRTLAxis) {
                  if (!isPaged) {
                    val = Math.min(Math.max(0, getDocScrollWidth(w) - w), val);
                  }
                  window.scrollTo(val === 0 ? 0 : -val, 0);
                } else if (isPaged) {
                  window.scrollTo(val, 0);
                } else {
                  window.scrollTo(0, val);
                }
              },
              elementStart: function(rect) {
                if (isRTLAxis) { return rightEdge - rect.right - getScrollX(); }
                return isPaged ? (rect.left + getScrollX()) : (rect.top + getScrollY());
              },
              elementEnd: function(rect) {
                if (isRTLAxis) { return rightEdge - rect.left - getScrollX(); }
                return isPaged ? (rect.right + getScrollX()) : (rect.bottom + getScrollY());
              },
              pageAt: function(start) {
                return Math.max(0, Math.floor((start + 4) / w));
              }
            };
          }

          function removeById(id) {
            var el = document.getElementById(id);
            if (el && el.parentNode) { el.parentNode.removeChild(el); }
          }

          // WebKit cuts off what the last column holds past the 1,048,576th point of the book's columns, laid one below
          // the other: a block there has a box that is too short or has no size at all. A column after it gives the box
          // back. A last block without a height does not tell, and counts as cut, and so does a book without any block.
          function lastBoxIsCut() {
            var last = document.body.lastElementChild;
            if (!last || !last.offsetHeight) { return true; }
            var rects = last.getClientRects();
            var height = 0;
            for (var i = 0; i < rects.length; i++) { height += rects[i].height; }
            // `offsetHeight` is rounded to a whole number, so a whole box can be up to half a point shorter.
            return height < last.offsetHeight - 0.5;
          }

          function syncPagedWidth() {
            var body = document.body;
            var root = document.documentElement;
            if (!body || !root) { return 1; }
            removeById('taiyaku-book-col-pad');
            removeById('taiyaku-book-rtl-end');
            removeById('taiyaku-book-ltr-end');
            var ax = makeAxis();
            if (!ax.isPaged) { return 1; }
            var sw = getDocScrollWidth(ax.w);
            var pages = Math.max(1, Math.ceil((sw - 2) / ax.w));
            if (ax.isRTLAxis && pages > 1) {
              var sentinel = document.createElement('div');
              sentinel.setAttribute('id', 'taiyaku-book-rtl-end');
              sentinel.setAttribute('aria-hidden', 'true');
              sentinel.style.cssText = 'position:absolute;top:0;left:' + (-(pages - 1) * ax.w) + 'px;width:1px;height:1px;pointer-events:none;visibility:hidden;';
              root.appendChild(sentinel);
            } else if (!ax.isRTLAxis && (pages * ax.w) - sw > ax.w * 0.25 && lastBoxIsCut()) {
              // Not without need: WebKit lays the whole book out again for it. And only into an empty column of the
              // last page: where the text fills all of them, it would add a blank page. A box that is cut off there
              // stays so, and `rectOfBlock` goes by the text of a block that has lost its box (O1060).
              var pad = document.createElement('div');
              pad.setAttribute('id', 'taiyaku-book-col-pad');
              pad.setAttribute('aria-hidden', 'true');
              pad.style.cssText = 'break-before:column;-webkit-column-break-before:always;width:1px;height:1px;margin:0;padding:0;visibility:hidden;pointer-events:none;';
              body.appendChild(pad);
            }
            if (!ax.isRTLAxis) {
              // A paging scroll view rests its last page at the end of the content, so the content
              // has to end a whole number of pages wide. Measured after the pad, which widens it.
              var swNow = getDocScrollWidth(ax.w);
              var pagesNow = Math.max(1, Math.ceil((swNow - 2) / ax.w));
              if ((pagesNow * ax.w) - swNow > 0.5) {
                var end = document.createElement('div');
                end.setAttribute('id', 'taiyaku-book-ltr-end');
                end.setAttribute('aria-hidden', 'true');
                end.style.cssText = 'position:absolute;top:0;left:' + ((pagesNow * ax.w) - 1) + 'px;width:1px;height:1px;pointer-events:none;visibility:hidden;';
                root.appendChild(end);
              }
            }
            return pages;
          }

          function computeMetrics(position) {
            var ax = makeAxis();
            if (!ax.isPaged) {
              var maxScroll = ax.maxScroll();
              // A scroll view that has moved on says where: the web page learns of it later.
              var cur = typeof position === 'number' ? position : ax.readingOffset();
              var progress = maxScroll > 0 ? Math.min(1, Math.max(0, cur / maxScroll)) : 0;
              return { pageCount: 1, currentPage: 0, progress: progress, maxScroll: maxScroll, isRTL: ax.isRTLAxis };
            }
            var sw = getDocScrollWidth(ax.w);
            var pages = Math.max(1, Math.ceil((sw - 2) / ax.w));
            var page = Math.min(pages - 1, Math.max(0, Math.round(ax.readingOffset() / ax.w)));
            return {
              pageCount: pages,
              currentPage: page,
              progress: pages > 1 ? page / (pages - 1) : 0,
              maxScroll: (pages - 1) * ax.w,
              isRTL: ax.isRTLAxis
            };
          }

          function shouldSkipNode(node, root) {
            var p = node.parentNode;
            while (p && p !== root && p !== document.body) {
              if (p.nodeType === 1) {
                var tag = (p.tagName || '').toLowerCase();
                if (tag === 'rt' || tag === 'rp') { return true; }
                if (p.hasAttribute && p.hasAttribute('data-aside')) { return true; }
                var cls = (p.getAttribute && p.getAttribute('class')) || '';
                if (cls.split(/\\s+/).indexOf('taiyaku-line-num') !== -1) { return true; }
              }
              p = p.parentNode;
            }
            return false;
          }

          // A block's box, or the rectangle of its text where WebKit gives the box as 0 by 0, as it does for blocks on
          // the last page of a very long book. By its size the box would pass for that of a hidden block, which has no
          // text on screen either. Its left edge is still on the right page.
          function rectOfBlock(block) {
            var rect = block.getBoundingClientRect();
            if (rect.width !== 0 || rect.height !== 0 || typeof Range === 'undefined') { return rect; }
            var text = new Range();
            text.selectNodeContents(block);
            return text.getBoundingClientRect();
          }

          // The first block that ends after `from`, or else the last of all: a book can end in pages without text of
          // the edition, and its first block would send the reader back to the start.
          function firstBlockOnScreen(from, ax) {
            var blocks = state.mode === 'compare'
              ? document.querySelectorAll('[data-column="active"] p[data-block], [data-column="active"] h2[data-block]')
              : [];
            if (!blocks || blocks.length === 0) {
              blocks = document.querySelectorAll('p[data-block], h2[data-block]');
            }
            var last = null;
            for (var i = 0; i < blocks.length; i++) {
              var rect = rectOfBlock(blocks[i]);
              if (rect.width === 0 && rect.height === 0) { continue; }
              last = blocks[i];
              if (ax.elementEnd(rect) > from + 1) { break; }
            }
            return last;
          }

          // The first text that begins at or after `from`, of whichever edition. In stacked rows the page can
          // begin with the companion's text, which `firstBlockOnScreen` passes over.
          function firstTextOnScreen(from, ax) {
            var blocks = document.querySelectorAll('p[data-block], h2[data-block]');
            for (var i = 0; i < blocks.length; i++) {
              var rect = rectOfBlock(blocks[i]);
              if ((rect.width === 0 && rect.height === 0) || ax.elementEnd(rect) <= from + 1) { continue; }
              var charOffset = findCharOffsetInBlock(blocks[i], from, ax).charOffset;
              // Offset 0 is also the answer for a block of which only a cut line is left on screen.
              if (charOffset > 0 || ax.elementStart(rect) >= from - 1) {
                return { block: blocks[i], charOffset: charOffset };
              }
            }
            return null;
          }

          function findCharOffsetInBlock(block, from, ax) {
            var textRoot = block.querySelector ? (block.querySelector('[data-text]') || block) : block;
            if (!document.createTreeWalker || typeof Range === 'undefined') {
              return { charOffset: 0, sentenceIndex: null };
            }
            var walker = document.createTreeWalker(textRoot, NodeFilter.SHOW_TEXT);
            var offset = 0;
            var node;
            while ((node = walker.nextNode())) {
              if (shouldSkipNode(node, textRoot)) { continue; }
              var value = node.nodeValue || '';
              for (var i = 0; i < value.length; i++) {
                var r = new Range();
                r.setStart(node, i);
                r.setEnd(node, i + 1);
                var rects = r.getClientRects();
                if (rects.length > 0 && ax.elementStart(rects[0]) >= from - 1) {
                  var sentEl = node.parentNode && node.parentNode.closest ? node.parentNode.closest('[data-sentence]') : null;
                  var sentIdx = sentEl ? parseInt(sentEl.getAttribute('data-sentence'), 10) : NaN;
                  return {
                    charOffset: offset + i,
                    sentenceIndex: isNaN(sentIdx) ? null : sentIdx
                  };
                }
              }
              offset += value.length;
            }
            return { charOffset: 0, sentenceIndex: null };
          }

          function findBlockElement(blockIndex, editionKey) {
            if (editionKey) {
              var escaped = cssEscapeValue(editionKey);
              var scoped = document.querySelectorAll(
                'p[data-edition="' + escaped + '"][data-block="' + blockIndex + '"], h2[data-edition="' + escaped + '"][data-block="' + blockIndex + '"]'
              );
              if (scoped && scoped.length > 0) { return scoped[0]; }
            }
            var activeScoped = document.querySelectorAll(
              '[data-column="active"] p[data-block="' + blockIndex + '"], [data-column="active"] h2[data-block="' + blockIndex + '"]'
            );
            if (activeScoped && activeScoped.length > 0) { return activeScoped[0]; }
            var els = document.querySelectorAll('p[data-block="' + blockIndex + '"], h2[data-block="' + blockIndex + '"]');
            return els && els.length > 0 ? els[0] : null;
          }

          function cssEscapeValue(value) {
            return String(value || '').replace(/\\\\/g, '\\\\\\\\').replace(/"/g, '\\\\"');
          }

          function rangeRectForOffset(block, charOffset) {
            if (!document.createTreeWalker || typeof Range === 'undefined') { return null; }
            var textRoot = block.querySelector ? (block.querySelector('[data-text]') || block) : block;
            var walker = document.createTreeWalker(textRoot, NodeFilter.SHOW_TEXT);
            var remaining = Math.max(0, Number(charOffset) || 0);
            var node;
            while ((node = walker.nextNode())) {
              if (shouldSkipNode(node, textRoot)) { continue; }
              var len = (node.nodeValue || '').length;
              if (remaining < len) {
                var r = new Range();
                r.setStart(node, remaining);
                r.setEnd(node, Math.min(len, remaining + 1));
                var rects = r.getClientRects();
                if (rects.length > 0) { return rects[0]; }
              }
              remaining -= len;
            }
            return null;
          }

          function startOfText(block, charOffset, ax) {
            var rect = (typeof charOffset === 'number' && charOffset > 0)
              ? (rangeRectForOffset(block, charOffset) || block.getBoundingClientRect())
              : block.getBoundingClientRect();
            return ax.elementStart(rect);
          }

          function unwrapSearchHits() {
            var hits = document.querySelectorAll('mark.\(BookThemeCSSGenerator.searchHitClassName)');
            var parents = [];
            for (var i = 0; i < hits.length; i++) {
              var el = hits[i];
              var parent = el.parentNode;
              if (!parent) { continue; }
              if (parents.indexOf(parent) === -1) { parents.push(parent); }
              while (el.firstChild) { parent.insertBefore(el.firstChild, el); }
              parent.removeChild(el);
            }
            for (var j = 0; j < parents.length; j++) {
              if (parents[j].normalize) { parents[j].normalize(); }
            }
          }

          function prepare(options) {
            if (options) {
              if (typeof options.viewportWidth === 'number' && isFinite(options.viewportWidth) && options.viewportWidth > 0) {
                state.viewportWidth = options.viewportWidth;
              }
              if (typeof options.viewportHeight === 'number' && isFinite(options.viewportHeight) && options.viewportHeight > 0) {
                state.viewportHeight = options.viewportHeight;
              }
              if (typeof options.isPaged === 'boolean') { state.isPaged = options.isPaged; }
              if (typeof options.isVertical === 'boolean') { state.isVertical = options.isVertical; }
              if (typeof options.mode === 'string') { state.mode = options.mode; }
            }
            syncPagedWidth();
            var metrics = computeMetrics();
            post('ready', metrics);
            return metrics;
          }

          function computeAnchor(position) {
            var ax = makeAxis();
            var metrics = computeMetrics(position);
            var from = typeof position === 'number'
              ? (ax.isPaged ? position * ax.w : position)
              : (ax.isPaged ? metrics.currentPage * ax.w : ax.readingOffset());
            var block = firstBlockOnScreen(from, ax);
            if (!block) {
              return Object.assign({ editionKey: null, blockIndex: 0, charOffsetInBlock: 0, sentenceIndex: null }, metrics);
            }
            var idx = parseInt(block.getAttribute('data-block'), 10);
            var pos = findCharOffsetInBlock(block, from, ax);
            return Object.assign({
              editionKey: block.getAttribute('data-edition') || null,
              blockIndex: isNaN(idx) ? 0 : idx,
              charOffsetInBlock: pos.charOffset,
              sentenceIndex: pos.sentenceIndex
            }, metrics);
          }

          function scrollToBlock(blockIndex, charOffset, options) {
            var editionKey = options && options.editionKey ? options.editionKey : null;
            var block = findBlockElement(blockIndex, editionKey);
            if (!block) { return computeMetrics(); }
            var ax = makeAxis();
            var metrics = computeMetrics();
            var start = startOfText(block, charOffset, ax);
            if (ax.isPaged) {
              var page = Math.min(metrics.pageCount - 1, ax.pageAt(start));
              ax.scrollToOffset(page * ax.w);
            } else {
              ax.scrollToOffset(Math.max(0, start - 24));
            }
            return computeMetrics();
          }

          // The picture that an edition begins with: where it starts, and the offset that shows it. Null when its first
          // text comes first. No text says where such a page is.
          function leadingPicture(editionKey, ax) {
            var text = findBlockElement(0, editionKey);
            if (!text) { return null; }
            var picture = (text.closest('.taiyaku-cell') || document).querySelector('.taiyaku-figure');
            var isBefore = function(other) {
              return !!picture && (picture.compareDocumentPosition(other) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0;
            };
            if (!isBefore(text)) { return null; }
            var start = ax.elementStart(picture.getBoundingClientRect());
            var row = picture.closest('.taiyaku-row');
            if (ax.isPaged) { return { start: start, offset: ax.pageAt(start) * ax.w, row: row }; }
            // At the very top, pictures that take their size late push nothing down. In compared editions the other
            // one's text can come first.
            var isAtTheTop = isBefore(document.querySelector('p[data-block], h2[data-block]'));
            return { start: start, offset: isAtTheTop ? 0 : Math.max(0, start - 24), row: row };
          }

          // The same, if the page that begins at `from` shows where the picture starts.
          function leadingPictureOnPage(editionKey, from, ax) {
            var picture = leadingPicture(editionKey, ax);
            return picture && picture.start >= from - 1 && picture.start < from + ax.extent - 1 ? picture : null;
          }

          // The place to keep of a page that shows where an edition's leading picture starts. A text of the other
          // edition is first on the page only when it stands above the picture, and then the page is kept by it. The
          // picture is saved with its own edition, because each can have one.
          function placeOfLeadingPicture(editionKey, from, ax) {
            var text = placeOfOtherText(from, ax);
            return text && text.editionKey !== editionKey
              ? text
              : { blockIndex: 0, charOffsetInBlock: 0, editionKey: editionKey, isBookStart: true };
          }

          // Reads the place of a page that the reader has turned to, of an offset that they have scrolled to, or of
          // what is on screen after a jump, and keeps it. `computeAnchor` only reads.
          function savePlace(position) {
            var ax = makeAxis();
            var from = typeof position !== 'number' ? startOfPage(ax) : ax.isPaged ? position * ax.w : position;
            var anchor = computeAnchor(position);
            var hasItsText = isOnPage(anchor, from, ax);
            var place = hasItsText ? anchor : placeOfOtherText(from, ax) || Object.assign({
              isBookEnd: ax.isPaged && from >= ax.maxScroll() - 1
            }, anchor);
            var isBookStart = !!leadingPictureOnPage(anchor.editionKey, from, ax);
            savedAnchor = isBookStart ? placeOfLeadingPicture(anchor.editionKey, from, ax) : place;
            heldText = null;
            return Object.assign({}, anchor, { isBookStart: isBookStart, isOnPage: hasItsText });
          }

          // The first whole text on the page that begins at `from`, for a page without text of the active edition. It
          // keeps the page through a change of style. A page of pictures alone has none.
          function placeOfOtherText(from, ax) {
            var text = firstTextOnScreen(from, ax);
            if (!text || startOfText(text.block, text.charOffset, ax) >= from + ax.extent - 1) { return null; }
            return {
              blockIndex: parseInt(text.block.getAttribute('data-block'), 10),
              charOffsetInBlock: text.charOffset,
              editionKey: text.block.getAttribute('data-edition')
            };
          }

          // Whether an answer of `computeAnchor` is on the page that begins at `from`. Where that has no text of the
          // edition, the answer is a text pages away.
          function isOnPage(anchor, from, ax) {
            var block = anchor.editionKey ? findBlockElement(anchor.blockIndex, anchor.editionKey) : null;
            var rect = block ? block.getBoundingClientRect() : null;
            // Offset 0 is also the answer for a block that ends before the page, or of which only a cut line is left.
            return !!rect && ax.elementStart(rect) < from + ax.extent - 1
              && (anchor.charOffsetInBlock > 0 || ax.elementStart(rect) >= from - 1);
          }

          function goToBlock(blockIndex, charOffset, options) {
            savedAnchor = {
              blockIndex: blockIndex,
              charOffsetInBlock: charOffset,
              editionKey: options && options.editionKey ? options.editionKey : null,
              isBookStart: !!(options && options.isBookStart)
            };
            // The place can be on this very page, and the held text far from it.
            if (!options || !options.keepsText) { heldText = null; }
            return goToSavedAnchor();
          }

          function goToSavedAnchor() {
            var ax = makeAxis();
            var picture = savedAnchor.isBookStart ? leadingPicture(savedAnchor.editionKey, ax) : null;
            // No text says where the page is that ends a book with a picture.
            if (picture || savedAnchor.isBookEnd) {
              ax.scrollToOffset(picture ? picture.offset : ax.maxScroll());
              return computeMetrics();
            }
            return scrollToBlock(
              savedAnchor.blockIndex,
              savedAnchor.charOffsetInBlock,
              savedAnchor.editionKey ? { editionKey: savedAnchor.editionKey } : null
            );
          }

          function startOfPage(ax) {
            return ax.isPaged ? computeMetrics().currentPage * ax.w : ax.readingOffset();
          }

          // Where the two cells of the first row on the page stand, in the viewport, or null when the rows are
          // stacked.
          function sidesOnScreen() {
            var ax = makeAxis();
            var from = startOfPage(ax);
            var rows = document.querySelectorAll('.taiyaku-row');
            for (var i = 0; i < rows.length; i++) {
              var cells = rows[i].children;
              if (cells.length !== 2 || ax.elementEnd(rows[i].getBoundingClientRect()) <= from + 1) { continue; }
              var sides = [];
              for (var j = 0; j < 2; j++) {
                var rect = cells[j].getBoundingClientRect();
                // A row that runs over several pages has one rectangle around all of them, which begins a whole
                // number of pages to the left and is as many pages too wide.
                sides.push({ x: ((rect.left % ax.w) + ax.w) % ax.w, width: rect.width % ax.w });
              }
              return sides[1].x >= sides[0].x + sides[0].width ? sides : null;
            }
            return null;
          }

          function exchangeAttributes(a, nameInA, b, nameInB) {
            var valueInA = a.getAttribute(nameInA);
            var valueInB = b.getAttribute(nameInB);
            if (valueInB === null) { a.removeAttribute(nameInA); } else { a.setAttribute(nameInA, valueInB); }
            if (valueInA === null) { b.removeAttribute(nameInB); } else { b.setAttribute(nameInB, valueInA); }
          }

          // The place in the edition that `putFirst` has put first, and whether that edition has text on the page at
          // all.
          function placeInFirstEdition(editionKey, isToBeSaved) {
            var ax = makeAxis();
            var from = startOfPage(ax);
            var anchor = computeAnchor();
            var hasItsText = anchor.editionKey === editionKey && isOnPage(anchor, from, ax);
            var isBookStart = !!leadingPictureOnPage(editionKey, from, ax);
            if (isBookStart && isToBeSaved) {
              savedAnchor = placeOfLeadingPicture(editionKey, from, ax);
            } else if (isToBeSaved) {
              // On a page of pictures alone the place saved before is nearer than any that could be read from it.
              savedAnchor = hasItsText ? anchor : placeOfOtherText(from, ax) || savedAnchor;
            }
            return Object.assign({}, anchor, {
              isBookStart: isBookStart,
              exchanged: isToBeSaved,
              isOnPage: hasItsText
            });
          }

          // The text that `putFirst` keeps on the page that begins at `from`: the first one, or the one before as long
          // as the page stands where that left it. In stacked rows a character that begins a line in one order stands
          // inside a line in the other. A text read anew each time would be further back in the book with every swap.
          // The comparison is for a step through a scrolling book, whose place is read a moment later, and for pictures
          // that come late and move the text.
          function textToHold(from, ax) {
            if (heldText && Math.abs(from - heldText.from) < 1
              && Math.abs(startOfText(heldText.block, heldText.charOffset, ax) - heldText.start) < 1) {
              return heldText;
            }
            var text = firstTextOnScreen(from, ax);
            if (text) { text.below = placeOfStart(startOfText(text.block, text.charOffset, ax), ax) - from; }
            return text;
          }

          // Where the page that holds a start begins, or the start itself in a scrolling book.
          function placeOfStart(start, ax) {
            return ax.isPaged ? ax.pageAt(start) * ax.w : start;
          }

          // Makes the document what it would be with `editionKey` as the active edition, and keeps the text of
          // `textToHold` on the page. Answers with the place in that edition, whether it is on the page (`isOnPage`),
          // whether there was anything to exchange (`exchanged`), and whether nothing has moved the page or its text
          // since the last exchange (`isUnmoved`).
          //
          // `placeLeft` is the place that the reader comes back to, if they do. On an unmoved page it is saved in place
          // of the first text, so that a change of style leads to it as it would without the two exchanges.
          //
          // However few rows change, WebKit lays out the whole book. So the layout is read before the first write and
          // after the last, never between two rows.
          function putFirst(editionKey, language, placeLeft) {
            var rows = document.querySelectorAll('.taiyaku-row');
            var toExchange = [];
            for (var i = 0; i < rows.length; i++) {
              var cells = rows[i].children;
              if (cells.length === 2 && cells[0].getAttribute('data-edition') !== editionKey
                && cells[1].getAttribute('data-edition') === editionKey) {
                toExchange.push(rows[i]);
              }
            }
            var ax = makeAxis();
            var offset = 0;
            var text = null;
            var pageLeft = 0;
            var pictureLeft = null;
            var isUnmoved = toExchange.length === 0;
            if (toExchange.length > 0) {
              pageLeft = offset = startOfPage(ax);
              text = textToHold(offset, ax);
              isUnmoved = !!text && text === heldText;
              pictureLeft = leadingPictureOnPage(toExchange[0].children[0].getAttribute('data-edition'), offset, ax);
            }

            clearSentenceHighlight();
            clearSearchHighlight();
            var selection = window.getSelection ? window.getSelection() : null;
            if (selection) { selection.removeAllRanges(); }
            if (toExchange.length === 0) {
              return Object.assign(placeInFirstEdition(editionKey, false), { isUnmoved: isUnmoved });
            }

            for (var j = 0; j < toExchange.length; j++) {
              var row = toExchange[j];
              var first = row.children[0];
              var second = row.children[1];
              row.insertBefore(second, first);
              exchangeAttributes(first, 'data-column', second, 'data-column');
              exchangeAttributes(row, 'data-block', row, 'data-other-block');
              exchangeAttributes(row, 'data-pinned', row, 'data-other-pinned');
            }
            if (language) {
              document.documentElement.setAttribute('lang', language);
            } else {
              document.documentElement.removeAttribute('lang');
            }

            var pages = syncPagedWidth();
            if (text) {
              text.start = startOfText(text.block, text.charOffset, ax);
              offset = placeOfStart(text.start, ax) - text.below;
            }
            // The text held can be far below the picture, and in stacked rows it moves down by the whole other cell.
            // A picture in another row is not what the reader looks at.
            var picture = pictureLeft && leadingPicture(editionKey, ax);
            if (picture && picture.row === pictureLeft.row) { offset = pageLeft + picture.offset - pictureLeft.offset; }
            offset = Math.max(0, Math.min(ax.isPaged ? (pages - 1) * ax.w : ax.maxScroll(), offset));
            // Compared with where the page stands now, because the book can have been shorter for a moment while
            // its width was measured, and WebKit then moves the last page.
            if (Math.abs(ax.readingOffset() - offset) >= 1) {
              ax.scrollToOffset(offset);
            }
            heldText = text;
            if (heldText) { heldText.from = startOfPage(ax); }
            var answer = Object.assign(placeInFirstEdition(editionKey, true), { isUnmoved: isUnmoved });
            if (placeLeft && answer.isUnmoved && answer.isOnPage) { savedAnchor = placeLeft; }
            return answer;
          }

          // Sets what differs, and takes out what the page before had and this one has not. A declaration left behind
          // would win over the stylesheet.
          function setGeometry(geometry) {
            // WebKit writes a value in its own way, "342px" for "342.00px". Set here, a value that is wanted is
            // written like one that the page has. The property is taken out first, because WebKit keeps its value when
            // it does not take the next one.
            var written = document.createElement('div').style;
            var parts = [[document.documentElement, geometry.html], [document.body, geometry.body]];
            document.querySelectorAll('.taiyaku-figure').forEach(function (figure) {
              parts.push([figure, geometry.figures]);
            });
            parts.forEach(function (part) {
              var style = part[0].style;
              var wanted = part[1];
              Array.from(style).forEach(function (name) {
                if (!Object.prototype.hasOwnProperty.call(wanted, name)) { style.removeProperty(name); }
              });
              Object.keys(wanted).forEach(function (name) {
                written.removeProperty(name);
                written.setProperty(name, wanted[name]);
                if (style.getPropertyValue(name) !== written.getPropertyValue(name)) {
                  style.setProperty(name, wanted[name], 'important');
                }
              });
            });
          }

          // Without `geometry` the page keeps the one it has.
          function applyStyle(cssText, viewportWidth, viewportHeight, isPaged, isVertical, keepsPlace, geometry) {
            if (!keepsPlace || !savedAnchor) {
              savePlace();
            }
            // In the new layout it can still be on a page of the same number, and no longer the first text there.
            heldText = null;
            if (typeof viewportWidth === 'number' && isFinite(viewportWidth) && viewportWidth > 0) {
              state.viewportWidth = viewportWidth;
            }
            if (typeof viewportHeight === 'number' && isFinite(viewportHeight) && viewportHeight > 0) {
              state.viewportHeight = viewportHeight;
            }
            if (typeof isPaged === 'boolean') { state.isPaged = isPaged; }
            if (typeof isVertical === 'boolean') { state.isVertical = isVertical; }
            var styleEl = document.getElementById('\(styleElementID)');
            if (!styleEl) {
              styleEl = document.createElement('style');
              styleEl.setAttribute('id', '\(styleElementID)');
              (document.head || document.documentElement).appendChild(styleEl);
            }
            // Nothing between here and `syncPagedWidth` may read the layout, or the book is laid out twice.
            if (styleEl.textContent !== (cssText || '')) { styleEl.textContent = cssText || ''; }
            if (geometry) { setGeometry(geometry); }
            syncPagedWidth();
            return goToSavedAnchor();
          }

          function clearSentenceHighlight() {
            var lit = document.querySelectorAll('[data-lit]');
            for (var i = 0; i < lit.length; i++) {
              lit[i].removeAttribute('data-lit');
            }
          }

          function highlightSentencePair(sourceEdition, sourceSentence, targetEdition, targetStart, targetEnd) {
            clearSentenceHighlight();
            var count = 0;
            function lightSentence(editionKey, sentenceIndex) {
              if (sentenceIndex === null || sentenceIndex === undefined || !isFinite(Number(sentenceIndex))) {
                return;
              }
              var selector = '[data-sentence="' + Number(sentenceIndex) + '"]';
              if (editionKey) {
                selector = '[data-edition="' + cssEscapeValue(editionKey) + '"] ' + selector;
              }
              var els = document.querySelectorAll(selector);
              for (var i = 0; i < els.length; i++) {
                els[i].setAttribute('data-lit', '1');
                count += 1;
              }
            }
            lightSentence(sourceEdition, sourceSentence);
            if (
              targetEdition &&
              typeof targetStart === 'number' &&
              typeof targetEnd === 'number' &&
              isFinite(targetStart) &&
              isFinite(targetEnd) &&
              targetStart < targetEnd
            ) {
              for (var idx = targetStart; idx < targetEnd; idx++) {
                lightSentence(targetEdition, idx);
              }
            }
            return count;
          }

          // The first text in `range` that has something to read in it. WebKit can start the selection of a
          // sentence's first word at the end of the sentence before, with a hidden reading or the space between
          // the two still to come. A reading that the range starts in was itself selected, so it counts.
          function firstReadableText(range) {
            var start = range.startContainer;
            var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
            walker.currentNode = start;
            var node = start.nodeType === 3 ? start : walker.nextNode();
            for (; node && range.comparePoint(node, 0) <= 0; node = walker.nextNode()) {
              if (range.comparePoint(node, node.length) < 0) { continue; }
              if (node !== start && shouldSkipNode(node, document.body)) { continue; }
              var from = node === start ? range.startOffset : 0;
              var to = node === range.endContainer ? range.endOffset : node.length;
              if (/\\S/.test(node.nodeValue.slice(from, to))) { return node; }
            }
            return null;
          }

          // Names the sentence that holds the selection's first readable text and drops the selection. One whose
          // first readable text is outside any sentence is left as it is.
          function takeSelectedSentence() {
            var sel = window.getSelection ? window.getSelection() : null;
            if (!sel || sel.isCollapsed || sel.rangeCount === 0) { return null; }
            var text = firstReadableText(sel.getRangeAt(0));
            var sentence = text ? text.parentElement.closest('[data-sentence]') : null;
            var block = sentence ? sentence.closest('[data-edition]') : null;
            if (!block) { return null; }
            sel.removeAllRanges();
            return {
              edition: block.getAttribute('data-edition'),
              sentenceIndex: parseInt(sentence.getAttribute('data-sentence'), 10)
            };
          }

          function toggleInterlinearReveal(sentenceIndex) {
            var key = String(sentenceIndex);
            var els = document.querySelectorAll('[data-interlinear="' + key + '"]');
            var nowHidden = false;
            for (var i = 0; i < els.length; i++) {
              if (els[i].getAttribute('data-hidden') === '1') {
                els[i].removeAttribute('data-hidden');
                revealed[key] = true;
                nowHidden = false;
              } else {
                els[i].setAttribute('data-hidden', '1');
                delete revealed[key];
                nowHidden = true;
              }
            }
            return nowHidden;
          }

          function setHideTranslation(hidden) {
            var shouldHide = !!hidden;
            revealed = {};
            if (document.body) {
              if (shouldHide) {
                document.body.setAttribute('data-hide-interlinear', '1');
              } else {
                document.body.removeAttribute('data-hide-interlinear');
              }
            }
            var els = document.querySelectorAll('.taiyaku-interlinear');
            for (var i = 0; i < els.length; i++) {
              if (shouldHide) {
                els[i].setAttribute('data-hidden', '1');
              } else {
                els[i].removeAttribute('data-hidden');
              }
            }
          }

          function clearSearchHighlight() {
            unwrapSearchHits();
          }

          function highlightSearchMatch(editionKey, blockIndex, utf16Start, utf16End) {
            unwrapSearchHits();
            var start = Number(utf16Start);
            var end = Number(utf16End);
            if (!isFinite(start) || !isFinite(end) || end <= start) { return false; }
            var block = findBlockElement(blockIndex, editionKey);
            if (!block || !document.createTreeWalker || typeof Range === 'undefined') { return false; }
            var textRoot = block.querySelector ? (block.querySelector('[data-text]') || block) : block;
            var walker = document.createTreeWalker(textRoot, NodeFilter.SHOW_TEXT);
            var ranges = [];
            var cursor = 0;
            var node;
            while ((node = walker.nextNode())) {
              if (shouldSkipNode(node, textRoot)) { continue; }
              var len = (node.nodeValue || '').length;
              var nodeEnd = cursor + len;
              if (nodeEnd > start && cursor < end) {
                ranges.push({
                  node: node,
                  from: Math.max(0, start - cursor),
                  to: Math.min(len, end - cursor)
                });
              }
              cursor = nodeEnd;
              if (cursor >= end) { break; }
            }
            var firstMark = null;
            for (var i = ranges.length - 1; i >= 0; i--) {
              var slice = ranges[i];
              var range = new Range();
              range.setStart(slice.node, slice.from);
              range.setEnd(slice.node, slice.to);
              var mark = document.createElement('mark');
              mark.setAttribute('class', '\(BookThemeCSSGenerator.searchHitClassName)');
              try {
                range.surroundContents(mark);
                firstMark = mark;
              } catch (_) {}
            }
            if (firstMark && firstMark.getBoundingClientRect) {
              var ax = makeAxis();
              var m = computeMetrics();
              var rectStart = ax.elementStart(firstMark.getBoundingClientRect());
              if (ax.isPaged) {
                ax.scrollToOffset(Math.min(m.pageCount - 1, ax.pageAt(rectStart)) * ax.w);
              } else {
                ax.scrollToOffset(Math.max(0, rectStart - ax.extent * 0.3));
              }
            }
            return !!firstMark;
          }

          // A selection on a page that was left since is dropped: nobody sees it, and a tap must not be spent on it.
          function hasSelectionOnPage() {
            var sel = window.getSelection ? window.getSelection() : null;
            if (!sel || sel.isCollapsed || sel.rangeCount === 0 || String(sel).length === 0) { return false; }
            var rects = sel.getRangeAt(0).getClientRects();
            for (var i = 0; i < rects.length; i++) {
              var rect = rects[i];
              if (rect.right > 0 && rect.left < window.innerWidth && rect.bottom > 0 && rect.top < window.innerHeight) {
                return true;
              }
            }
            sel.removeAllRanges();
            return false;
          }

          // Whether text was selected when the last finger came down, until a tap uses it up.
          var selectionNoted = false;

          function noteSelection() {
            selectionNoted = hasSelectionOnPage();
          }

          // The sentence that a tap beside the text of `block` counts for: between two of its lines, or between two
          // sentences of one, the finger is on the block's own box, which no sentence covers. The tap is for the
          // nearest line within half a line's height, which reaches into the room that a reading takes above its
          // line. Where that line ends short of the tap, the line on the other side counts, unless the tap is level
          // with the first: the blank rest of a line is off the text.
          function sentenceBeside(block, clientX, clientY) {
            // A block that runs over a column or a page has a box in each. Text in another box lies level with this
            // one and is not beside the tap.
            var box = null;
            var boxes = block.getClientRects();
            for (var b = 0; b < boxes.length && !box; b++) {
              if (clientX >= boxes[b].left && clientX <= boxes[b].right && clientY >= boxes[b].top && clientY <= boxes[b].bottom) {
                box = boxes[b];
              }
            }
            if (!box) { return null; }
            var pieces = [];
            var sentences = block.querySelectorAll('[data-sentence]');
            for (var s = 0; s < sentences.length; s++) {
              var rects = sentences[s].getClientRects();
              for (var r = 0; r < rects.length; r++) {
                var center = (rects[r].left + rects[r].right) / 2;
                if (center < box.left || center > box.right) { continue; }
                pieces.push({ rect: rects[r], sentence: sentences[s] });
              }
            }
            // Lines set tighter than their text is high overlap. A tap in two of them is for the one whose middle is
            // nearer.
            var line = null;
            var reach = (parseFloat(window.getComputedStyle(block).lineHeight) || 0) / 2;
            var lineOff = reach;
            var fromMiddle = Infinity;
            for (var i = 0; i < pieces.length; i++) {
              var off = Math.max(0, pieces[i].rect.top - clientY, clientY - pieces[i].rect.bottom);
              var middle = (pieces[i].rect.top + pieces[i].rect.bottom) / 2;
              if (off < lineOff || (off === lineOff && Math.abs(clientY - middle) < fromMiddle)) {
                line = middle;
                lineOff = off;
                fromMiddle = Math.abs(clientY - middle);
              }
            }
            if (line === null) { return null; }
            var before = null, beforeGap = Infinity;
            var after = null, afterGap = Infinity;
            for (var p = 0; p < pieces.length; p++) {
              var piece = pieces[p].rect;
              if (line < piece.top || line > piece.bottom) { continue; }
              if (clientX < piece.left) {
                if (piece.left - clientX < afterGap) { after = pieces[p].sentence; afterGap = piece.left - clientX; }
              } else if (clientX > piece.right) {
                if (clientX - piece.right < beforeGap) { before = pieces[p].sentence; beforeGap = clientX - piece.right; }
              } else {
                return pieces[p].sentence;
              }
            }
            if (before && after) { return beforeGap <= afterGap ? before : after; }
            if (lineOff === 0) { return null; }
            for (var o = 0; o < pieces.length; o++) {
              var other = pieces[o].rect;
              var otherOff = Math.max(other.top - clientY, clientY - other.bottom);
              if (otherOff < reach && clientX >= other.left && clientX <= other.right) { return pieces[o].sentence; }
            }
            return null;
          }

          function handleTapAt(clientX, clientY, isHold) {
            var wasSelected = selectionNoted;
            selectionNoted = false;
            // A tap on text or margin while text is selected only drops the selection. One that this touch
            // made itself stays, for the menu that opens over it. A hold does nothing there: were it to end as a
            // tap with a word selected before it, it would drop the word that it has just chosen.
            function unlessSelected(hit) {
              if (isHold) { return { kind: 'page', hasSelection: true }; }
              if (!wasSelected && !hasSelectionOnPage()) { return hit; }
              if (wasSelected) { window.getSelection().removeAllRanges(); }
              return { kind: 'page', hasSelection: true };
            }
            var target = document.elementFromPoint ? document.elementFromPoint(clientX, clientY) : null;
            if (!target) {
              return unlessSelected({ kind: 'page', hasSelection: false });
            }
            var interlinear = target.closest ? target.closest('.taiyaku-interlinear') : null;
            if (interlinear && interlinear.getAttribute('data-hidden') === '1') {
              var idx = parseInt(interlinear.getAttribute('data-interlinear'), 10);
              return {
                kind: 'interlinear',
                sentenceIndex: isNaN(idx) ? null : idx,
                hidden: true
              };
            }
            var link = target.closest ? target.closest('a[data-link]') : null;
            if (link) {
              var blockNum = parseInt(link.getAttribute('data-link-block'), 10);
              var linkHit = {
                kind: 'link',
                url: link.getAttribute('data-link-url') || null,
                block: isNaN(blockNum) ? null : blockNum,
                edition: link.getAttribute('data-link-edition') || null,
                isNote: link.getAttribute('data-link-note') === '1'
              };
              // A link is text to a hold: a slow press chooses a word in it, and to follow the link at the lift
              // would take the reader away from that word.
              if (isHold) { return unlessSelected(linkHit); }
              return linkHit;
            }
            if (interlinear) {
              var revealedIdx = parseInt(interlinear.getAttribute('data-interlinear'), 10);
              return unlessSelected({
                kind: 'interlinear',
                sentenceIndex: isNaN(revealedIdx) ? null : revealedIdx,
                hidden: false
              });
            }
            var figure = target.closest ? target.closest('[data-figure]') : null;
            var img = (target.tagName || '').toLowerCase() === 'img' ? target : (figure && figure.querySelector ? figure.querySelector('img') : null);
            if (img) {
              return {
                kind: 'image',
                src: img.getAttribute('src') || null,
                alt: img.getAttribute('alt') || '',
                isFullPage: !!(figure && figure.getAttribute('data-page-image') === '1')
              };
            }
            var sentence = target.closest ? target.closest('[data-sentence]') : null;
            // Not `[data-block]`, which a row of Compare editions has too, with the text of both editions in it. A
            // vertical book's lines are columns, which these measures do not fit.
            if (!sentence && !state.isVertical && target.closest) {
              var textBlock = target.closest('p[data-block], h2[data-block]');
              if (textBlock) { sentence = sentenceBeside(textBlock, clientX, clientY); }
            }
            if (sentence) {
              var sentIdx = parseInt(sentence.getAttribute('data-sentence'), 10);
              var blockEl = sentence.closest ? sentence.closest('[data-block]') : null;
              var bIdx = blockEl ? parseInt(blockEl.getAttribute('data-block'), 10) : NaN;
              var ed = blockEl ? (blockEl.getAttribute('data-edition') || null) : null;
              return unlessSelected({
                kind: 'sentence',
                sentenceIndex: isNaN(sentIdx) ? null : sentIdx,
                blockIndex: isNaN(bIdx) ? null : bIdx,
                edition: ed
              });
            }
            return unlessSelected({ kind: 'page', hasSelection: false });
          }

          window.__taiyakuBookBridge = {
            prepare: prepare,
            computeAnchor: computeAnchor,
            savePlace: savePlace,
            pageOnScreen: function() { return computeMetrics().currentPage; },
            scrollToBlock: goToBlock,
            applyStyle: applyStyle,
            sidesOnScreen: sidesOnScreen,
            putFirst: putFirst,
            highlightSentencePair: highlightSentencePair,
            takeSelectedSentence: takeSelectedSentence,
            clearSentenceHighlight: clearSentenceHighlight,
            toggleInterlinearReveal: toggleInterlinearReveal,
            setHideTranslation: setHideTranslation,
            highlightSearchMatch: highlightSearchMatch,
            clearSearchHighlight: clearSearchHighlight,
            noteSelection: noteSelection,
            handleTapAt: handleTapAt
          };

          // The page hears of a key before WebKit scrolls for it, because it could prevent that. So the reader can
          // tell such a scroll from one that nobody asked for.
          window.addEventListener('keydown', function() { post('key'); }, true);

          function notifyLoaded() {
            // Before anything is measured: hidden, the book has no length.
            removeById('\(loadingStyleElementID)');
            syncPagedWidth();
            post('ready', computeMetrics());
          }

          if (document.readyState === 'complete') {
            if (typeof requestAnimationFrame === 'function') {
              requestAnimationFrame(notifyLoaded);
            } else {
              notifyLoaded();
            }
          } else {
            window.addEventListener('load', function() {
              if (typeof requestAnimationFrame === 'function') {
                requestAnimationFrame(notifyLoaded);
              } else {
                notifyLoaded();
              }
            }, { once: true });
          }
        })();
        """
    }

    /// Renders a single block (`<p>` or `<h2>`) with safe UTF-16 slicing, web-ordered mark nesting,
    /// inline zero-width images, optional verse line number, and optional aside snippets appended
    /// after each global sentence index.
    public static func renderBlockHTML(
        block: TaiyakuBookBlock,
        editionKey: String,
        blockIndex: Int,
        firstSentenceIndex: Int,
        schemeHost: String,
        isVertical: Bool,
        interlinearProvider: ((Int) -> String?)? = nil
    ) -> String {
        let tag = block.heading ? "h2" : "p"
        var attrs = "data-block=\"\(blockIndex)\" data-edition=\"\(escapeHTML(editionKey))\""
        if let line = block.line {
            attrs += " data-line=\"\(line)\""
        }
        let lineNumHTML = block.line.map {
            "<span class=\"taiyaku-line-num\" aria-hidden=\"true\">\($0)</span>"
        } ?? ""

        let textHTML = renderAnnotatedTextHTML(
            text: block.text,
            sentences: block.sentences,
            marks: block.marks,
            firstSentenceIndex: firstSentenceIndex,
            editionKey: editionKey,
            schemeHost: schemeHost,
            isVertical: isVertical,
            interlinearProvider: interlinearProvider
        )
        return "<\(tag) \(attrs)>\(lineNumHTML)<span data-text>\(textHTML)</span></\(tag)>"
    }

    private static func renderSingleEditionBody(
        edition: TaiyakuBookEdition,
        editionKey: String,
        schemeHost: String,
        isVertical: Bool,
        isPaged: Bool,
        figureStyle: String,
        interlinearProvider: ((Int) -> String?)?
    ) -> String {
        let figuresByBefore = groupFigures(edition.figures)
        let sentenceStarts = TaiyakuBookEngine.sentenceStarts(in: edition.blocks)
        var parts: [String] = []
        parts.reserveCapacity(edition.blocks.count + edition.figures.count)

        for blockIndex in 0..<edition.blocks.count {
            if let figures = figuresByBefore[blockIndex] {
                for figure in figures {
                    parts.append(
                        renderFigureHTML(
                            figure: figure,
                            editionKey: editionKey,
                            schemeHost: schemeHost,
                            style: figureStyle,
                            allowAspectSizing: isPaged
                        )
                    )
                }
            }
            parts.append(
                renderBlockHTML(
                    block: edition.blocks[blockIndex],
                    editionKey: editionKey,
                    blockIndex: blockIndex,
                    firstSentenceIndex: sentenceStarts[blockIndex],
                    schemeHost: schemeHost,
                    isVertical: isVertical,
                    interlinearProvider: interlinearProvider
                )
            )
        }

        if let trailing = figuresByBefore[edition.blocks.count] {
            for figure in trailing {
                parts.append(
                    renderFigureHTML(
                        figure: figure,
                        editionKey: editionKey,
                        schemeHost: schemeHost,
                        style: figureStyle,
                        allowAspectSizing: isPaged
                    )
                )
            }
        }
        return parts.joined(separator: "\n")
    }

    private static func renderCompareBody(
        book: TaiyakuBookDocument,
        activeEditionKey: String,
        activeEdition: TaiyakuBookEdition,
        companionEditionKey: String,
        companionEdition: TaiyakuBookEdition,
        schemeHost: String,
        figureStyle: String
    ) -> String {
        let rows = TaiyakuBookEngine.alignedRows(
            in: book,
            primary: activeEditionKey,
            companion: companionEditionKey
        )
        let activeFigures = groupFigures(activeEdition.figures)
        let companionFigures = groupFigures(companionEdition.figures)
        let activeSentenceStarts = TaiyakuBookEngine.sentenceStarts(in: activeEdition.blocks)
        let companionSentenceStarts = TaiyakuBookEngine.sentenceStarts(in: companionEdition.blocks)
        let activePins = pinnedStarts(in: book, active: activeEditionKey, companion: companionEditionKey)
        let companionPins = pinnedStarts(in: book, active: companionEditionKey, companion: activeEditionKey)

        var out: [String] = []
        out.reserveCapacity(rows.count)
        for (rowIndex, row) in rows.enumerated() {
            let isPinned = !row.primary.isEmpty && activePins.contains(row.primary.lowerBound)
            let pinnedAttr = isPinned ? " data-pinned=\"1\"" : ""
            // What `data-block` and `data-pinned` would be with the companion as the active edition. The bridge's
            // `putFirst` exchanges the pairs.
            let isPinnedForOther = !row.companion.isEmpty && companionPins.contains(row.companion.lowerBound)
            let otherAttrs = " data-other-block=\"\(row.companion.lowerBound)\""
                + (isPinnedForOther ? " data-other-pinned=\"1\"" : "")
            let activeCell = renderCompareCellHTML(
                columnName: "active",
                editionKey: activeEditionKey,
                edition: activeEdition,
                range: row.primary,
                figuresByBefore: activeFigures,
                sentenceStarts: activeSentenceStarts,
                schemeHost: schemeHost,
                figureStyle: figureStyle
            )
            let companionCell = renderCompareCellHTML(
                columnName: "companion",
                editionKey: companionEditionKey,
                edition: companionEdition,
                range: row.companion,
                figuresByBefore: companionFigures,
                sentenceStarts: companionSentenceStarts,
                schemeHost: schemeHost,
                figureStyle: figureStyle
            )
            out.append(
                "<div class=\"taiyaku-row\" data-row=\"\(rowIndex)\" data-block=\"\(row.primary.lowerBound)\"\(pinnedAttr)\(otherAttrs)>\(activeCell)\(companionCell)</div>"
            )
        }
        return out.joined(separator: "\n")
    }

    /// The blocks of the active edition that a pin names. A row that starts with one is marked as pinned.
    private static func pinnedStarts(in book: TaiyakuBookDocument, active: String, companion: String) -> Set<Int> {
        var set: Set<Int> = []
        for alignment in book.alignments where alignment.to == active {
            for pin in alignment.pins where pin.count >= 2 {
                set.insert(pin[1])
            }
        }
        if book.hub == active {
            for alignment in book.alignments where alignment.to == companion {
                for pin in alignment.pins where !pin.isEmpty {
                    set.insert(pin[0])
                }
            }
        }
        return set
    }

    private static func renderCompareCellHTML(
        columnName: String,
        editionKey: String,
        edition: TaiyakuBookEdition,
        range: Range<Int>,
        figuresByBefore: [Int: [TaiyakuBookFigure]],
        sentenceStarts: [Int],
        schemeHost: String,
        figureStyle: String
    ) -> String {
        let langAttr = languageAttribute(edition.language)
        let lo = max(0, min(range.lowerBound, edition.blocks.count))
        let hi = max(lo, min(range.upperBound, edition.blocks.count))
        guard lo < hi else {
            return "<div class=\"taiyaku-cell\" data-column=\"\(columnName)\" data-edition=\"\(escapeHTML(editionKey))\"\(langAttr)></div>"
        }

        var parts: [String] = []
        for blockIndex in lo..<hi {
            if let figures = figuresByBefore[blockIndex] {
                for figure in figures {
                    parts.append(
                        renderFigureHTML(
                            figure: figure,
                            editionKey: editionKey,
                            schemeHost: schemeHost,
                            style: figureStyle,
                            allowAspectSizing: false
                        )
                    )
                }
            }
            parts.append(
                renderBlockHTML(
                    block: edition.blocks[blockIndex],
                    editionKey: editionKey,
                    blockIndex: blockIndex,
                    firstSentenceIndex: sentenceStarts[blockIndex],
                    schemeHost: schemeHost,
                    isVertical: false,
                    interlinearProvider: nil
                )
            )
        }
        if hi == edition.blocks.count, let trailing = figuresByBefore[edition.blocks.count] {
            for figure in trailing {
                parts.append(
                    renderFigureHTML(
                        figure: figure,
                        editionKey: editionKey,
                        schemeHost: schemeHost,
                        style: figureStyle,
                        allowAspectSizing: false
                    )
                )
            }
        }
        return "<div class=\"taiyaku-cell\" data-column=\"\(columnName)\" data-edition=\"\(escapeHTML(editionKey))\"\(langAttr)>\(parts.joined())</div>"
    }

    private static func renderFigureHTML(
        figure: TaiyakuBookFigure,
        editionKey: String,
        schemeHost: String,
        style: String,
        allowAspectSizing: Bool
    ) -> String {
        let pageAttr = figure.isFullPage ? " data-page-image=\"1\"" : ""
        let src = bookImageURL(schemeHost: schemeHost, editionKey: editionKey, imageIndex: figure.image)
        var sizeAttrs = ""
        if allowAspectSizing,
           !figure.isFullPage,
           let width = figure.width,
           let height = figure.height,
           width > 0,
           height > 0
        {
            let ratio = formatRatio(Double(width) / Double(height))
            sizeAttrs = " width=\"\(width)\" height=\"\(height)\" style=\"--figure-ratio: \(ratio);\""
        }
        let imgHTML = "<img src=\"\(escapeHTML(src))\" alt=\"\(escapeHTML(figure.alt))\"\(sizeAttrs) decoding=\"async\">"
        let inner: String
        if let link = figure.link {
            let label = figure.alt.isEmpty ? (link.note ? "Open note" : "Open link") : figure.alt
            inner = renderLinkedHTML(
                content: imgHTML,
                target: link,
                editionKey: editionKey,
                ariaLabel: label
            )
        } else {
            inner = imgHTML
        }
        return "<figure class=\"taiyaku-figure\" data-figure=\"1\"\(pageAttr)\(style)>\(inner)</figure>"
    }

    private static func renderAnnotatedTextHTML(
        text: String,
        sentences: [[Int]],
        marks: [TaiyakuBookMark],
        firstSentenceIndex: Int,
        editionKey: String,
        schemeHost: String,
        isVertical: Bool,
        interlinearProvider: ((Int) -> String?)?
    ) -> String {
        let utf16Count = text.utf16.count
        var spans: [NormalizedMark] = []
        var images: [NormalizedImage] = []

        for mark in marks {
            switch mark {
            case .italic(let s, let e):
                let from = snapUTF16Offset(text, offset: s)
                let to = snapUTF16Offset(text, offset: e)
                if from < to { spans.append(NormalizedMark(start: from, end: to, kind: .italic)) }
            case .bold(let s, let e):
                let from = snapUTF16Offset(text, offset: s)
                let to = snapUTF16Offset(text, offset: e)
                if from < to { spans.append(NormalizedMark(start: from, end: to, kind: .bold)) }
            case .sup(let s, let e):
                let from = snapUTF16Offset(text, offset: s)
                let to = snapUTF16Offset(text, offset: e)
                if from < to { spans.append(NormalizedMark(start: from, end: to, kind: .sup)) }
            case .sub(let s, let e):
                let from = snapUTF16Offset(text, offset: s)
                let to = snapUTF16Offset(text, offset: e)
                if from < to { spans.append(NormalizedMark(start: from, end: to, kind: .sub)) }
            case .ruby(let s, let e, let reading):
                let from = snapUTF16Offset(text, offset: s)
                let to = snapUTF16Offset(text, offset: e)
                if from < to { spans.append(NormalizedMark(start: from, end: to, kind: .ruby(reading: reading))) }
            case .link(let s, let e, let target):
                let from = snapUTF16Offset(text, offset: s)
                let to = snapUTF16Offset(text, offset: e)
                if from < to { spans.append(NormalizedMark(start: from, end: to, kind: .link(target: target))) }
            case .image(let s, _, let imageIndex, let alt, let link):
                let at = snapUTF16Offset(text, offset: s)
                images.append(NormalizedImage(offset: at, image: imageIndex, alt: alt, link: link))
            }
        }

        let normalizedSentences: [(Int, Int)] = sentences.map { pair in
            guard pair.count >= 2 else { return (0, 0) }
            let from = snapUTF16Offset(text, offset: pair[0])
            let to = snapUTF16Offset(text, offset: pair[1])
            return (from, max(from, to))
        }

        var cutSet: Set<Int> = [0, utf16Count]
        for span in spans {
            cutSet.insert(span.start)
            cutSet.insert(span.end)
        }
        for image in images {
            cutSet.insert(image.offset)
        }
        for (s, e) in normalizedSentences {
            cutSet.insert(s)
            cutSet.insert(e)
        }
        let cuts = cutSet.sorted()

        var imagesAt: [Int: [NormalizedImage]] = [:]
        for image in images {
            imagesAt[image.offset, default: []].append(image)
        }

        var runs: [TextRun] = []
        if cuts.count > 1 {
            runs.reserveCapacity(cuts.count - 1)
            for i in 0..<(cuts.count - 1) {
                let from = cuts[i]
                let to = cuts[i + 1]
                let active = spans.filter { $0.start <= from && $0.end >= to }
                var rubyReading: String?
                for span in active {
                    if case .ruby(let reading) = span.kind, span.start == from {
                        rubyReading = reading
                        break
                    }
                }
                runs.append(
                    TextRun(
                        start: from,
                        end: to,
                        marks: active,
                        rubyReading: rubyReading,
                        images: imagesAt[from] ?? []
                    )
                )
            }
        }

        func sliceRuns(from: Int, to: Int) -> [TextRun] {
            runs.filter { $0.start >= from && $0.end <= to }
        }

        var pieces: [BlockPiece] = []
        var cursor = 0
        for (sentenceOffset, pair) in normalizedSentences.enumerated() {
            let (sStart, sEnd) = pair
            if cursor < sStart {
                pieces.append(BlockPiece(sentenceIndex: nil, runs: sliceRuns(from: cursor, to: sStart)))
            }
            pieces.append(BlockPiece(sentenceIndex: sentenceOffset, runs: sliceRuns(from: sStart, to: sEnd)))
            cursor = sEnd
        }
        if cursor < utf16Count {
            pieces.append(BlockPiece(sentenceIndex: nil, runs: sliceRuns(from: cursor, to: utf16Count)))
        }

        if let closingImages = imagesAt[utf16Count], !closingImages.isEmpty {
            let closingRun = TextRun(
                start: utf16Count,
                end: utf16Count,
                marks: [],
                rubyReading: nil,
                images: closingImages
            )
            if pieces.isEmpty {
                pieces.append(BlockPiece(sentenceIndex: nil, runs: [closingRun]))
            } else {
                let last = pieces.removeLast()
                pieces.append(BlockPiece(sentenceIndex: last.sentenceIndex, runs: last.runs + [closingRun]))
            }
        }

        let uprightRanges = isVertical ? findUprightNumberRanges(in: text) : []
        var html = ""
        for piece in pieces {
            var pieceHTML = ""
            for run in piece.runs {
                pieceHTML += renderRunHTML(
                    run: run,
                    fullText: text,
                    uprightRanges: uprightRanges,
                    editionKey: editionKey,
                    schemeHost: schemeHost
                )
            }
            if let sentenceOffset = piece.sentenceIndex {
                let globalIndex = firstSentenceIndex + sentenceOffset
                html += "<span data-sentence=\"\(globalIndex)\">\(pieceHTML)</span>"
                if let aside = interlinearProvider?(globalIndex), !aside.isEmpty {
                    html += aside
                }
            } else {
                html += pieceHTML
            }
        }
        return html
    }

    private static func renderRunHTML(
        run: TextRun,
        fullText: String,
        uprightRanges: [Range<Int>],
        editionKey: String,
        schemeHost: String
    ) -> String {
        var prefix = ""
        for image in run.images {
            let src = bookImageURL(schemeHost: schemeHost, editionKey: editionKey, imageIndex: image.image)
            let imgTag = "<img class=\"taiyaku-inline-image\" src=\"\(escapeHTML(src))\" alt=\"\(escapeHTML(image.alt))\" decoding=\"async\">"
            if let link = image.link {
                let label = image.alt.isEmpty ? (link.note ? "Open note" : "Open link") : image.alt
                prefix += renderLinkedHTML(
                    content: imgTag,
                    target: link,
                    editionKey: editionKey,
                    ariaLabel: label
                )
            } else {
                prefix += imgTag
            }
        }

        guard run.start < run.end else {
            return prefix
        }

        var drawn = renderTextWithUpright(
            fullText: fullText,
            from: run.start,
            to: run.end,
            uprightRanges: uprightRanges
        )

        if let reading = run.rubyReading {
            drawn = "<ruby>\(drawn)<rt data-aside>\(escapeHTML(reading))</rt></ruby>"
        }
        if run.marks.contains(where: { if case .sub = $0.kind { return true }; return false }) {
            drawn = "<sub>\(drawn)</sub>"
        }
        if run.marks.contains(where: { if case .sup = $0.kind { return true }; return false }) {
            drawn = "<sup>\(drawn)</sup>"
        }
        if run.marks.contains(where: { if case .italic = $0.kind { return true }; return false }) {
            drawn = "<i>\(drawn)</i>"
        }
        if run.marks.contains(where: { if case .bold = $0.kind { return true }; return false }) {
            drawn = "<b>\(drawn)</b>"
        }
        if let linkMark = run.marks.first(where: { if case .link = $0.kind { return true }; return false }),
           case .link(let target) = linkMark.kind
        {
            drawn = renderLinkedHTML(
                content: drawn,
                target: target,
                editionKey: editionKey,
                ariaLabel: nil
            )
        }
        return prefix + drawn
    }

    private static func renderTextWithUpright(
        fullText: String,
        from: Int,
        to: Int,
        uprightRanges: [Range<Int>]
    ) -> String {
        guard !uprightRanges.isEmpty else {
            return escapeHTML(sliceUTF16(fullText, from: from, to: to))
        }
        var out = ""
        var cursor = from
        for range in uprightRanges {
            if range.upperBound <= cursor { continue }
            if range.lowerBound >= to { break }
            let overlapStart = max(range.lowerBound, cursor)
            let overlapEnd = min(range.upperBound, to)
            if cursor < overlapStart {
                out += escapeHTML(sliceUTF16(fullText, from: cursor, to: overlapStart))
            }
            if overlapStart < overlapEnd {
                let digits = escapeHTML(sliceUTF16(fullText, from: overlapStart, to: overlapEnd))
                out += "<span class=\"\(BookThemeCSSGenerator.uprightClassName)\">\(digits)</span>"
                cursor = overlapEnd
            }
        }
        if cursor < to {
            out += escapeHTML(sliceUTF16(fullText, from: cursor, to: to))
        }
        return out
    }

    private static func findUprightNumberRanges(in text: String) -> [Range<Int>] {
        let scalars = Array(text.unicodeScalars)
        var offsets: [Int] = []
        offsets.reserveCapacity(scalars.count + 1)
        var running = 0
        for scalar in scalars {
            offsets.append(running)
            running += scalar.utf16.count
        }
        offsets.append(running)

        var ranges: [Range<Int>] = []
        var i = 0
        while i < scalars.count {
            let value = scalars[i].value
            guard (0x30...0x39).contains(value) else {
                i += 1
                continue
            }
            var j = i + 1
            while j < scalars.count && (0x30...0x39).contains(scalars[j].value) {
                j += 1
            }
            let digitCount = j - i
            let prevIsDecimal = i > 0 && scalars[i - 1].properties.generalCategory == .decimalNumber
            let nextIsDecimal = j < scalars.count && scalars[j].properties.generalCategory == .decimalNumber
            if digitCount >= 1 && digitCount <= 2 && !prevIsDecimal && !nextIsDecimal {
                ranges.append(offsets[i]..<offsets[j])
            }
            i = j
        }
        return ranges
    }

    private static func renderLinkedHTML(
        content: String,
        target: TaiyakuBookLinkTarget,
        editionKey: String,
        ariaLabel: String?
    ) -> String {
        let labelAttr = ariaLabel.map { " aria-label=\"\(escapeHTML($0))\"" } ?? ""
        if let url = target.url, !url.isEmpty {
            if isSafeExternalURL(url) {
                let escapedURL = escapeHTML(url)
                return "<a\(labelAttr) href=\"\(escapedURL)\" target=\"_blank\" rel=\"noopener noreferrer\" data-link=\"1\" data-link-url=\"\(escapedURL)\">\(content)</a>"
            }
            return "<a\(labelAttr) data-link=\"1\">\(content)</a>"
        }
        var attrs = "\(labelAttr) role=\"link\" tabindex=\"0\" data-link=\"1\" data-link-edition=\"\(escapeHTML(editionKey))\""
        if let block = target.block {
            attrs += " data-link-block=\"\(block)\""
        }
        if target.note {
            attrs += " data-link-note=\"1\""
        }
        return "<a\(attrs)>\(content)</a>"
    }

    private static func renderExcerptHTML(
        _ excerpt: NormalizedExcerpt,
        editionKey: String,
        schemeHost: String,
        isVertical: Bool
    ) -> String {
        renderAnnotatedTextHTML(
            text: excerpt.text,
            sentences: [],
            marks: excerpt.marks,
            firstSentenceIndex: 0,
            editionKey: editionKey,
            schemeHost: schemeHost,
            isVertical: isVertical,
            interlinearProvider: nil
        )
    }

    private static func sentenceExcerpts(in edition: TaiyakuBookEdition) -> [NormalizedExcerpt] {
        var out: [NormalizedExcerpt] = []
        for block in edition.blocks {
            let blockLength = block.text.utf16.count
            for pair in block.sentences {
                guard pair.count >= 2 else {
                    out.append(NormalizedExcerpt(text: "", marks: []))
                    continue
                }
                let start = snapUTF16Offset(block.text, offset: pair[0])
                let end = max(start, snapUTF16Offset(block.text, offset: pair[1]))
                let text = sliceUTF16(block.text, from: start, to: end)
                var clipped: [TaiyakuBookMark] = []
                for mark in block.marks {
                    switch mark {
                    case .italic(let s, let e):
                        let cs = max(snapUTF16Offset(block.text, offset: s), start)
                        let ce = min(snapUTF16Offset(block.text, offset: e), end)
                        if cs < ce { clipped.append(.italic(start: cs - start, end: ce - start)) }
                    case .bold(let s, let e):
                        let cs = max(snapUTF16Offset(block.text, offset: s), start)
                        let ce = min(snapUTF16Offset(block.text, offset: e), end)
                        if cs < ce { clipped.append(.bold(start: cs - start, end: ce - start)) }
                    case .sup(let s, let e):
                        let cs = max(snapUTF16Offset(block.text, offset: s), start)
                        let ce = min(snapUTF16Offset(block.text, offset: e), end)
                        if cs < ce { clipped.append(.sup(start: cs - start, end: ce - start)) }
                    case .sub(let s, let e):
                        let cs = max(snapUTF16Offset(block.text, offset: s), start)
                        let ce = min(snapUTF16Offset(block.text, offset: e), end)
                        if cs < ce { clipped.append(.sub(start: cs - start, end: ce - start)) }
                    case .ruby(let s, let e, let reading):
                        let snappedStart = snapUTF16Offset(block.text, offset: s)
                        let cs = max(snappedStart, start)
                        let ce = min(snapUTF16Offset(block.text, offset: e), end)
                        if cs < ce && snappedStart >= start {
                            clipped.append(.ruby(start: cs - start, end: ce - start, reading: reading))
                        }
                    case .link(let s, let e, let target):
                        let cs = max(snapUTF16Offset(block.text, offset: s), start)
                        let ce = min(snapUTF16Offset(block.text, offset: e), end)
                        if cs < ce { clipped.append(.link(start: cs - start, end: ce - start, target: target)) }
                    case .image(let s, _, let imageIndex, let alt, let link):
                        let snapped = snapUTF16Offset(block.text, offset: s)
                        if snapped >= start && (snapped < end || (end == blockLength && snapped == end)) {
                            clipped.append(.image(start: snapped - start, end: snapped - start, image: imageIndex, alt: alt, link: link))
                        }
                    }
                }
                out.append(NormalizedExcerpt(text: text, marks: clipped))
            }
        }
        return out
    }

    private static func columnCount(
        mode: BookEditionViewMode,
        preferences: BookReaderPreferences,
        viewport: BookViewportMetrics
    ) -> Int {
        let allowsTwo = TaiyakuBookPolicy.allowsTwoColumnOnWideScreens(mode: mode, layoutMode: preferences.layoutMode)
        let isWide = viewport.width.isFinite && viewport.width >= TaiyakuBookPolicy.wideViewportMinWidth
        return allowsTwo && preferences.twoColumnOnWideScreens && isWide ? 2 : 1
    }

    static func makePageGeometry(
        mode: BookEditionViewMode,
        preferences: BookReaderPreferences,
        viewport: BookViewportMetrics,
        isVertical: Bool
    ) -> BookPageGeometry {
        let effectiveVertical = (mode == .oneEdition) && isVertical
        let margin = Double(preferences.marginSize.horizontalPaddingPX)
        let columns = columnCount(mode: mode, preferences: preferences, viewport: viewport)
        let width = "\(format2(viewport.width))px"
        let height = "\(format2(viewport.height))px"
        let columnGap = "\(format2(margin * 2.0))px"
        var html: [String: String] = [:]
        var body = [
            "padding-top": "\(format2(viewport.topInset))px",
            "padding-right": "\(format2(margin))px",
            "padding-bottom": "\(format2(viewport.bottomInset))px",
            "padding-left": "\(format2(margin))px",
        ]

        switch (effectiveVertical, preferences.layoutMode) {
        case (false, .paged):
            let columnWidth = columns == 2
                ? (viewport.width - (margin * 4.0)) / 2.0
                : viewport.width - (margin * 2.0)
            html["height"] = height
            body["height"] = height
            body["width"] = width
            body["column-width"] = "\(format2(max(columnWidth, 120)))px"
            body["column-gap"] = columnGap
        case (false, .scroll):
            let isSideBySide = TaiyakuBookPolicy.usesSideBySideColumns(mode: mode, viewportWidth: viewport.width)
            body["max-width"] = isSideBySide ? "1280px" : "740px"
        case (true, .paged):
            html["height"] = height
            html["width"] = width
            body["height"] = height
            body["width"] = "\(format2(columns == 2 ? viewport.width / 2.0 : viewport.width))px"
            body["column-gap"] = columnGap
        case (true, .scroll):
            html["height"] = height
            body["height"] = height
        }

        let bodyWidth = effectiveVertical && preferences.layoutMode == .paged && columns == 2
            ? viewport.width / 2.0
            : viewport.width
        let maxPictureWidth = "\(format2(max(bodyWidth - margin * 2.0, 120)))px"
        let maxPictureHeight = "\(format2(max(viewport.height - viewport.topInset - viewport.bottomInset - 16, 120)))px"
        let figures = effectiveVertical
            ? ["--figure-max-block": maxPictureWidth, "--figure-max-inline": maxPictureHeight]
            : ["--figure-max-block": maxPictureHeight]
        return BookPageGeometry(html: html, body: body, figures: figures)
    }

    /// Important, as in the bridge's `setGeometry`, so that no rule of the stylesheet stands above it.
    private static func styleAttribute(_ declarations: [String: String]) -> String {
        guard !declarations.isEmpty else { return "" }
        let list = declarations.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value) !important" }
        return " style=\"\(escapeHTML(list.joined(separator: "; ")))\""
    }

    /// What of the page's layout is the same at every size and with all margins.
    private static func makeLayoutCSS(layoutMode: BookLayoutMode, isVertical: Bool) -> String {
        switch (isVertical, layoutMode) {
        case (false, .paged):
            return """
            html, body {
              writing-mode: horizontal-tb !important;
              -webkit-writing-mode: horizontal-tb !important;
            }
            html {
              margin: 0 !important;
              padding: 0 !important;
              overflow-y: hidden !important;
              position: relative !important;
              -webkit-text-size-adjust: none !important;
            }
            body {
              box-sizing: border-box !important;
              margin: 0 !important;
              column-fill: auto !important;
              overflow-wrap: break-word !important;
            }
            """
        case (false, .scroll):
            return """
            html, body {
              writing-mode: horizontal-tb !important;
              -webkit-writing-mode: horizontal-tb !important;
            }
            html {
              height: auto !important;
              width: 100% !important;
              margin: 0 !important;
              padding: 0 !important;
              overflow-x: hidden !important;
              -webkit-text-size-adjust: none !important;
            }
            body {
              box-sizing: border-box !important;
              margin: 0 auto !important;
              width: 100% !important;
              height: auto !important;
              column-width: auto !important;
              -webkit-column-width: auto !important;
              column-count: auto !important;
              overflow-wrap: break-word !important;
            }
            """
        case (true, .paged):
            return """
            html {
              writing-mode: vertical-rl !important;
              -webkit-writing-mode: vertical-rl !important;
              text-orientation: mixed !important;
              -webkit-text-orientation: mixed !important;
              margin: 0 !important;
              padding: 0 !important;
              overflow-y: hidden !important;
              position: relative !important;
              -webkit-text-size-adjust: none !important;
            }
            body {
              writing-mode: vertical-rl !important;
              -webkit-writing-mode: vertical-rl !important;
              box-sizing: border-box !important;
              margin: 0 !important;
              -webkit-column-axis: horizontal !important;
              column-count: 1 !important;
              -webkit-column-count: 1 !important;
              column-fill: auto !important;
              overflow-wrap: break-word !important;
            }
            """
        case (true, .scroll):
            return """
            html {
              writing-mode: vertical-rl !important;
              -webkit-writing-mode: vertical-rl !important;
              text-orientation: mixed !important;
              -webkit-text-orientation: mixed !important;
              margin: 0 !important;
              padding: 0 !important;
              overflow-y: hidden !important;
              -webkit-text-size-adjust: none !important;
            }
            body {
              writing-mode: vertical-rl !important;
              -webkit-writing-mode: vertical-rl !important;
              box-sizing: border-box !important;
              margin: 0 !important;
              width: auto !important;
              max-width: none !important;
              column-width: auto !important;
              -webkit-column-width: auto !important;
              column-count: auto !important;
              -webkit-column-count: auto !important;
              overflow-wrap: break-word !important;
            }
            """
        }
    }

    private static func groupFigures(_ figures: [TaiyakuBookFigure]) -> [Int: [TaiyakuBookFigure]] {
        var grouped: [Int: [TaiyakuBookFigure]] = [:]
        for figure in figures {
            grouped[figure.before, default: []].append(figure)
        }
        return grouped
    }

    private static func bookImageURL(
        schemeHost: String,
        editionKey: String,
        imageIndex: Int
    ) -> String {
        let host = sanitizeHost(schemeHost)
        let encodedEdition = editionKey.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? "edition"
        return "\(scheme)://\(host)/image/\(encodedEdition)/\(max(0, imageIndex))"
    }

    private static func sanitizeHost(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            (0x30...0x39).contains(scalar.value)
                || (0x41...0x5A).contains(scalar.value)
                || (0x61...0x7A).contains(scalar.value)
                || scalar == "-"
                || scalar == "."
        }
        let cleaned = String(String.UnicodeScalarView(filtered))
        return cleaned.isEmpty ? "book" : cleaned
    }

    private static func isSafeExternalURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased()
        else {
            return false
        }
        return scheme == "http" || scheme == "https"
    }

    private static func languageAttribute(_ language: String?) -> String {
        guard let language, !language.isEmpty else { return "" }
        return " lang=\"\(escapeHTML(language))\""
    }

    private static func snapUTF16Offset(_ text: String, offset: Int) -> Int {
        let utf16 = text.utf16
        let clamped = max(0, min(offset, utf16.count))
        let rawIndex = utf16.index(utf16.startIndex, offsetBy: clamped)
        if let scalarIndex = rawIndex.samePosition(in: text.unicodeScalars) {
            return utf16.distance(from: utf16.startIndex, to: scalarIndex.samePosition(in: utf16) ?? rawIndex)
        }
        if clamped > 0 {
            let prev = utf16.index(before: rawIndex)
            if let scalarIndex = prev.samePosition(in: text.unicodeScalars) {
                return utf16.distance(from: utf16.startIndex, to: scalarIndex.samePosition(in: utf16) ?? prev)
            }
        }
        return 0
    }

    private static func sliceUTF16(_ text: String, from: Int, to: Int) -> String {
        let start = scalarIndex(text, utf16Offset: from)
        let end = scalarIndex(text, utf16Offset: to)
        guard start < end else { return "" }
        return String(text.unicodeScalars[start..<end])
    }

    private static func scalarIndex(_ text: String, utf16Offset: Int) -> String.Index {
        let utf16 = text.utf16
        let clamped = max(0, min(utf16Offset, utf16.count))
        let rawIndex = utf16.index(utf16.startIndex, offsetBy: clamped)
        if let scalarIndex = rawIndex.samePosition(in: text.unicodeScalars) {
            return scalarIndex
        }
        if clamped > 0 {
            let prev = utf16.index(before: rawIndex)
            if let scalarIndex = prev.samePosition(in: text.unicodeScalars) {
                return scalarIndex
            }
        }
        return text.unicodeScalars.startIndex
    }

    private static func escapeHTML(_ raw: String) -> String {
        var escaped = raw.replacingOccurrences(of: "&", with: "&amp;")
        escaped = escaped.replacingOccurrences(of: "<", with: "&lt;")
        escaped = escaped.replacingOccurrences(of: ">", with: "&gt;")
        escaped = escaped.replacingOccurrences(of: "\"", with: "&quot;")
        return escaped
    }

    private static func finiteClamp(
        _ value: Double,
        range: ClosedRange<Double>,
        fallback: Double
    ) -> Double {
        value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
    }

    private static func format1(_ value: Double) -> String {
        let safe = value.isFinite ? value : 0
        return String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), safe)
    }

    private static func format2(_ value: Double) -> String {
        let safe = value.isFinite ? value : 0
        return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), safe)
    }

    private static func formatRatio(_ value: Double) -> String {
        let safe = value.isFinite && value > 0 ? value : 1
        return String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), safe)
    }
}
