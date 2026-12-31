import CoreGraphics
import Foundation
import CoreModels
#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign
import UIKit
#endif

/// Viewport geometry fed into CSS pagination and safe-area padding generation.
public struct BookViewportMetrics: Sendable, Equatable, Hashable {
    public let width: Double
    public let height: Double
    public let topInset: Double
    public let bottomInset: Double
    /// From the bottom edge of the screen to the top of the reading line; 0 when the line is hidden.
    public let readingLineReserve: Double
    public let windowFillsScreen: Bool

    public init(
        width: Double,
        height: Double,
        topInset: Double = 52,
        bottomInset: Double = 44,
        readingLineReserve: Double = 0,
        windowFillsScreen: Bool = true
    ) {
        self.width = width.isFinite ? max(width, 200) : 200
        self.height = height.isFinite ? max(height, 200) : 200
        self.topInset = topInset.isFinite ? max(topInset, 16) : 52
        self.bottomInset = bottomInset.isFinite ? max(bottomInset, 16) : 44
        self.readingLineReserve = readingLineReserve.isFinite ? max(readingLineReserve, 0) : 0
        self.windowFillsScreen = windowFillsScreen
    }

    /// Resolves CSS pagination metrics from the current viewport bounds and safe-area insets.
    /// While the viewport height stays within 1pt of `previous`, its top inset is kept unless the
    /// window started or stopped filling its screen, and its bottom inset unless the reading line
    /// changed, so toggling the HUD, status bar, home indicator, or a horizontal side panel never
    /// shifts or reflows the reading text.
    public static func resolve(
        width: Double,
        height: Double,
        safeAreaTop: Double,
        safeAreaBottom: Double,
        readingLineReserve: Double,
        windowFillsScreen: Bool,
        previous: BookViewportMetrics?
    ) -> BookViewportMetrics {
        let sanitizedWidth = width.isFinite ? max(width, 200) : 200
        let sanitizedHeight = height.isFinite ? max(height, 200) : 200
        let sanitizedTop = safeAreaTop.isFinite ? max(safeAreaTop, 0) : 0
        let sanitizedBottom = safeAreaBottom.isFinite ? max(safeAreaBottom, 0) : 0
        let reserve = readingLineReserve.isFinite ? max(readingLineReserve, 0) : 0
        // Only a camera cutout is taller than 40pt, so the status bar that comes with the menu
        // cannot move the top of the page.
        // iPadOS draws window controls in the top left corner of a window smaller than its screen.
        var topPad = sanitizedTop > 40 ? sanitizedTop + 4 : (windowFillsScreen ? 16 : 40)
        // A safe area over 30pt is a phone in portrait, whose rounded corners need the room.
        var bottomPad = reserve > 0 ? reserve + 10 : (sanitizedBottom > 30 ? sanitizedBottom : 16)
        if let previous, abs(previous.height - sanitizedHeight) <= 1.0 {
            if previous.windowFillsScreen == windowFillsScreen {
                topPad = previous.topInset
            }
            if previous.readingLineReserve == reserve {
                bottomPad = previous.bottomInset
            }
        }
        return BookViewportMetrics(
            width: sanitizedWidth,
            height: sanitizedHeight,
            topInset: topPad,
            bottomInset: bottomPad,
            readingLineReserve: reserve,
            windowFillsScreen: windowFillsScreen
        )
    }
}

#if canImport(UIKit)
extension BookViewportMetrics {
    /// Whether the window holding `view` covers its screen, in either orientation. The window is
    /// what counts: a docked side panel narrows the view alone. An iPhone's window always does.
    @MainActor
    static func windowFillsScreen(_ view: UIView) -> Bool {
        guard view.traitCollection.userInterfaceIdiom == .pad, let window = view.window else { return true }
        let size = window.bounds.size
        let screen = window.screen.bounds.size
        let matches = { (width: CGFloat, height: CGFloat) in
            abs(size.width - width) <= 1 && abs(size.height - height) <= 1
        }
        return matches(screen.width, screen.height) || matches(screen.height, screen.width)
    }

    /// The room the reading line takes at the bottom of a view with these traits.
    @MainActor
    static func readingLineReserve(shown: Bool, traits: UITraitCollection) -> Double {
        guard shown else { return 0 }
        let isPadLayout = TaiyakuChromeMetrics.usesPadLayout(
            isRegularWidth: traits.horizontalSizeClass == .regular,
            isRegularHeight: traits.verticalSizeClass == .regular
        )
        let textSize = min(traits.preferredContentSizeCategory, UIContentSizeCategory(ReadingLine.largestTypeSize))
        let lineHeight = UIFont.preferredFont(
            forTextStyle: .caption1,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: textSize)
        ).lineHeight
        return Double(
            TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: isPadLayout)
                + TaiyakuChromeMetrics.hudBottomPadding
                + lineHeight.rounded(.up)
        )
    }
}
#endif

/// Pure-Swift stylesheet, bridge script, and zero-FOUC HTML injector for the EPUB reader.
public enum BookThemeCSSGenerator {
    public static let styleElementID = "taiyaku-reader-style"
    static let noScriptElementName = "taiyaku-noscript"
    public static let searchHitClassName = "taiyaku-search-hit"
    public static let uprightClassName = "taiyaku-upright"
    public static let twoColumnMinWidth: Double = 760.0

    /// Returns `2` on wide viewports when paged and two-column spread is enabled, otherwise `1`.
    public static func columnCount(
        for preferences: BookReaderPreferences,
        viewportWidth: Double
    ) -> Int {
        guard preferences.layoutMode == .paged,
              preferences.twoColumnOnWideScreens,
              viewportWidth.isFinite,
              viewportWidth >= twoColumnMinWidth
        else {
            return 1
        }
        return 2
    }

    /// Returns whether two preference snapshots produce identical chapter CSS and pagination
    /// layout (ignoring `pageTransition`, which only controls transition animations).
    public static func hasMatchingLayoutPreferences(
        _ lhs: BookReaderPreferences,
        _ rhs: BookReaderPreferences
    ) -> Bool {
        lhs.theme == rhs.theme
            && lhs.fontFamily == rhs.fontFamily
            && lhs.fontSize == rhs.fontSize
            && lhs.lineSpacing == rhs.lineSpacing
            && lhs.marginSize == rhs.marginSize
            && lhs.textAlignment == rhs.textAlignment
            && lhs.layoutMode == rhs.layoutMode
            && lhs.twoColumnOnWideScreens == rhs.twoColumnOnWideScreens
            && lhs.overridePublisherColors == rhs.overridePublisherColors
            && lhs.writingDirection == rhs.writingDirection
            && lhs.showFurigana == rhs.showFurigana
            && lhs.showsReadingLine == rhs.showsReadingLine
    }

    /// Generates the complete CSS stylesheet for the active reader preferences and viewport geometry.
    public static func makeCSS(
        preferences: BookReaderPreferences,
        metrics: BookViewportMetrics,
        isVertical: Bool = false
    ) -> String {
        let theme = preferences.theme
        let safeFontSize = finiteClamp(preferences.fontSize, range: BookReaderPreferences.fontSizeRange, fallback: 18.0)
        let safeLineSpacing = finiteClamp(preferences.lineSpacing, range: BookReaderPreferences.lineSpacingRange, fallback: 1.5)
        let fontSizeStr = format1(safeFontSize)
        let lineSpacingStr = format2(safeLineSpacing)

        let layoutCSS = makeLayoutCSS(
            preferences: preferences,
            metrics: metrics,
            isVertical: isVertical
        )

        let fontCSS: String
        if let stack = preferences.fontFamily.cssFontFamily {
            fontCSS = """
            body, p, div, span, li, blockquote, dd, dt, h1, h2, h3, h4, h5, h6 {
              font-family: \(stack) !important;
            }
            """
        } else {
            fontCSS = ""
        }

        let alignmentCSS: String
        switch preferences.textAlignment {
        case .publisher:
            alignmentCSS = ""
        case .leading:
            alignmentCSS = """
            p, li, dd, blockquote {
              text-align: start !important;
              -webkit-hyphens: manual !important;
              hyphens: manual !important;
            }
            """
        case .justified:
            alignmentCSS = """
            p, li, dd, blockquote {
              text-align: justify !important;
              -webkit-hyphens: auto !important;
              hyphens: auto !important;
            }
            """
        }

        let colorOverrideCSS: String
        if preferences.overridePublisherColors {
            let darkMediaRule = theme.isDark
                ? "img { filter: brightness(0.92); }"
                : ""
            colorOverrideCSS = """
            html, body {
              background-color: \(theme.backgroundHex) !important;
              color: \(theme.textHex) !important;
            }
            body *:not(a):not(a *):not(svg):not(svg *):not(mark.\(searchHitClassName)):not(mark.\(searchHitClassName) *) {
              color: \(theme.textHex) !important;
              background-color: transparent !important;
              border-color: \(theme.subtleSurfaceHex) !important;
            }
            a, a * {
              color: \(theme.linkHex) !important;
              text-decoration-color: \(theme.linkHex) !important;
            }
            blockquote, pre, code {
              background-color: \(theme.subtleSurfaceHex) !important;
            }
            hr {
              border: 0 !important;
              border-block-start: 1px solid \(theme.subtleSurfaceHex) !important;
            }
            \(darkMediaRule)
            """
        } else {
            colorOverrideCSS = """
            html, body {
              background-color: \(theme.backgroundHex) !important;
              color: \(theme.textHex) !important;
            }
            a {
              color: \(theme.linkHex);
            }
            """
        }

        let searchHighlightBG = theme.isDark
            ? "rgba(232, 168, 72, 0.38)"
            : "rgba(255, 204, 64, 0.45)"
        let searchHighlightFG = theme.isDark ? "#FFFFFF" : "#1A1A1A"
        let searchHighlightCSS = """
        mark.\(searchHitClassName) {
          background-color: \(searchHighlightBG) !important;
          color: \(searchHighlightFG) !important;
          border-radius: 2px;
          padding: 0;
        }
        """

        let rubyHideCSS = preferences.showFurigana
            ? ""
            : "\nruby rt, ruby rp { display: none !important; }"

        return """
        \(layoutCSS)
        \(colorOverrideCSS)
        \(searchHighlightCSS)
        html, body {
          font-size: \(fontSizeStr)px !important;
          line-height: \(lineSpacingStr) !important;
          -webkit-font-smoothing: antialiased !important;
        }
        p, li, blockquote, dd, dt {
          line-height: \(lineSpacingStr) !important;
        }
        h1, h2, h3, h4, h5, h6 {
          break-after: avoid !important;
          -webkit-column-break-after: avoid !important;
        }
        pre, code {
          white-space: pre-wrap !important;
          overflow-wrap: break-word !important;
        }
        \(noScriptElementName) {
          display: block;
        }
        ruby rt {
          line-height: 1.0 !important;
          -webkit-user-select: none !important;
          user-select: none !important;
        }\(rubyHideCSS)
        .\(uprightClassName) {
          text-combine-upright: all !important;
          -webkit-text-combine: horizontal !important;
        }
        ::selection {
          background-color: \(theme.linkHex)38 !important;
        }
        \(fontCSS)
        \(alignmentCSS)
        """
    }

    private static func makeLayoutCSS(
        preferences: BookReaderPreferences,
        metrics: BookViewportMetrics,
        isVertical: Bool
    ) -> String {
        let margin = Double(preferences.marginSize.horizontalPaddingPX)
        let columns = columnCount(for: preferences, viewportWidth: metrics.width)
        let widthStr = format2(metrics.width)
        let heightStr = format2(metrics.height)
        let topPad = format2(metrics.topInset)
        let bottomPad = format2(metrics.bottomInset)
        let marginStr = format2(margin)
        let maxMediaHeight = format2(max(metrics.height - metrics.topInset - metrics.bottomInset - 16, 120))

        switch (isVertical, preferences.layoutMode) {
        case (false, .paged):
            let colGap = margin * 2.0
            let colWidth: Double
            if columns == 2 {
                colWidth = max((metrics.width - (margin * 4.0)) / 2.0, 120)
            } else {
                colWidth = max(metrics.width - (margin * 2.0), 120)
            }
            return """
            html, body {
              writing-mode: horizontal-tb !important;
              -webkit-writing-mode: horizontal-tb !important;
            }
            html {
              height: \(heightStr)px !important;
              margin: 0 !important;
              padding: 0 !important;
              overflow-y: hidden !important;
              position: relative !important;
              -webkit-text-size-adjust: none !important;
            }
            body {
              box-sizing: border-box !important;
              margin: 0 !important;
              padding: \(topPad)px \(marginStr)px \(bottomPad)px \(marginStr)px !important;
              height: \(heightStr)px !important;
              width: \(widthStr)px !important;
              column-width: \(format2(colWidth))px !important;
              -webkit-column-width: \(format2(colWidth))px !important;
              column-gap: \(format2(colGap))px !important;
              -webkit-column-gap: \(format2(colGap))px !important;
              column-fill: auto !important;
              overflow-wrap: break-word !important;
              word-wrap: break-word !important;
            }
            img, svg, figure, video {
              max-width: 100% !important;
              max-height: \(maxMediaHeight)px !important;
              height: auto !important;
              width: auto !important;
              object-fit: contain !important;
              break-inside: avoid !important;
              -webkit-column-break-inside: avoid !important;
            }
            .taiyaku-spine-media {
              display: flex !important;
              align-items: center !important;
              justify-content: center !important;
              width: 100% !important;
              height: \(maxMediaHeight)px !important;
            }
            .taiyaku-spine-media svg {
              width: 100% !important;
              height: 100% !important;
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
              padding: \(topPad)px \(marginStr)px \(bottomPad)px \(marginStr)px !important;
              max-width: 740px !important;
              width: 100% !important;
              height: auto !important;
              column-width: auto !important;
              -webkit-column-width: auto !important;
              column-count: auto !important;
              overflow-wrap: break-word !important;
              word-wrap: break-word !important;
            }
            img, svg, figure, video {
              max-width: 100% !important;
              height: auto !important;
              object-fit: contain !important;
            }
            .taiyaku-spine-media {
              display: flex !important;
              align-items: center !important;
              justify-content: center !important;
              width: 100% !important;
            }
            .taiyaku-spine-media svg {
              width: 100% !important;
              height: auto !important;
            }
            """
        case (true, .paged):
            let bodyWidth = columns == 2 ? (metrics.width / 2.0) : metrics.width
            let colGap = margin * 2.0
            let maxMediaWidth = format2(max(bodyWidth - (margin * 2.0), 120))
            return """
            html {
              writing-mode: vertical-rl !important;
              -webkit-writing-mode: vertical-rl !important;
              text-orientation: mixed !important;
              -webkit-text-orientation: mixed !important;
              height: \(heightStr)px !important;
              width: \(widthStr)px !important;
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
              padding: \(topPad)px \(marginStr)px \(bottomPad)px \(marginStr)px !important;
              height: \(heightStr)px !important;
              width: \(format2(bodyWidth))px !important;
              -webkit-column-axis: horizontal !important;
              column-count: 1 !important;
              -webkit-column-count: 1 !important;
              column-gap: \(format2(colGap))px !important;
              -webkit-column-gap: \(format2(colGap))px !important;
              column-fill: auto !important;
              overflow-wrap: break-word !important;
              word-wrap: break-word !important;
            }
            img, svg, figure, video {
              max-block-size: \(maxMediaWidth)px !important;
              max-inline-size: \(maxMediaHeight)px !important;
              width: auto !important;
              height: auto !important;
              object-fit: contain !important;
              break-inside: avoid !important;
              -webkit-column-break-inside: avoid !important;
            }
            .taiyaku-spine-media {
              display: flex !important;
              align-items: center !important;
              justify-content: center !important;
              max-block-size: \(maxMediaWidth)px !important;
              max-inline-size: \(maxMediaHeight)px !important;
              width: \(maxMediaWidth)px !important;
              height: \(maxMediaHeight)px !important;
            }
            .taiyaku-spine-media svg {
              width: 100% !important;
              height: 100% !important;
            }
            """
        case (true, .scroll):
            return """
            html {
              writing-mode: vertical-rl !important;
              -webkit-writing-mode: vertical-rl !important;
              text-orientation: mixed !important;
              -webkit-text-orientation: mixed !important;
              height: \(heightStr)px !important;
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
              padding: \(topPad)px \(marginStr)px \(bottomPad)px \(marginStr)px !important;
              height: \(heightStr)px !important;
              width: auto !important;
              max-width: none !important;
              column-width: auto !important;
              -webkit-column-width: auto !important;
              column-count: auto !important;
              -webkit-column-count: auto !important;
              overflow-wrap: break-word !important;
              word-wrap: break-word !important;
            }
            img, svg, figure, video {
              max-inline-size: \(maxMediaHeight)px !important;
              max-block-size: 100% !important;
              width: auto !important;
              height: auto !important;
              object-fit: contain !important;
            }
            .taiyaku-spine-media {
              display: flex !important;
              align-items: center !important;
              justify-content: center !important;
              max-inline-size: \(maxMediaHeight)px !important;
              height: \(maxMediaHeight)px !important;
              width: auto !important;
            }
            .taiyaku-spine-media svg {
              width: auto !important;
              height: 100% !important;
            }
            """
        }
    }

    /// Lightweight JavaScript bridge for pagination math, axis-aware vertical/RTL scrolling,
    /// anchor-preserving live reflow, tate-chu-yoko upright numbers, and link-safe tap reporting.
    public static func makeBridgeScript(
        viewportWidth: Double,
        viewportHeight: Double = 800,
        isPaged: Bool,
        isVertical: Bool = false
    ) -> String {
        let safeWidth = viewportWidth.isFinite ? max(viewportWidth, 200) : 200
        let safeHeight = viewportHeight.isFinite ? max(viewportHeight, 200) : 200
        let widthStr = format2(safeWidth)
        let heightStr = format2(safeHeight)
        let pagedLiteral = isPaged ? "true" : "false"
        let verticalLiteral = isVertical ? "true" : "false"
        return """
        (function() {
          // An element with this id answers to the same name on window without being the bridge.
          if (Object.prototype.hasOwnProperty.call(window, '__taiyakuReader')) { return; }
          var state = {
            viewportWidth: \(widthStr),
            viewportHeight: \(heightStr),
            isPaged: \(pagedLiteral),
            isVertical: \(verticalLiteral)
          };

          function post(type, payload) {
            try {
              var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.taiyakuBook;
              if (handler) {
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

          function isDocumentRTL() {
            if (state.isVertical) { return true; }
            if (typeof window.getComputedStyle !== 'function') { return false; }
            var bodyDir = document.body ? window.getComputedStyle(document.body).direction : '';
            if (bodyDir) { return bodyDir === 'rtl'; }
            var rootDir = document.documentElement ? window.getComputedStyle(document.documentElement).direction : '';
            return rootDir === 'rtl';
          }

          function makeAxis() {
            var w = getViewportWidth();
            var h = getViewportHeight();
            var isPaged = !!state.isPaged;
            var isVertical = !!state.isVertical;
            var isRTL = isVertical || isDocumentRTL();
            // Horizontal RTL scrolls top-to-bottom in Scroll layout and right-to-left in Paged layout.
            var isRTLAxis = isVertical || (isPaged && isRTL);

            return {
              isPaged: isPaged,
              isVertical: isVertical,
              isRTL: isRTL,
              isRTLAxis: isRTLAxis,
              w: w,
              h: h,
              // How much of the chapter the screen shows, along the way it is read.
              extent: (isPaged || isVertical) ? w : h,
              readingOffset: function() {
                if (isRTLAxis) { return Math.max(0, -getScrollX()); }
                return isPaged ? Math.max(0, getScrollX()) : Math.max(0, getScrollY());
              },
              maxScroll: function() {
                if (isPaged) {
                  var sw = getDocScrollWidth(w);
                  var pages = Math.max(1, Math.ceil((sw - 2) / w));
                  return Math.max(0, (pages - 1) * w);
                }
                return isVertical
                  ? Math.max(0, getDocScrollWidth(w) - w)
                  : Math.max(0, getDocScrollHeight() - h);
              },
              scrollToOffset: function(d) {
                var val = Math.max(0, Number(d) || 0);
                if (isRTLAxis) {
                  if (!isPaged) {
                    var maxScrollX = Math.max(0, getDocScrollWidth(w) - w);
                    val = Math.min(maxScrollX, val);
                  }
                  window.scrollTo(val === 0 ? 0 : -val, 0);
                } else if (isPaged) {
                  window.scrollTo(val, 0);
                } else {
                  window.scrollTo(0, val);
                }
              },
              elementStart: function(rect) {
                if (isRTLAxis) { return w - rect.right - getScrollX(); }
                return isPaged ? (rect.left + getScrollX()) : (rect.top + getScrollY());
              },
              elementEnd: function(rect) {
                if (isRTLAxis) { return w - rect.left - getScrollX(); }
                return isPaged ? (rect.right + getScrollX()) : (rect.bottom + getScrollY());
              },
              pageAt: function(start) {
                return Math.max(0, Math.floor((start + 4) / w));
              },
              pagedTarget: function(start, pageCount) {
                return Math.min(pageCount - 1, this.pageAt(start)) * w;
              },
              fragmentScrollTarget: function(start, pageCount) {
                if (isPaged) { return this.pagedTarget(start, pageCount); }
                return Math.max(0, start - (isVertical ? 48 : 52));
              },
              searchHitScrollTarget: function(start, pageCount) {
                if (isPaged) { return this.pagedTarget(start, pageCount); }
                return Math.max(0, start - (isVertical ? w : h) * 0.3);
              }
            };
          }

          function removeElementById(id) {
            var existing = document.getElementById(id);
            if (existing && existing.parentNode) {
              existing.parentNode.removeChild(existing);
            }
          }

          function syncPagedWidth() {
            var body = document.body;
            var root = document.documentElement;
            if (!body || !root) { return 1; }
            var ax = makeAxis();
            removeElementById('taiyaku-col-pad');
            removeElementById('taiyaku-rtl-end');
            if (!ax.isPaged) {
              return 1;
            }
            var sw = getDocScrollWidth(ax.w);
            var pages = Math.max(1, Math.ceil((sw - 2) / ax.w));
            if (ax.isRTLAxis) {
              if (pages > 1) {
                var sentinel = document.createElementNS
                  ? document.createElementNS('http://www.w3.org/1999/xhtml', 'div')
                  : document.createElement('div');
                sentinel.setAttribute('id', 'taiyaku-rtl-end');
                sentinel.setAttribute('aria-hidden', 'true');
                sentinel.style.cssText = 'position:absolute;top:0;left:' + (-(pages - 1) * ax.w) + 'px;width:1px;height:1px;pointer-events:none;visibility:hidden;';
                root.appendChild(sentinel);
              }
              return pages;
            }
            // In 2-column LTR mode, an odd column count leaves the last spread ~half-width,
            // preventing UIScrollView from snapping cleanly to the final page. Adding a
            // trailing column break inside body balances the spread without altering <html>.
            if ((pages * ax.w) - sw > ax.w * 0.25) {
              var pad = document.createElementNS
                ? document.createElementNS('http://www.w3.org/1999/xhtml', 'div')
                : document.createElement('div');
              pad.setAttribute('id', 'taiyaku-col-pad');
              pad.setAttribute('aria-hidden', 'true');
              pad.style.cssText = 'break-before:column;-webkit-column-break-before:always;width:1px;height:1px;margin:0;padding:0;visibility:hidden;pointer-events:none;';
              body.appendChild(pad);
            }
            return pages;
          }

          function computeMetrics() {
            var ax = makeAxis();
            if (!ax.isPaged) {
              var maxScroll = ax.maxScroll();
              var cur = ax.readingOffset();
              var frac = maxScroll > 0 ? Math.min(1, Math.max(0, cur / maxScroll)) : 0;
              var reportedSW = ax.isVertical ? getDocScrollWidth(ax.w) : ax.w;
              return { pageCount: 1, currentPage: 0, progress: frac, scrollWidth: reportedSW, maxScroll: maxScroll, isRTL: ax.isRTL };
            }
            var sw = getDocScrollWidth(ax.w);
            // Allow 2px tolerance so subpixel rounding never produces a phantom trailing page.
            var pages = Math.max(1, Math.ceil((sw - 2) / ax.w));
            var curOffset = ax.readingOffset();
            var page = Math.min(pages - 1, Math.max(0, Math.round(curOffset / ax.w)));
            var progress = pages > 1 ? page / (pages - 1) : 0;
            return { pageCount: pages, currentPage: page, progress: progress, scrollWidth: pages * ax.w, isRTL: ax.isRTL };
          }

          // Visits the text of the chapter in order, each piece with the number of characters before it, until
          // a visit returns something.
          function visitText(visit) {
            var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
            var before = 0;
            var node;
            while ((node = walker.nextNode())) {
              var found = visit(node, before);
              if (found) { return found; }
              before += node.nodeValue.length;
            }
            return null;
          }

          function firstRect(rects) {
            for (var i = 0; i < rects.length; i++) {
              if (rects[i].width > 0 || rects[i].height > 0) { return rects[i]; }
            }
            return null;
          }

          // The rectangle of the first character at or after `index` that is laid out. Most spaces between
          // lines and paragraphs are not.
          function characterRect(node, index) {
            var range = new Range();
            for (var i = index; i < node.nodeValue.length; i++) {
              range.setStart(node, i);
              range.setEnd(node, i + 1);
              var rect = firstRect(range.getClientRects());
              if (rect) { return rect; }
            }
            return null;
          }

          // The part of a piece of text, or of an element, that the screen can show.
          function extentOf(rects, ax) {
            var start = Infinity;
            var end = -Infinity;
            for (var i = 0; i < rects.length; i++) {
              if (rects[i].width === 0 && rects[i].height === 0) { continue; }
              start = Math.min(start, ax.elementStart(rects[i]));
              end = Math.max(end, ax.elementEnd(rects[i]));
            }
            return start < end ? { start: start, end: end } : null;
          }

          // Whether something that starts at `start` is on the screen that starts at `from`.
          function startsOnScreen(start, from, ax) {
            return ax.isPaged
              ? ax.pageAt(start) * ax.w === from
              : (start >= from - 1 && start < from + ax.extent);
          }

          function firstTextOnScreen(from, ax) {
            return visitText(function(node, before) {
              var text = node.nodeValue;
              if (!/\\S/.test(text) || searchNodeAncestorState(node).skip) { return null; }
              var whole = new Range();
              whole.setStart(node, 0);
              whole.setEnd(node, text.length);
              var extent = extentOf(whole.getClientRects(), ax);
              if (!extent || extent.end <= from || extent.start >= from + ax.extent) { return null; }
              var low = 0;
              var high = text.length;
              while (low < high) {
                var middle = (low + high) >> 1;
                var rect = characterRect(node, middle);
                var start = rect ? ax.elementStart(rect) : Infinity;
                if (ax.isPaged ? ax.pageAt(start) * ax.w >= from : start >= from - 1) {
                  high = middle;
                } else {
                  low = middle + 1;
                }
              }
              var first = characterRect(node, low);
              if (!first || !startsOnScreen(ax.elementStart(first), from, ax)) { return null; }
              return { node: node, character: before + low, distance: ax.elementStart(first) - from };
            });
          }

          function allPictures() {
            return document.body.querySelectorAll('img, svg, video');
          }

          function firstPictureOnScreen(from, ax) {
            var pictures = allPictures();
            for (var i = 0; i < pictures.length; i++) {
              var extent = extentOf(pictures[i].getClientRects(), ax);
              if (!extent) { continue; }
              var isCut = !ax.isPaged && extent.start < from && extent.end > from + 4;
              if (isCut || startsOnScreen(extent.start, from, ax)) {
                return {
                  picture: pictures[i],
                  share: isCut ? (from - extent.start) / (extent.end - extent.start) : 0,
                  distance: Math.max(0, extent.start - from)
                };
              }
            }
            return null;
          }

          function searchHitOnScreen(from, ax) {
            var hits = document.body.querySelectorAll('mark.\(searchHitClassName)');
            for (var i = 0; i < hits.length; i++) {
              var rect = firstRect(hits[i].getClientRects());
              if (rect && startsOnScreen(ax.elementStart(rect), from, ax)) {
                return visitText(function(node, before) {
                  return hits[i].contains(node)
                    ? { character: before, distance: ax.elementStart(rect) - from }
                    : null;
                });
              }
            }
            return null;
          }

          // Where the screen starts that the reader is at, or is on the way to: the number of a page, or an offset.
          function screenStart(position, ax) {
            if (typeof position === 'number') { return ax.isPaged ? position * ax.w : position; }
            return ax.isPaged ? computeMetrics().currentPage * ax.w : ax.readingOffset();
          }

          // What the reader is looking at: a search match, or the first thing on the screen. Text is known by
          // the number of characters before it, which holds when the marks of a search and upright numbers
          // split the text or join it, and which gives a paragraph longer than a page a place on each page.
          function captureAnchor(position) {
            var ax = makeAxis();
            var metrics = computeMetrics();
            var from = screenStart(position, ax);
            var progress = metrics.progress;
            if (typeof position === 'number' && !ax.isPaged) {
              var maxScroll = ax.maxScroll();
              progress = maxScroll > 0 ? Math.min(1, Math.max(0, from / maxScroll)) : 0;
            }
            var anchor = { progress: progress };
            if (!document.body) { return anchor; }
            var hit = searchHitOnScreen(from, ax);
            if (hit) { return Object.assign(anchor, hit); }
            // The start of a chapter stays the start, whatever the space above its first line becomes.
            if (from < 1) { return Object.assign(anchor, { progress: 0 }); }
            var text = firstTextOnScreen(from, ax);
            var picture = firstPictureOnScreen(from, ax);
            var isPictureFirst = picture && (!text
              || !!(picture.picture.compareDocumentPosition(text.node) & 4 /* following */));
            return Object.assign(anchor, isPictureFirst ? picture : text);
          }

          var place = null;

          // Notes what is on the screen, for every `applyStyle` until the reader moves. The start of a page
          // falls on other text in each layout, so taking the place from the last layout each time would
          // carry it further from where the reader stopped.
          //
          // `left` is what `rememberedPlace` gave when the reader went away from here. It counts, for the same
          // reason, if it is back where it was then: on this page, or as far down the screen.
          function rememberPlace(position, left) {
            place = captureAnchor(position);
            if (!left || !document.body) { return; }
            if (typeof left.picture === 'number') { left.picture = allPictures()[left.picture]; }
            var ax = makeAxis();
            var from = screenStart(position, ax);
            var extent = anchorExtent(left, ax);
            var isBack = extent && (ax.isPaged
              ? startsOnScreen(extent.start, from, ax)
              : Math.abs(extent.start - from - left.distance) <= 2);
            if (isBack) { place = left; }
          }

          // The place as text that outlives the page, with a picture as its number in the chapter, or null for the
          // start of the chapter. A picture that the top of a scrolling screen cuts does not count as back in
          // `rememberPlace`, which then finds the same one on the screen.
          function rememberedPlace() {
            if (!place || (typeof place.character !== 'number' && !place.picture)) { return null; }
            return JSON.stringify({
              progress: place.progress,
              character: place.character,
              picture: place.picture ? Array.prototype.indexOf.call(allPictures(), place.picture) : undefined,
              distance: place.distance
            });
          }

          function anchorExtent(anchor, ax) {
            if (anchor.picture) { return extentOf(anchor.picture.getClientRects(), ax); }
            if (typeof anchor.character !== 'number') { return null; }
            return visitText(function(node, before) {
              var index = Math.max(0, anchor.character - before);
              if (index >= node.nodeValue.length || searchNodeAncestorState(node).skip) { return null; }
              var rect = characterRect(node, index);
              return rect ? { start: ax.elementStart(rect), end: ax.elementEnd(rect) } : null;
            });
          }

          function restoreAnchor(anchor) {
            var ax = makeAxis();
            var extent = document.body ? anchorExtent(anchor, ax) : null;
            if (!extent) { return scrollToProgress(anchor.progress); }
            var size = extent.end - extent.start;
            if (ax.isPaged) {
              ax.scrollToOffset(ax.pagedTarget(extent.start, computeMetrics().pageCount));
            } else if (anchor.share > 0) {
              ax.scrollToOffset(Math.round(extent.start + anchor.share * size));
            } else {
              // What was low on a tall screen can be below the end of a short one.
              var fits = anchor.distance + size <= ax.extent;
              ax.scrollToOffset(Math.round(extent.start - (fits ? anchor.distance : Math.min(anchor.distance, ax.extent / 2))));
            }
            return computeMetrics();
          }

          function scrollToProgress(fraction) {
            var f = Math.min(1, Math.max(0, Number(fraction) || 0));
            var ax = makeAxis();
            if (ax.isPaged) {
              var m = computeMetrics();
              var targetPage = m.pageCount > 1 ? Math.round(f * (m.pageCount - 1)) : 0;
              ax.scrollToOffset(targetPage * ax.w);
            } else {
              ax.scrollToOffset(Math.round(f * ax.maxScroll()));
            }
            return computeMetrics();
          }

          function scrollToFragment(fragmentId) {
            if (!fragmentId) { return computeMetrics(); }
            var el = document.getElementById(fragmentId) || (document.getElementsByName ? document.getElementsByName(fragmentId)[0] : null);
            if (!el) { return computeMetrics(); }
            var ax = makeAxis();
            var m = computeMetrics();
            var start = ax.elementStart(el.getBoundingClientRect());
            ax.scrollToOffset(ax.fragmentScrollTarget(start, m.pageCount));
            return computeMetrics();
          }

          function applyStyle(cssText, viewportWidth, viewportHeightOrIsPaged, isPaged, isVertical, keepsPlace) {
            if (!keepsPlace || !place) { rememberPlace(); }
            if (typeof viewportHeightOrIsPaged === 'boolean') {
              state.viewportWidth = viewportWidth || state.viewportWidth;
              state.isPaged = viewportHeightOrIsPaged;
              if (typeof isPaged === 'boolean') {
                state.isVertical = isPaged;
              }
            } else {
              state.viewportWidth = viewportWidth || state.viewportWidth;
              if (typeof viewportHeightOrIsPaged === 'number' && isFinite(viewportHeightOrIsPaged) && viewportHeightOrIsPaged > 0) {
                state.viewportHeight = viewportHeightOrIsPaged;
              }
              state.isPaged = !!isPaged;
              if (typeof isVertical === 'boolean') {
                state.isVertical = isVertical;
              }
            }
            var el = document.getElementById('\(styleElementID)');
            if (!el) {
              el = document.createElementNS('http://www.w3.org/1999/xhtml', 'style');
              el.setAttribute('id', '\(styleElementID)');
              (document.head || document.documentElement).appendChild(el);
            }
            el.textContent = cssText;
            clearUprightNumbers();
            if (state.isVertical) {
              applyUprightNumbers();
            }
            // Force synchronous reflow and pad/anchor root width to an exact multiple of viewportWidth.
            syncPagedWidth();
            return restoreAnchor(place);
          }

          var SEARCH_SKIP_TAGS = {
            head: true, script: true, style: true, noscript: true, '\(noScriptElementName)': true, svg: true, rt: true, rp: true
          };
          var SEARCH_PRESERVE_TAGS = {
            pre: true, code: true
          };
          var SEARCH_BLOCK_TAGS = {
            p: true, div: true, li: true,
            h1: true, h2: true, h3: true, h4: true, h5: true, h6: true,
            blockquote: true, pre: true, br: true, tr: true, td: true, th: true,
            dt: true, dd: true, section: true, article: true, hr: true,
            header: true, footer: true, nav: true, aside: true, main: true,
            figure: true, figcaption: true, caption: true
          };
          var SEARCH_WS_RE = /[\\s\\u0085]/;
          var SEARCH_WS_GLOBAL_RE = /[\\s\\u0085]+/g;
          var SEARCH_VARIATION_RE = /[\\uFE00-\\uFE0F\\u{E0100}-\\u{E01EF}]/gu;
          var SEARCH_JOINS_BASE_RE = /^[\\p{M}\\uFF9E\\uFF9F\\u1160-\\u11FF\\uD7B0-\\uD7FF\\uFE00-\\uFE0F\\u{E0100}-\\u{E01EF}]/u;
          var SEARCH_STARTS_COMBINING_RE = /^\\p{M}/u;
          var SEARCH_SPECIAL_FOLD_RE = /[ßςı]|i\\u0307/g;
          var SEARCH_SPECIAL_FOLD_MAP = {
            'ß': 'ss',
            'ς': 'σ',
            'ı': 'i',
            'i\\u0307': 'i'
          };

          function searchTagName(el) {
            return (el && el.tagName) ? el.tagName.toLowerCase() : '';
          }

          function normalizeQueryWhitespace(raw) {
            return String(raw || '').trim().replace(SEARCH_WS_GLOBAL_RE, ' ');
          }

          function foldSearchPiece(raw) {
            var stripped = raw.replace(SEARCH_VARIATION_RE, '');
            if (!stripped) { return ''; }
            var normalized = stripped.normalize('NFKC').normalize('NFC').toLowerCase();
            return normalized.replace(SEARCH_SPECIAL_FOLD_RE, function(ch) {
              return SEARCH_SPECIAL_FOLD_MAP[ch] || ch;
            });
          }

          function foldSearchText(text) {
            var folded = '';
            var startMap = [];
            var endMap = [];
            var lastOrigStart = 0;
            var lastFoldedLen = 0;
            var i = 0;
            var n = text.length;
            while (i < n) {
              var start = i;
              var code = text.charCodeAt(i);
              var next = i + 1 < n ? text.charCodeAt(i + 1) : -1;
              if (code < 0x80 && (next === -1 || next < 0x300)) {
                var ch = (code >= 65 && code <= 90) ? String.fromCharCode(code + 32) : text.charAt(i);
                folded += ch;
                startMap.push(start);
                endMap.push(start + 1);
                lastOrigStart = start;
                lastFoldedLen = 1;
                i += 1;
                continue;
              }
              var cp = text.codePointAt(i);
              i += cp > 0xFFFF ? 2 : 1;
              while (i < n) {
                var nextCp = text.codePointAt(i);
                var nextStr = String.fromCodePoint(nextCp);
                if (!SEARCH_JOINS_BASE_RE.test(nextStr)) { break; }
                i += nextStr.length;
              }
              var end = i;
              var piece = foldSearchPiece(text.slice(start, end));
              if (!piece) { continue; }
              if (lastFoldedLen > 0 && SEARCH_STARTS_COMBINING_RE.test(piece)) {
                var prevPiece = folded.slice(folded.length - lastFoldedLen);
                folded = folded.slice(0, folded.length - lastFoldedLen);
                startMap.length -= lastFoldedLen;
                endMap.length -= lastFoldedLen;
                var merged = foldSearchPiece(prevPiece + piece);
                folded += merged;
                for (var m = 0; m < merged.length; m++) {
                  startMap.push(lastOrigStart);
                  endMap.push(end);
                }
                lastFoldedLen = merged.length;
              } else {
                folded += piece;
                for (var k = 0; k < piece.length; k++) {
                  startMap.push(start);
                  endMap.push(end);
                }
                lastOrigStart = start;
                lastFoldedLen = piece.length;
              }
            }
            return { folded: folded, startMap: startMap, endMap: endMap };
          }

          function isSentinelElement(el) {
            return !!(el && el.nodeType === 1 && (el.id === 'taiyaku-col-pad' || el.id === 'taiyaku-rtl-end'));
          }

          function searchNodeAncestorState(textNode) {
            var preserve = false;
            var p = textNode.parentNode;
            while (p && p !== document.body && p !== document) {
              if (p.nodeType === 1) {
                if (isSentinelElement(p)) {
                  return { skip: true, preserve: false };
                }
                var tag = searchTagName(p);
                if (SEARCH_SKIP_TAGS[tag]) {
                  return { skip: true, preserve: false };
                }
                if (SEARCH_PRESERVE_TAGS[tag]) {
                  preserve = true;
                }
              }
              p = p.parentNode;
            }
            return { skip: false, preserve: preserve };
          }

          function isDirectRubyTextNode(textNode) {
            var p = textNode.parentNode;
            return !!(p && p.nodeType === 1 && searchTagName(p) === 'ruby');
          }

          function crossedNodeBoundary(fromNode, toNode, boundaryTags, boundaryBeforeSkip) {
            if (!fromNode || !toNode || fromNode === toNode) { return false; }
            var n = fromNode;
            while (n && n !== toNode) {
              while (n && !n.nextSibling) {
                n = n.parentNode;
                if (!n || n === document.body) { return false; }
                if (n.nodeType === 1 && !isSentinelElement(n)) {
                  var exitTag = searchTagName(n);
                  if (!SEARCH_SKIP_TAGS[exitTag] && boundaryTags[exitTag]) {
                    return true;
                  }
                }
              }
              if (!n || n === document.body) { return false; }
              n = n.nextSibling;
              while (n && n !== toNode) {
                if (n.nodeType === 1) {
                  if (isSentinelElement(n)) { break; }
                  var enterTag = searchTagName(n);
                  if (boundaryBeforeSkip && boundaryTags[enterTag]) { return true; }
                  if (SEARCH_SKIP_TAGS[enterTag]) { break; }
                  if (boundaryTags[enterTag]) { return true; }
                  if (n.firstChild) {
                    n = n.firstChild;
                    continue;
                  }
                }
                break;
              }
            }
            return false;
          }

          function crossedSearchBlockBoundary(fromNode, toNode) {
            return crossedNodeBoundary(fromNode, toNode, SEARCH_BLOCK_TAGS, false);
          }

          var UPRIGHT_BOUNDARY_TAGS = Object.assign({
            img: true, svg: true, video: true, audio: true, canvas: true,
            iframe: true, object: true, input: true, textarea: true, select: true
          }, SEARCH_BLOCK_TAGS);
          var UPRIGHT_NO_WRAP_TAGS = {
            pre: true, code: true
          };
          var UPRIGHT_ASCII_RUN_RE = /[0-9]+/g;
          var UPRIGHT_ANY_DIGIT_RE = /[0-9\\uFF10-\\uFF19]/;

          function hasElementClass(el, className) {
            if (!el || el.nodeType !== 1) { return false; }
            var raw = el.getAttribute ? el.getAttribute('class') : '';
            if (!raw) { return false; }
            return raw.split(/\\s+/).indexOf(className) !== -1;
          }

          function hasInlineTextCombine(el) {
            if (!el || el.nodeType !== 1) { return false; }
            var st = el.style;
            if (st) {
              var tcu = st.getPropertyValue ? st.getPropertyValue('text-combine-upright') : st.textCombineUpright;
              var wtcu = st.getPropertyValue ? st.getPropertyValue('-webkit-text-combine') : st.webkitTextCombine;
              if ((tcu && tcu !== 'none') || (wtcu && wtcu !== 'none')) {
                return true;
              }
            }
            var rawStyle = el.getAttribute ? el.getAttribute('style') : '';
            if (rawStyle && /(?:text-combine-upright|-webkit-text-combine)\\s*:\\s*(?!none\\b)/i.test(rawStyle)) {
              return true;
            }
            return false;
          }

          function uprightNodeAncestorState(textNode) {
            var wrappable = true;
            var p = textNode.parentNode;
            while (p && p !== document.body && p !== document) {
              if (p.nodeType === 1) {
                if (isSentinelElement(p)) {
                  return { skipStream: true, wrappable: false };
                }
                var tag = searchTagName(p);
                if (SEARCH_SKIP_TAGS[tag]) {
                  return { skipStream: true, wrappable: false };
                }
                if (
                  UPRIGHT_NO_WRAP_TAGS[tag] ||
                  hasElementClass(p, '\(uprightClassName)') ||
                  (tag === 'mark' && hasElementClass(p, '\(searchHitClassName)')) ||
                  hasInlineTextCombine(p)
                ) {
                  wrappable = false;
                }
              }
              p = p.parentNode;
            }
            return { skipStream: false, wrappable: wrappable };
          }

          function unwrapElements(selector) {
            var els = document.querySelectorAll(selector);
            if (!els || els.length === 0) { return; }
            var parents = [];
            for (var i = 0; i < els.length; i++) {
              var el = els[i];
              var parent = el.parentNode;
              if (!parent) { continue; }
              if (parents.indexOf(parent) === -1) {
                parents.push(parent);
              }
              while (el.firstChild) {
                parent.insertBefore(el.firstChild, el);
              }
              parent.removeChild(el);
            }
            for (var j = 0; j < parents.length; j++) {
              if (parents[j].normalize) {
                parents[j].normalize();
              }
            }
          }

          function clearUprightNumbers() {
            unwrapElements('span.\(uprightClassName)');
          }

          function applyUprightNumbers() {
            if (!document.body) { return; }
            var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
            var entries = [];
            var node;
            while ((node = walker.nextNode())) {
              var st = uprightNodeAncestorState(node);
              if (st.skipStream) { continue; }
              var raw = node.nodeValue || '';
              if (!raw) { continue; }
              entries.push({ node: node, text: raw, wrappable: st.wrappable });
            }
            for (var i = 0; i < entries.length; i++) {
              var entry = entries[i];
              if (!entry.wrappable) { continue; }
              var text = entry.text;
              UPRIGHT_ASCII_RUN_RE.lastIndex = 0;
              var ranges = [];
              var match;
              while ((match = UPRIGHT_ASCII_RUN_RE.exec(text)) !== null) {
                var run = match[0];
                var start = match.index;
                var end = start + run.length;
                if (run.length < 1 || run.length > 2) { continue; }
                var prevChar = '';
                if (start > 0) {
                  prevChar = text.charAt(start - 1);
                } else if (i > 0 && !crossedNodeBoundary(entries[i - 1].node, entry.node, UPRIGHT_BOUNDARY_TAGS, true)) {
                  var prevText = entries[i - 1].text;
                  prevChar = prevText.charAt(prevText.length - 1);
                }
                var nextChar = '';
                if (end < text.length) {
                  nextChar = text.charAt(end);
                } else if (i + 1 < entries.length && !crossedNodeBoundary(entry.node, entries[i + 1].node, UPRIGHT_BOUNDARY_TAGS, true)) {
                  nextChar = entries[i + 1].text.charAt(0);
                }
                if ((prevChar && UPRIGHT_ANY_DIGIT_RE.test(prevChar)) || (nextChar && UPRIGHT_ANY_DIGIT_RE.test(nextChar))) {
                  continue;
                }
                ranges.push({ start: start, end: end });
              }
              if (ranges.length === 0) { continue; }
              var targetNode = entry.node;
              var parent = targetNode.parentNode;
              if (!parent) { continue; }
              for (var ri = ranges.length - 1; ri >= 0; ri--) {
                var r = ranges[ri];
                var nodeLen = targetNode.nodeValue ? targetNode.nodeValue.length : 0;
                if (r.start >= r.end || r.end > nodeLen) { continue; }
                var sliceNode = targetNode;
                if (r.end < nodeLen) {
                  sliceNode.splitText(r.end);
                }
                if (r.start > 0) {
                  sliceNode = sliceNode.splitText(r.start);
                }
                var span = document.createElementNS
                  ? document.createElementNS('http://www.w3.org/1999/xhtml', 'span')
                  : document.createElement('span');
                span.setAttribute('class', '\(uprightClassName)');
                parent.insertBefore(span, sliceNode);
                span.appendChild(sliceNode);
              }
            }
          }

          function collectVisibleSearchText() {
            var visible = '';
            var unitNodes = [];
            var unitStarts = [];
            var unitEnds = [];
            if (!document.body) {
              return { text: visible, unitNodes: unitNodes, unitStarts: unitStarts, unitEnds: unitEnds };
            }
            var pendingSpace = false;
            var pendingSpaceNode = null;
            var pendingSpaceStart = 0;
            var pendingSpaceEnd = 0;
            var prevTextNode = null;

            function markBlockBoundary() {
              if (visible.length > 0 && !SEARCH_WS_RE.test(visible.charAt(visible.length - 1))) {
                if (!pendingSpace) {
                  pendingSpace = true;
                  pendingSpaceNode = null;
                  pendingSpaceStart = 0;
                  pendingSpaceEnd = 0;
                }
              }
            }

            function flushPendingSpace() {
              if (pendingSpace && visible.length > 0) {
                visible += ' ';
                unitNodes.push(pendingSpaceNode);
                unitStarts.push(pendingSpaceStart);
                unitEnds.push(pendingSpaceEnd);
              }
              pendingSpace = false;
              pendingSpaceNode = null;
            }

            var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
            var node;
            while ((node = walker.nextNode())) {
              var stateInfo = searchNodeAncestorState(node);
              if (stateInfo.skip) { continue; }
              if (prevTextNode && crossedSearchBlockBoundary(prevTextNode, node)) {
                markBlockBoundary();
              }
              prevTextNode = node;

              var raw = node.nodeValue || '';
              if (!raw) { continue; }

              if (stateInfo.preserve) {
                flushPendingSpace();
                var pIdx = 0;
                while (pIdx < raw.length) {
                  var pch = raw.charAt(pIdx);
                  if (pch === '\\r') {
                    var rEnd = (pIdx + 1 < raw.length && raw.charAt(pIdx + 1) === '\\n') ? pIdx + 2 : pIdx + 1;
                    visible += '\\n';
                    unitNodes.push(node);
                    unitStarts.push(pIdx);
                    unitEnds.push(rEnd);
                    pIdx = rEnd;
                  } else {
                    visible += pch;
                    unitNodes.push(node);
                    unitStarts.push(pIdx);
                    unitEnds.push(pIdx + 1);
                    pIdx++;
                  }
                }
                continue;
              }

              var sliceStart = 0;
              var sliceEnd = raw.length;
              if (isDirectRubyTextNode(node)) {
                while (sliceStart < sliceEnd && SEARCH_WS_RE.test(raw.charAt(sliceStart))) {
                  sliceStart++;
                }
                while (sliceEnd > sliceStart && SEARCH_WS_RE.test(raw.charAt(sliceEnd - 1))) {
                  sliceEnd--;
                }
                if (sliceStart >= sliceEnd) {
                  continue;
                }
              }

              var idx = sliceStart;
              while (idx < sliceEnd) {
                var ch = raw.charAt(idx);
                if (SEARCH_WS_RE.test(ch)) {
                  var wsStart = idx;
                  idx++;
                  while (idx < sliceEnd && SEARCH_WS_RE.test(raw.charAt(idx))) {
                    idx++;
                  }
                  if (visible.length > 0 && !pendingSpace) {
                    pendingSpace = true;
                    pendingSpaceNode = node;
                    pendingSpaceStart = wsStart;
                    pendingSpaceEnd = idx;
                  }
                } else {
                  flushPendingSpace();
                  visible += ch;
                  unitNodes.push(node);
                  unitStarts.push(idx);
                  unitEnds.push(idx + 1);
                  idx++;
                }
              }
            }
            return { text: visible, unitNodes: unitNodes, unitStarts: unitStarts, unitEnds: unitEnds };
          }

          function unwrapSearchMarks() {
            unwrapElements('mark.\(searchHitClassName)');
          }

          function clearSearchHighlight() {
            unwrapSearchMarks();
            if (state.isVertical) {
              applyUprightNumbers();
            }
          }

          function highlightSearchMatch(query, occurrenceInChapter, fallbackUTF16Offset) {
            unwrapSearchMarks();
            clearUprightNumbers();
            function finishNotFound() {
              if (state.isVertical) {
                applyUprightNumbers();
              }
              return { found: false, metrics: computeMetrics() };
            }
            var normalizedQuery = normalizeQueryWhitespace(query);
            if (!normalizedQuery || !document.body) {
              return finishNotFound();
            }
            var foldedQuery = foldSearchText(normalizedQuery).folded;
            if (!foldedQuery) {
              return finishNotFound();
            }

            var collected = collectVisibleSearchText();
            if (!collected.text) {
              return finishNotFound();
            }
            var foldedDoc = foldSearchText(collected.text);
            var foldedText = foldedDoc.folded;
            if (!foldedText || foldedText.length < foldedQuery.length) {
              return finishNotFound();
            }

            var matches = [];
            var pos = 0;
            while (pos <= foldedText.length - foldedQuery.length) {
              var foundIdx = foldedText.indexOf(foldedQuery, pos);
              if (foundIdx === -1) { break; }
              var visStart = foldedDoc.startMap[foundIdx];
              var visEnd = foldedDoc.endMap[foundIdx + foldedQuery.length - 1];
              matches.push({ start: visStart, end: visEnd });
              pos = foundIdx + foldedQuery.length;
            }
            if (matches.length === 0) {
              return finishNotFound();
            }

            var chosen = null;
            if (typeof occurrenceInChapter === 'number' && isFinite(occurrenceInChapter)) {
              var occ = Math.trunc(occurrenceInChapter);
              if (occ >= 0 && occ < matches.length) {
                chosen = matches[occ];
              }
            }
            if (!chosen) {
              var fallback = (typeof fallbackUTF16Offset === 'number' && isFinite(fallbackUTF16Offset))
                ? fallbackUTF16Offset
                : 0;
              var bestDist = Infinity;
              for (var mi = 0; mi < matches.length; mi++) {
                var dist = Math.abs(matches[mi].start - fallback);
                if (dist < bestDist) {
                  bestDist = dist;
                  chosen = matches[mi];
                }
              }
            }

            var slices = [];
            for (var u = chosen.start; u < chosen.end; u++) {
              var uNode = collected.unitNodes[u];
              if (!uNode) { continue; }
              var uStart = collected.unitStarts[u];
              var uEnd = collected.unitEnds[u];
              if (uStart >= uEnd) { continue; }
              var prevSlice = slices.length > 0 ? slices[slices.length - 1] : null;
              if (prevSlice && prevSlice.node === uNode && uStart <= prevSlice.end) {
                if (uStart < prevSlice.start) { prevSlice.start = uStart; }
                if (uEnd > prevSlice.end) { prevSlice.end = uEnd; }
              } else {
                slices.push({ node: uNode, start: uStart, end: uEnd });
              }
            }
            if (slices.length === 0) {
              return finishNotFound();
            }

            var firstMark = null;
            for (var si = slices.length - 1; si >= 0; si--) {
              var slice = slices[si];
              var textNode = slice.node;
              var parent = textNode.parentNode;
              if (!parent) { continue; }
              var nodeLen = textNode.nodeValue ? textNode.nodeValue.length : 0;
              var sStart = Math.max(0, Math.min(slice.start, nodeLen));
              var sEnd = Math.max(sStart, Math.min(slice.end, nodeLen));
              if (sStart >= sEnd) { continue; }

              var targetNode = textNode;
              if (sEnd < nodeLen) {
                targetNode.splitText(sEnd);
              }
              if (sStart > 0) {
                targetNode = targetNode.splitText(sStart);
              }
              var mark = document.createElementNS
                ? document.createElementNS('http://www.w3.org/1999/xhtml', 'mark')
                : document.createElement('mark');
              mark.setAttribute('class', '\(searchHitClassName)');
              parent.insertBefore(mark, targetNode);
              mark.appendChild(targetNode);
              firstMark = mark;
            }

            if (!firstMark) {
              return finishNotFound();
            }

            if (state.isVertical) {
              applyUprightNumbers();
            }

            var ax = makeAxis();
            var m = computeMetrics();
            var rects = firstMark.getClientRects ? firstMark.getClientRects() : [];
            var rect = (rects && rects.length > 0) ? rects[0] : firstMark.getBoundingClientRect();
            var start = ax.elementStart(rect);
            ax.scrollToOffset(ax.searchHitScrollTarget(start, m.pageCount));
            return { found: true, metrics: computeMetrics() };
          }

          function handleTapAt(clientX, clientY) {
            var sel = window.getSelection && window.getSelection();
            if (sel && String(sel).trim().length > 0) {
              if (sel.removeAllRanges) {
                sel.removeAllRanges();
              }
              return { kind: 'selection' };
            }
            if (typeof document.elementFromPoint === 'function') {
              var target = document.elementFromPoint(clientX, clientY);
              while (target && target !== document.body && target !== document.documentElement) {
                if (target.tagName && target.tagName.toLowerCase() === 'a' && target.getAttribute && target.getAttribute('href')) {
                  var rawHref = target.href;
                  var resolvedHref = (typeof rawHref === 'string' && rawHref)
                    ? rawHref
                    : ((rawHref && typeof rawHref.baseVal === 'string' && rawHref.baseVal)
                      ? rawHref.baseVal
                      : target.getAttribute('href'));
                  return { kind: 'link', href: String(resolvedHref) };
                }
                target = target.parentElement || target.parentNode;
              }
            }
            return { kind: 'page' };
          }

          window.__taiyakuReader = {
            computeMetrics: computeMetrics,
            prepare: prepare,
            rememberPlace: rememberPlace,
            rememberedPlace: rememberedPlace,
            applyStyle: applyStyle,
            scrollToProgress: scrollToProgress,
            scrollToFragment: scrollToFragment,
            clearSearchHighlight: clearSearchHighlight,
            highlightSearchMatch: highlightSearchMatch,
            handleTapAt: handleTapAt
          };

          // Runs a step that the chapter can be read without, so that no chapter can make it stop the bridge.
          function attempt(step) {
            try { step(); } catch (_) {}
          }

          // A form with the name of a method hides that method of document, in this world too.
          function findAll(selector) {
            return Array.from(Document.prototype.querySelectorAll.call(document, selector));
          }

          // WebKit never displays <noscript>, though the chapter's scripts are off. The element that takes
          // its place has a name of its own because search leaves out both, as the app's index does.
          function showTextForReadersWithoutScripts() {
            var blocks = findAll('body noscript');
            if (blocks.length === 0) { return; }
            // A parser that takes scripts to be on keeps the content as source text. Turning off only the
            // chapter's own scripts does not have to change what the parser takes them to be.
            var sample = document.createElement('div');
            sample.innerHTML = '<noscript><b></b></noscript>';
            var isSource = !sample.querySelector('b');
            blocks.forEach(function(block) {
              var shown = document.createElement('\(noScriptElementName)');
              if (isSource) {
                shown.innerHTML = block.textContent;
              } else {
                shown.append.apply(shown, Array.from(block.childNodes));
              }
              block.replaceWith(shown);
            });
          }
          attempt(showTextForReadersWithoutScripts);

          // Text that a browser keeps for itself, or shows only when asked, whatever the chapter's style says.
          // That of <noscript> may say no more than that the chapter wants scripts.
          var TEXT_NOT_FOR_READING = 'script, style, noscript, \(noScriptElementName), template, rt, rp, select,'
            + ' textarea, audio, video, canvas, object, iframe, dialog:not([open]), details:not([open]) > :not(summary),'
            + ' svg title, svg desc, svg metadata, svg defs, svg symbol';

          function makeSightCheck() {
            var ax = makeAxis();
            var known = new Map();

            // A style that fades something in starts from nothing and needs no script.
            function isAnimated(el) {
              return el.getAnimations().some(function(animation) { return animation.playState === 'running'; });
            }

            function hidesItsContent(el) {
              var style = getComputedStyle(el);
              if (parseFloat(style.opacity) === 0 && !isAnimated(el)) { return true; }
              if (style.contentVisibility === 'hidden' || /^(inset\\((50|100)%|circle\\(0)/.test(style.clipPath)) {
                return true;
              }
              if (style.overflow === 'visible' || style.display === 'inline' || !(el instanceof HTMLElement)
                || el === document.body || el === document.documentElement) {
                return false;
              }
              var box = el.getClientRects()[0];
              return !!box && (box.width <= 1 || box.height <= 1);
            }

            function isInSight(el) {
              if (!el) { return true; }
              if (!known.has(el)) {
                known.set(el, !hidesItsContent(el) && isInSight(el.parentElement));
              }
              return known.get(el);
            }

            function isShown(el, rects) {
              if (getComputedStyle(el).visibility !== 'visible' && !isAnimated(el)) { return false; }
              return Array.from(rects).some(function(rect) {
                var isOnPage = ax.isRTLAxis
                  ? rect.left + getScrollX() < ax.w
                  : rect.right + getScrollX() > 0;
                return rect.width > 0 && rect.height > 0 && isOnPage && rect.bottom + getScrollY() > 0;
              }) && isInSight(el);
            }

            return {
              showsText: function(node) {
                var style = getComputedStyle(node.parentElement);
                var isTransparent = /^rgba\\(.*, 0\\)$/.test(style.webkitTextFillColor);
                if (isTransparent && style.webkitBackgroundClip !== 'text') { return false; }
                var range = new Range();
                range.selectNodeContents(node);
                return isShown(node.parentElement, range.getClientRects());
              },
              showsElement: function(el) { return isShown(el, el.getClientRects()); }
            };
          }

          function showsPicture(sight) {
            return findAll('img, svg, video, audio, iframe, object, embed, input, select, textarea').some(function(el) {
              var tag = searchTagName(el);
              if (tag === 'img' && !el.complete) { return el.getClientRects().length > 0; }
              if (!sight.showsElement(el)) { return false; }
              if (tag === 'img') { return el.naturalWidth > 0; }
              if (tag !== 'svg') { return true; }
              var box = el.getBBox();
              return box.width > 0 || box.height > 0;
            }) || findAll('body *').some(function(el) {
              return getComputedStyle(el).backgroundImage.indexOf('url(') !== -1 && sight.showsElement(el);
            });
          }

          function undoHiding(elements) {
            var changes = [];
            elements.forEach(function(el) {
              var style = getComputedStyle(el);
              if (style.display === 'none') { changes.push([el, 'display', 'revert']); }
              if (style.visibility !== 'visible') { changes.push([el, 'visibility', 'visible']); }
              if (parseFloat(style.opacity) === 0) { changes.push([el, 'opacity', '1']); }
            });
            elements.forEach(function(el) { el.removeAttribute('hidden'); });
            changes.forEach(function(change) { change[0].style.setProperty(change[1], change[2], 'important'); });
          }

          function removeChapterStyle() {
            findAll('style, link').forEach(function(el) {
              if (el.id !== '\(styleElementID)') { el.remove(); }
            });
            findAll('[style]').forEach(function(el) { el.removeAttribute('style'); });
          }

          // A chapter that waits for a script to show its text stays blank, since none runs. A chapter that
          // shows anything is left as its style says: what it hides, it hides on purpose.
          function showTextOfBlankChapter() {
            var sight = makeSightCheck();
            var hidden = [];
            var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
            var node;
            while ((node = walker.nextNode())) {
              if (!/\\S/.test(node.nodeValue) || node.parentElement.closest(TEXT_NOT_FOR_READING)) { continue; }
              if (sight.showsText(node)) { return; }
              hidden.push(node);
            }
            if (hidden.length === 0 || showsPicture(sight)) { return; }

            var elements = new Set();
            hidden.map(function(node) { return node.parentElement; }).concat(findAll('body img')).forEach(function(el) {
              for (; el && !elements.has(el); el = el.parentElement) { elements.add(el); }
            });
            undoHiding(elements);
            // There are more ways to hide text than can be undone one by one.
            if (!hidden.every(makeSightCheck().showsText)) { removeChapterStyle(); }
          }

          var isPrepared = false;

          // Lays the chapter out in whole pages, and measures it.
          function prepare() {
            if (!isPrepared) {
              isPrepared = true;
              if (state.isVertical) {
                applyUprightNumbers();
              }
              syncPagedWidth();
            }
            return computeMetrics();
          }

          function notifyReady() {
            prepare();
            // Wait two animation frames so WebKit commits & paints the initial tiles
            // before Swift removes the transition snapshot (prevents blank-frame flash).
            requestAnimationFrame(function() {
              requestAnimationFrame(function() {
                post('ready', Object.assign({ address: String(window.location) }, prepare()));
              });
            });
          }

          // The reader asks for `prepare` by itself when a chapter is not ready soon after its load has ended.
          // What takes long in a long chapter is done before that.
          function finishLoading() {
            attempt(showTextOfBlankChapter);
            requestAnimationFrame(notifyReady);
          }

          if (document.readyState === 'complete') {
            finishLoading();
          } else {
            window.addEventListener('load', finishLoading, { once: true });
          }
        })();
        """
    }

    /// Injects viewport meta and reader `<style>` into raw XHTML/HTML bytes before the first WebKit
    /// paint so dark/sepia themes render with zero flash of unstyled content.
    /// `isXHTML` says that the book calls the chapter XHTML; one that says so itself is always read as such.
    public static func injectReaderAssets(
        into html: String,
        css: String,
        isXHTML: Bool = false
    ) -> String {
        let headInjection = """
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no"/>
        <style id="\(styleElementID)">\(css)</style>
        """

        return ChapterMarkup.inserting(headInjection, inHeadOf: html, isXHTML: isXHTML)
    }

    /// Wraps a non-HTML spine entry (such as an SVG or raster cover image referenced directly in an
    /// EPUB `<spine>`) inside an XHTML document so `WKWebView` loads the reader stylesheet and bridge.
    public static func makeNonHTMLSpineDocument(
        data: Data,
        mimeType: String,
        rawResourceURL: URL
    ) -> String {
        let lowerMime = mimeType.lowercased()
        let bodyContent: String
        if lowerMime == "image/svg+xml",
           let rawSVG = decodeText(data),
           let svgStart = rawSVG.range(of: "<svg", options: .caseInsensitive)
        {
            // Inline the <svg> element directly so relative <image> subresources resolve cleanly
            // against the spine URL and taps bubble to the outer document click listener.
            let svgMarkup = String(rawSVG[svgStart.lowerBound...])
            bodyContent = "<div class=\"taiyaku-spine-media\">\(svgMarkup)</div>"
        } else if lowerMime.hasPrefix("image/") {
            let escapedSrc = xmlEscape(rawResourceURL.absoluteString)
            bodyContent = "<div class=\"taiyaku-spine-media\"><img src=\"\(escapedSrc)\" alt=\"\"/></div>"
        } else if let text = decodeText(data), !text.isEmpty {
            if text.range(of: "<html", options: .caseInsensitive) != nil
                || text.range(of: "<body", options: .caseInsensitive) != nil
            {
                return text
            }
            bodyContent = "<pre>\(xmlEscape(text))</pre>"
        } else {
            bodyContent = "<p>Unsupported spine resource.</p>"
        }

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head><title></title></head>
          <body>\(bodyContent)</body>
        </html>
        """
    }

    /// Decodes raw chapter/document bytes using common EPUB text encodings.
    public static func decodeText(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(4))
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            if let utf8 = String(data: data.dropFirst(3), encoding: .utf8) {
                return utf8
            }
        }
        // Only try UTF-16 with an explicit BOM (excluding UTF-32LE's FF FE 00 00); BOM-less
        // Latin-1 bytes otherwise decode as arbitrary CJK/kana code points.
        let hasUTF16BEBOM = bytes.count >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF
        let hasUTF16LEBOM = bytes.count >= 2
            && bytes[0] == 0xFF
            && bytes[1] == 0xFE
            && !(bytes.count >= 4 && bytes[2] == 0x00 && bytes[3] == 0x00)
        if hasUTF16BEBOM || hasUTF16LEBOM,
           let utf16 = String(data: data, encoding: .utf16)
        {
            return utf16
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return String(data: data, encoding: .isoLatin1)
    }

    private static func xmlEscape(_ raw: String) -> String {
        var escaped = raw.replacingOccurrences(of: "&", with: "&amp;")
        escaped = escaped.replacingOccurrences(of: "\"", with: "&quot;")
        escaped = escaped.replacingOccurrences(of: "<", with: "&lt;")
        escaped = escaped.replacingOccurrences(of: ">", with: "&gt;")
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
}
