import CoreGraphics
import Foundation
import CoreModels

/// Viewport geometry fed into CSS pagination and safe-area padding generation.
public struct BookViewportMetrics: Sendable, Equatable, Hashable {
    public let width: Double
    public let height: Double
    public let topInset: Double
    public let bottomInset: Double

    public init(
        width: Double,
        height: Double,
        topInset: Double = 52,
        bottomInset: Double = 44
    ) {
        self.width = width.isFinite ? max(width, 200) : 200
        self.height = height.isFinite ? max(height, 200) : 200
        self.topInset = topInset.isFinite ? max(topInset, 16) : 52
        self.bottomInset = bottomInset.isFinite ? max(bottomInset, 24) : 44
    }
}

/// Pure-Swift stylesheet, bridge script, and zero-FOUC HTML injector for the EPUB reader.
public enum BookThemeCSSGenerator {
    public static let styleElementID = "taiyaku-reader-style"
    public static let scriptElementID = "taiyaku-reader-script"
    public static let searchHitClassName = "taiyaku-search-hit"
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

    /// Generates the complete CSS stylesheet for the active reader preferences and viewport geometry.
    public static func makeCSS(
        preferences: BookReaderPreferences,
        metrics: BookViewportMetrics
    ) -> String {
        let theme = preferences.theme
        let margin = Double(preferences.marginSize.horizontalPaddingPX)
        let columns = columnCount(for: preferences, viewportWidth: metrics.width)
        let widthStr = format2(metrics.width)
        let heightStr = format2(metrics.height)
        let topPad = format2(metrics.topInset)
        let bottomPad = format2(metrics.bottomInset)
        let maxMediaHeight = format2(max(metrics.height - metrics.topInset - metrics.bottomInset - 16, 120))
        let safeFontSize = finiteClamp(preferences.fontSize, range: BookReaderPreferences.fontSizeRange, fallback: 18.0)
        let safeLineSpacing = finiteClamp(preferences.lineSpacing, range: BookReaderPreferences.lineSpacingRange, fallback: 1.5)
        let fontSizeStr = format1(safeFontSize)
        let lineSpacingStr = format2(safeLineSpacing)

        let layoutCSS: String
        switch preferences.layoutMode {
        case .paged:
            let colGap = margin * 2.0
            let colWidth: Double
            if columns == 2 {
                colWidth = max((metrics.width - (margin * 4.0)) / 2.0, 120)
            } else {
                colWidth = max(metrics.width - (margin * 2.0), 120)
            }
            layoutCSS = """
            html {
              height: \(heightStr)px !important;
              margin: 0 !important;
              padding: 0 !important;
              overflow-y: hidden !important;
              -webkit-text-size-adjust: none !important;
            }
            body {
              box-sizing: border-box !important;
              margin: 0 !important;
              padding: \(topPad)px \(format2(margin))px \(bottomPad)px \(format2(margin))px !important;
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
        case .scroll:
            layoutCSS = """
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
              padding: \(topPad)px \(format2(margin))px \(bottomPad)px \(format2(margin))px !important;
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
        }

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
              border-top: 1px solid \(theme.subtleSurfaceHex) !important;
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
        ruby rt {
          line-height: 1.0 !important;
        }
        ::selection {
          background-color: \(theme.linkHex)38 !important;
        }
        \(fontCSS)
        \(alignmentCSS)
        """
    }

    /// Lightweight inline JavaScript bridge for pagination math, anchor-preserving live reflow,
    /// fragment jumping, and link-safe tap zone reporting.
    public static func makeBridgeScript(
        viewportWidth: Double,
        isPaged: Bool
    ) -> String {
        let safeWidth = viewportWidth.isFinite ? max(viewportWidth, 200) : 200
        let widthStr = format2(safeWidth)
        let pagedLiteral = isPaged ? "true" : "false"
        return """
        (function() {
          if (window.__taiyakuReader) { return; }
          var state = {
            viewportWidth: \(widthStr),
            isPaged: \(pagedLiteral)
          };

          function post(type, payload) {
            try {
              var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.taiyakuBook;
              if (handler) {
                handler.postMessage(Object.assign({ type: type }, payload || {}));
              }
            } catch (_) {}
          }

          function syncPagedWidth() {
            var body = document.body;
            var root = document.documentElement;
            if (!body || !root) { return 1; }
            var w = Math.max(1, state.viewportWidth || window.innerWidth || 1);
            var existing = document.getElementById('taiyaku-col-pad');
            if (existing && existing.parentNode) {
              existing.parentNode.removeChild(existing);
            }
            if (!state.isPaged) {
              return 1;
            }
            var sw = Math.max(root.scrollWidth || 0, body.scrollWidth || 0, w);
            var pages = Math.max(1, Math.ceil((sw - 2) / w));
            // In 2-column mode, an odd column count leaves the last spread ~half-width,
            // preventing UIScrollView from snapping cleanly to the final page. Adding a
            // trailing column break inside body balances the spread without altering <html>.
            if ((pages * w) - sw > w * 0.25) {
              var pad = document.createElementNS('http://www.w3.org/1999/xhtml', 'div');
              pad.id = 'taiyaku-col-pad';
              pad.setAttribute('aria-hidden', 'true');
              pad.style.cssText = 'break-before:column;-webkit-column-break-before:always;width:1px;height:1px;margin:0;padding:0;visibility:hidden;pointer-events:none;';
              body.appendChild(pad);
            }
            return pages;
          }

          function computeMetrics() {
            var w = Math.max(1, state.viewportWidth || window.innerWidth || 1);
            if (!state.isPaged) {
              var maxScrollY = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
              var curY = Math.max(0, window.scrollY || document.documentElement.scrollTop || 0);
              var frac = maxScrollY > 0 ? Math.min(1, Math.max(0, curY / maxScrollY)) : 0;
              return { pageCount: 1, currentPage: 0, progress: frac, scrollWidth: w };
            }
            var sw = Math.max(document.documentElement.scrollWidth || 0, document.body ? document.body.scrollWidth : 0, w);
            // Allow 2px tolerance so subpixel rounding never produces a phantom trailing page.
            var pages = Math.max(1, Math.ceil((sw - 2) / w));
            var curX = Math.max(0, window.scrollX || document.documentElement.scrollLeft || 0);
            var page = Math.min(pages - 1, Math.max(0, Math.round(curX / w)));
            var progress = pages > 1 ? page / (pages - 1) : 0;
            return { pageCount: pages, currentPage: page, progress: progress, scrollWidth: pages * w };
          }

          function captureAnchor() {
            var w = Math.max(1, state.viewportWidth || window.innerWidth || 1);
            var hits = document.body ? document.body.querySelectorAll('mark.\(searchHitClassName)') : [];
            for (var hi = 0; hi < hits.length; hi++) {
              var hit = hits[hi];
              var hitRect = hit.getBoundingClientRect();
              if (hitRect.width > 0 || hitRect.height > 0) {
                var hitVisible = state.isPaged
                  ? (hitRect.right > 4 && hitRect.left < Math.max(w, window.innerWidth || 0) - 4)
                  : (hitRect.bottom > 4 && hitRect.top < window.innerHeight);
                if (hitVisible) {
                  return { searchHit: hit, index: -1, metrics: computeMetrics() };
                }
              }
            }
            var nodes = document.body ? document.body.querySelectorAll('p, h1, h2, h3, h4, h5, h6, li, blockquote, div') : [];
            var bestIdx = -1;
            var bestScore = Infinity;
            for (var i = 0; i < nodes.length; i++) {
              var rect = nodes[i].getBoundingClientRect();
              if (rect.width === 0 && rect.height === 0) { continue; }
              if (state.isPaged) {
                if (rect.right > 4 && rect.left < w - 4) {
                  var score = Math.abs(rect.left) + Math.max(0, rect.top) * 0.1;
                  if (score < bestScore) {
                    bestScore = score;
                    bestIdx = i;
                  }
                }
              } else {
                if (rect.bottom > 4 && rect.top < window.innerHeight) {
                  var vScore = Math.abs(rect.top);
                  if (vScore < bestScore) {
                    bestScore = vScore;
                    bestIdx = i;
                  }
                }
              }
            }
            return { index: bestIdx, metrics: computeMetrics() };
          }

          function restoreAnchor(anchor) {
            if (!anchor) { return computeMetrics(); }
            var w = Math.max(1, state.viewportWidth || window.innerWidth || 1);
            if (anchor.searchHit && document.body && document.body.contains(anchor.searchHit)) {
              var hitRects = anchor.searchHit.getClientRects ? anchor.searchHit.getClientRects() : [];
              var hitRect = (hitRects && hitRects.length > 0) ? hitRects[0] : anchor.searchHit.getBoundingClientRect();
              if (state.isPaged) {
                var hitAbsX = hitRect.left + (window.scrollX || document.documentElement.scrollLeft || 0);
                var hitMetrics = computeMetrics();
                var hitPage = Math.min(hitMetrics.pageCount - 1, Math.max(0, Math.floor((hitAbsX + 4) / w)));
                window.scrollTo(hitPage * w, 0);
                return computeMetrics();
              } else {
                var hitAbsY = hitRect.top + (window.scrollY || document.documentElement.scrollTop || 0);
                window.scrollTo(0, Math.max(0, hitAbsY - window.innerHeight * 0.3));
                return computeMetrics();
              }
            }
            var nodes = document.body ? document.body.querySelectorAll('p, h1, h2, h3, h4, h5, h6, li, blockquote, div') : [];
            if (anchor.index >= 0 && anchor.index < nodes.length) {
              var rect = nodes[anchor.index].getBoundingClientRect();
              if (state.isPaged) {
                var absX = rect.left + (window.scrollX || 0);
                var page = Math.max(0, Math.floor((absX + 4) / w));
                var m = computeMetrics();
                var clamped = Math.min(m.pageCount - 1, page);
                window.scrollTo(clamped * w, 0);
                return computeMetrics();
              } else {
                var absY = rect.top + (window.scrollY || 0);
                window.scrollTo(0, Math.max(0, absY - 48));
                return computeMetrics();
              }
            }
            return scrollToProgress(anchor.metrics ? anchor.metrics.progress : 0);
          }

          function scrollToProgress(fraction) {
            var f = Math.min(1, Math.max(0, Number(fraction) || 0));
            var m = computeMetrics();
            var w = Math.max(1, state.viewportWidth || window.innerWidth || 1);
            if (state.isPaged) {
              var targetPage = m.pageCount > 1 ? Math.round(f * (m.pageCount - 1)) : 0;
              window.scrollTo(targetPage * w, 0);
            } else {
              var maxScrollY = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
              window.scrollTo(0, Math.round(f * maxScrollY));
            }
            return computeMetrics();
          }

          function scrollToFragment(fragmentId) {
            if (!fragmentId) { return computeMetrics(); }
            var el = document.getElementById(fragmentId) || document.getElementsByName(fragmentId)[0];
            if (!el) { return computeMetrics(); }
            var rect = el.getBoundingClientRect();
            var w = Math.max(1, state.viewportWidth || window.innerWidth || 1);
            if (state.isPaged) {
              var absX = rect.left + (window.scrollX || 0);
              var m = computeMetrics();
              var page = Math.min(m.pageCount - 1, Math.max(0, Math.floor((absX + 4) / w)));
              window.scrollTo(page * w, 0);
            } else {
              var absY = rect.top + (window.scrollY || 0);
              window.scrollTo(0, Math.max(0, absY - 52));
            }
            return computeMetrics();
          }

          function applyStyle(cssText, viewportWidth, isPaged) {
            var anchor = captureAnchor();
            state.viewportWidth = viewportWidth || state.viewportWidth;
            state.isPaged = !!isPaged;
            var el = document.getElementById('\(styleElementID)');
            if (!el) {
              el = document.createElementNS('http://www.w3.org/1999/xhtml', 'style');
              el.id = '\(styleElementID)';
              (document.head || document.documentElement).appendChild(el);
            }
            el.textContent = cssText;
            // Force synchronous reflow and pad paged root width to an exact multiple of viewportWidth.
            syncPagedWidth();
            return restoreAnchor(anchor);
          }

          var SEARCH_SKIP_TAGS = {
            head: true, script: true, style: true, noscript: true, svg: true, rt: true, rp: true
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

          function searchNodeAncestorState(textNode) {
            var preserve = false;
            var p = textNode.parentNode;
            while (p && p !== document.body && p !== document) {
              if (p.nodeType === 1) {
                if (p.id === 'taiyaku-col-pad') {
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

          function crossedSearchBlockBoundary(fromNode, toNode) {
            if (!fromNode || !toNode || fromNode === toNode) { return false; }
            var n = fromNode;
            while (n && n !== toNode) {
              while (n && !n.nextSibling) {
                n = n.parentNode;
                if (!n || n === document.body) { return false; }
                if (n.nodeType === 1 && n.id !== 'taiyaku-col-pad') {
                  var exitTag = searchTagName(n);
                  if (!SEARCH_SKIP_TAGS[exitTag] && SEARCH_BLOCK_TAGS[exitTag]) {
                    return true;
                  }
                }
              }
              if (!n || n === document.body) { return false; }
              n = n.nextSibling;
              while (n && n !== toNode) {
                if (n.nodeType === 1) {
                  if (n.id === 'taiyaku-col-pad') { break; }
                  var enterTag = searchTagName(n);
                  if (SEARCH_SKIP_TAGS[enterTag]) { break; }
                  if (SEARCH_BLOCK_TAGS[enterTag]) { return true; }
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

          function clearSearchHighlight() {
            var marks = document.querySelectorAll('mark.\(searchHitClassName)');
            if (!marks || marks.length === 0) { return; }
            var parents = [];
            for (var i = 0; i < marks.length; i++) {
              var mark = marks[i];
              var parent = mark.parentNode;
              if (!parent) { continue; }
              if (parents.indexOf(parent) === -1) {
                parents.push(parent);
              }
              while (mark.firstChild) {
                parent.insertBefore(mark.firstChild, mark);
              }
              parent.removeChild(mark);
            }
            for (var j = 0; j < parents.length; j++) {
              if (parents[j].normalize) {
                parents[j].normalize();
              }
            }
          }

          function highlightSearchMatch(query, occurrenceInChapter, fallbackUTF16Offset) {
            clearSearchHighlight();
            var normalizedQuery = normalizeQueryWhitespace(query);
            if (!normalizedQuery || !document.body) {
              return { found: false, metrics: computeMetrics() };
            }
            var foldedQuery = foldSearchText(normalizedQuery).folded;
            if (!foldedQuery) {
              return { found: false, metrics: computeMetrics() };
            }

            var collected = collectVisibleSearchText();
            if (!collected.text) {
              return { found: false, metrics: computeMetrics() };
            }
            var foldedDoc = foldSearchText(collected.text);
            var foldedText = foldedDoc.folded;
            if (!foldedText || foldedText.length < foldedQuery.length) {
              return { found: false, metrics: computeMetrics() };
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
              return { found: false, metrics: computeMetrics() };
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
              return { found: false, metrics: computeMetrics() };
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
              return { found: false, metrics: computeMetrics() };
            }

            var rects = firstMark.getClientRects ? firstMark.getClientRects() : [];
            var rect = (rects && rects.length > 0) ? rects[0] : firstMark.getBoundingClientRect();
            var w = Math.max(1, state.viewportWidth || window.innerWidth || 1);
            if (state.isPaged) {
              var absX = rect.left + (window.scrollX || document.documentElement.scrollLeft || 0);
              var m = computeMetrics();
              var page = Math.min(m.pageCount - 1, Math.max(0, Math.floor((absX + 4) / w)));
              window.scrollTo(page * w, 0);
            } else {
              var absY = rect.top + (window.scrollY || document.documentElement.scrollTop || 0);
              window.scrollTo(0, Math.max(0, absY - window.innerHeight * 0.3));
            }
            return { found: true, metrics: computeMetrics() };
          }

          window.__taiyakuReader = {
            computeMetrics: computeMetrics,
            applyStyle: applyStyle,
            scrollToProgress: scrollToProgress,
            scrollToFragment: scrollToFragment,
            clearSearchHighlight: clearSearchHighlight,
            highlightSearchMatch: highlightSearchMatch
          };

          function notifyReady() {
            syncPagedWidth();
            // Wait two animation frames so WebKit commits & paints the initial tiles
            // before Swift removes the transition snapshot (prevents blank-frame flash).
            requestAnimationFrame(function() {
              requestAnimationFrame(function() {
                var m = computeMetrics();
                post('ready', m);
              });
            });
          }

          if (document.readyState === 'complete') {
            requestAnimationFrame(notifyReady);
          } else {
            window.addEventListener('load', function() {
              requestAnimationFrame(notifyReady);
            }, { once: true });
          }

          document.addEventListener('click', function(ev) {
            var sel = window.getSelection && window.getSelection();
            if (sel && String(sel).trim().length > 0) { return; }
            var target = ev.target;
            while (target && target !== document.body) {
              if (target.tagName && target.tagName.toLowerCase() === 'a' && target.getAttribute('href')) {
                return;
              }
              target = target.parentElement;
            }
            var w = Math.max(1, window.innerWidth || state.viewportWidth || 1);
            var h = Math.max(1, window.innerHeight || 1);
            post('tap', {
              xFraction: Math.min(1, Math.max(0, ev.clientX / w)),
              yFraction: Math.min(1, Math.max(0, ev.clientY / h))
            });
          }, false);
        })();
        """
    }

    /// Injects viewport meta, reader `<style>`, and bridge `<script>` into raw XHTML/HTML bytes
    /// before the first WebKit paint so dark/sepia themes render with zero flash of unstyled content.
    public static func injectReaderAssets(
        into html: String,
        css: String,
        script: String
    ) -> String {
        let headInjection = """
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no"/>
        <style id="\(styleElementID)">\(css)</style>
        """
        let bodyInjection = """
        <script id="\(scriptElementID)">\(script)</script>
        """

        var output = html

        if let headClose = output.range(of: "</head>", options: .caseInsensitive) {
            output.insert(contentsOf: "\n\(headInjection)\n", at: headClose.lowerBound)
        } else if let bodyOpen = output.range(of: "<body", options: .caseInsensitive) {
            output.insert(contentsOf: "<head>\(headInjection)</head>", at: bodyOpen.lowerBound)
        } else {
            output = "\(headInjection)\n\(output)"
        }

        if let bodyClose = output.range(of: "</body>", options: .caseInsensitive) {
            output.insert(contentsOf: "\n\(bodyInjection)\n", at: bodyClose.lowerBound)
        } else {
            output.append("\n\(bodyInjection)")
        }

        return output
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
        String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .isoLatin1)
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
