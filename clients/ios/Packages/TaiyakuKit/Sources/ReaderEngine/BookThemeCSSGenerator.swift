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
            body *:not(a):not(a *):not(svg):not(svg *) {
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

        return """
        \(layoutCSS)
        \(colorOverrideCSS)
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

          window.__taiyakuReader = {
            computeMetrics: computeMetrics,
            applyStyle: applyStyle,
            scrollToProgress: scrollToProgress,
            scrollToFragment: scrollToFragment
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
