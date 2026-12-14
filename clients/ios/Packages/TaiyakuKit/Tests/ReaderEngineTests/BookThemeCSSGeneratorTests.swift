import CoreGraphics
import Foundation
import JavaScriptCore
import Testing
@testable import CoreModels
@testable import ReaderEngine

struct BookThemeCSSGeneratorTests {
    @Test func testGeneratesSingleColumnPagedCSSWithExactStrideMath() {
        let prefs = BookReaderPreferences(
            theme: .sepia,
            fontFamily: .charter,
            fontSize: 20,
            lineSpacing: 1.6,
            marginSize: .normal,
            textAlignment: .justified,
            pageTransition: .slide,
            layoutMode: .paged,
            twoColumnOnWideScreens: true,
            overridePublisherColors: true
        )
        let metrics = BookViewportMetrics(
            width: 390,
            height: 844,
            topInset: 56,
            bottomInset: 44
        )
        let css = BookThemeCSSGenerator.makeCSS(preferences: prefs, metrics: metrics)

        // Exact theme colors applied with publisher override.
        #expect(css.contains(BookTheme.sepia.backgroundHex))
        #expect(css.contains(BookTheme.sepia.textHex))
        #expect(css.contains(BookTheme.sepia.linkHex))

        // Font stack, size, spacing, and alignment applied.
        #expect(css.contains("\"Charter\""))
        #expect(css.contains("font-size: 20.0px !important"))
        #expect(css.contains("line-height: 1.60 !important"))
        #expect(css.contains("text-align: justify !important"))

        // Single-column pagination on phone width: column-width = 390 - 2*24 = 342px, column-gap = 48px.
        #expect(BookThemeCSSGenerator.columnCount(for: prefs, viewportWidth: 390) == 1)
        #expect(css.contains("column-width: 342.00px !important"))
        #expect(css.contains("column-gap: 48.00px !important"))
    }

    @Test func testGeneratesTwoColumnSpreadCSSOnWideIPadViewport() {
        let prefs = BookReaderPreferences(
            theme: .oledBlack,
            fontFamily: .publisher,
            fontSize: 18,
            lineSpacing: 1.5,
            marginSize: .wide,
            textAlignment: .publisher,
            pageTransition: .instant,
            layoutMode: .paged,
            twoColumnOnWideScreens: true,
            overridePublisherColors: true
        )
        let metrics = BookViewportMetrics(width: 1024, height: 768, topInset: 48, bottomInset: 40)
        #expect(BookThemeCSSGenerator.columnCount(for: prefs, viewportWidth: 1024) == 2)

        let css = BookThemeCSSGenerator.makeCSS(preferences: prefs, metrics: metrics)
        // Publisher font leaves out forced font-family override.
        #expect(!css.contains("font-family:"))
        // Margin is 38px -> 2 columns: colWidth = (1024 - 4*38)/2 = 436.00px, gap = 76.00px.
        #expect(css.contains("column-width: 436.00px !important"))
        #expect(css.contains("column-gap: 76.00px !important"))
        #expect(css.contains("#000000"))
    }

    @Test func testScrollModeDisablesMultiColumnPagination() {
        let prefs = BookReaderPreferences(layoutMode: .scroll)
        let metrics = BookViewportMetrics(width: 390, height: 844, topInset: 48, bottomInset: 40)
        let css = BookThemeCSSGenerator.makeCSS(preferences: prefs, metrics: metrics)
        #expect(css.contains("column-width: auto !important"))
        #expect(css.contains("height: auto !important"))
    }

    @Test func testInjectsStyleAndScriptIntoXHTMLWithoutBreakingXMLDeclaration() {
        let xhtml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head><title>Chapter 1</title></head>
          <body><p>Hello world</p></body>
        </html>
        """
        let injected = BookThemeCSSGenerator.injectReaderAssets(
            into: xhtml,
            css: "body { color: #111; }",
            script: "window.__ready = true;"
        )
        #expect(injected.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"))
        #expect(injected.contains("<style id=\"taiyaku-reader-style\">"))
        #expect(injected.contains("body { color: #111; }"))
        #expect(injected.contains("<script id=\"taiyaku-reader-script\">"))
        #expect(injected.contains("window.__ready = true;"))
        // Style placed before </head> and script before </body>.
        let styleRange = injected.range(of: "taiyaku-reader-style")!
        let headEndRange = injected.range(of: "</head>")!
        let scriptRange = injected.range(of: "taiyaku-reader-script")!
        let bodyEndRange = injected.range(of: "</body>")!
        #expect(styleRange.lowerBound < headEndRange.lowerBound)
        #expect(scriptRange.lowerBound < bodyEndRange.lowerBound)
    }

    @Test func testInjectsIntoMinimalHTMLFragmentMissingHeadAndBody() {
        let fragment = "<p>Bare paragraph</p>"
        let injected = BookThemeCSSGenerator.injectReaderAssets(
            into: fragment,
            css: "p { margin: 0; }",
            script: "console.log(1);"
        )
        #expect(injected.contains("<style id=\"taiyaku-reader-style\">"))
        #expect(injected.contains("<script id=\"taiyaku-reader-script\">"))
        #expect(injected.contains("Bare paragraph"))
    }

    @Test func testTapZoneCalculatorHandlesLTRAndRTL() {
        #expect(BookTapZoneCalculator.action(forXFraction: 0.10, isRTL: false) == .previousPage)
        #expect(BookTapZoneCalculator.action(forXFraction: 0.50, isRTL: false) == .toggleHUD)
        #expect(BookTapZoneCalculator.action(forXFraction: 0.90, isRTL: false) == .nextPage)

        #expect(BookTapZoneCalculator.action(forXFraction: 0.10, isRTL: true) == .nextPage)
        #expect(BookTapZoneCalculator.action(forXFraction: 0.50, isRTL: true) == .toggleHUD)
        #expect(BookTapZoneCalculator.action(forXFraction: 0.90, isRTL: true) == .previousPage)
        #expect(BookTapZoneCalculator.action(forXFraction: .nan, isRTL: false) == .toggleHUD)
    }

    @Test func testViewportMetricsAndCSSGuardNonFiniteInputs() {
        let metrics = BookViewportMetrics(
            width: .nan,
            height: .infinity,
            topInset: -.infinity,
            bottomInset: .nan
        )
        #expect(metrics.width.isFinite && metrics.width >= 200)
        #expect(metrics.height.isFinite && metrics.height >= 200)
        #expect(metrics.topInset.isFinite && metrics.topInset >= 16)
        #expect(metrics.bottomInset.isFinite && metrics.bottomInset >= 24)

        var prefs = BookReaderPreferences.default
        prefs.fontSize = .nan
        prefs.lineSpacing = .infinity
        let css = BookThemeCSSGenerator.makeCSS(preferences: prefs, metrics: metrics)
        let script = BookThemeCSSGenerator.makeBridgeScript(viewportWidth: .nan, isPaged: true)
        #expect(css.contains("font-size: 18.0px !important"))
        #expect(css.contains("line-height: 1.50 !important"))
        #expect(!css.lowercased().contains("nanpx"))
        #expect(!css.lowercased().contains("infpx"))
        #expect(script.contains("viewportWidth: 200.00"))
        #expect(BookThemeCSSGenerator.columnCount(for: prefs, viewportWidth: .infinity) == 1)
        #expect(BookThemeCSSGenerator.columnCount(for: prefs, viewportWidth: .nan) == 1)
    }

    @Test func testNonHTMLSpineDocumentWrapsRasterAndSVGWithBridgeInjection() {
        let rasterURL = URL(string: "taiyaku-epub://book/OEBPS/Images/cover.jpg")!
        let rasterDoc = BookThemeCSSGenerator.makeNonHTMLSpineDocument(
            data: Data([0xFF, 0xD8, 0xFF]),
            mimeType: "image/jpeg",
            rawResourceURL: rasterURL
        )
        let injectedRaster = BookThemeCSSGenerator.injectReaderAssets(
            into: rasterDoc,
            css: "body {}",
            script: "window.__ready=true;"
        )
        #expect(injectedRaster.contains("<img src=\"taiyaku-epub://book/OEBPS/Images/cover.jpg\""))
        #expect(injectedRaster.contains("id=\"taiyaku-reader-style\""))
        #expect(injectedRaster.contains("id=\"taiyaku-reader-script\""))

        let svgBytes = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 1200">
          <image href="../Images/cover.jpg" width="800" height="1200"/>
        </svg>
        """.utf8)
        let svgDoc = BookThemeCSSGenerator.makeNonHTMLSpineDocument(
            data: svgBytes,
            mimeType: "image/svg+xml",
            rawResourceURL: URL(string: "taiyaku-epub://book/OEBPS/Text/cover.svg")!
        )
        let injectedSVG = BookThemeCSSGenerator.injectReaderAssets(
            into: svgDoc,
            css: "body {}",
            script: "window.__ready=true;"
        )
        #expect(injectedSVG.contains("<svg xmlns=\"http://www.w3.org/2000/svg\""))
        #expect(injectedSVG.contains("<image href=\"../Images/cover.jpg\""))
        #expect(injectedSVG.contains("id=\"taiyaku-reader-script\""))
        // Only the outer XHTML wrapper should start with <?xml, not a nested prolog inside <body>.
        #expect(injectedSVG.components(separatedBy: "<?xml").count == 2)
    }

    @Test func testBridgeScriptPadsDocumentWidthToExactPageMultiple() {
        let script = BookThemeCSSGenerator.makeBridgeScript(viewportWidth: 1376, isPaged: true)
        #expect(script.contains("syncPagedWidth"))
        #expect(script.contains("taiyaku-col-pad"))
        #expect(!script.contains("setProperty('min-width'"))
    }

    @Test func testChapterBoundaryDetectorHandlesRapidSwipesAndOddColumnSpreads() {
        // 1. Swiping from page N-2 -> N-1 lands on N-1 without skipping the last page.
        let landOnLast = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 1,
            pageCount: 3,
            viewportWidth: 1376,
            contentWidth: 4128,
            contentOffsetX: 1500,
            targetOffsetX: 2752,
            velocityX: 0.9
        )
        #expect(landOnLast == .stayInChapter(targetPage: 2))

        // 2. Immediately swiping again while already heading to / on page N-1 advances to next chapter.
        let rapidNext = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 2,
            pageCount: 3,
            viewportWidth: 1376,
            contentWidth: 4128,
            contentOffsetX: 2752,
            targetOffsetX: 2752,
            velocityX: 0.45
        )
        #expect(rapidNext == .nextChapter)

        // 3. Odd-column 2-column iPad spread where contentWidth is 2020px (< 2 * 1376 = 2752px):
        // resting at actualMaxOffsetX (644px) resolves to last page (1) and flicking advances.
        let oddColumnPage = BookChapterBoundaryDetector.pageIndex(
            forOffsetX: 644,
            viewportWidth: 1376,
            contentWidth: 2020,
            pageCount: 2
        )
        #expect(oddColumnPage == 1)

        let oddColumnNext = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 1,
            pageCount: 2,
            viewportWidth: 1376,
            contentWidth: 2020,
            contentOffsetX: 660,
            targetOffsetX: 644,
            velocityX: 0.4
        )
        #expect(oddColumnNext == .nextChapter)

        // 4. Single-page chapter (cover/title page) advances forward or backward on modest flick.
        let singleForward = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 0,
            pageCount: 1,
            viewportWidth: 1376,
            contentWidth: 1376,
            contentOffsetX: 12,
            targetOffsetX: 0,
            velocityX: 0.35
        )
        #expect(singleForward == .nextChapter)

        let singleBackward = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 0,
            pageCount: 1,
            viewportWidth: 1376,
            contentWidth: 1376,
            contentOffsetX: -12,
            targetOffsetX: 0,
            velocityX: -0.35
        )
        #expect(singleBackward == .previousChapter)

        // 5. Backward flick from page 0 on multi-page chapter turns to previous chapter,
        // while swiping from page 1 -> 0 lands on page 0 without skipping.
        let landOnFirst = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 1,
            pageCount: 3,
            viewportWidth: 1376,
            contentWidth: 4128,
            contentOffsetX: 1200,
            targetOffsetX: 0,
            velocityX: -0.9
        )
        #expect(landOnFirst == .stayInChapter(targetPage: 0))

        let rapidPrev = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 0,
            pageCount: 3,
            viewportWidth: 1376,
            contentWidth: 4128,
            contentOffsetX: -16,
            targetOffsetX: 0,
            velocityX: -0.4
        )
        #expect(rapidPrev == .previousChapter)

        // 6. Over-pulling past a boundary and then flicking back to cancel stays in chapter.
        let cancelledForward = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 2,
            pageCount: 3,
            viewportWidth: 1376,
            contentWidth: 4128,
            contentOffsetX: 2790,
            targetOffsetX: 2752,
            velocityX: -0.45
        )
        #expect(cancelledForward == .stayInChapter(targetPage: 2))

        let cancelledBackward = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 0,
            pageCount: 3,
            viewportWidth: 1376,
            contentWidth: 4128,
            contentOffsetX: -36,
            targetOffsetX: 0,
            velocityX: 0.45
        )
        #expect(cancelledBackward == .stayInChapter(targetPage: 0))
    }

    @Test func testCSSIncludesSearchHighlightStyleAndPreservesItUnderPublisherColorOverride() {
        #expect(BookThemeCSSGenerator.searchHitClassName == "taiyaku-search-hit")
        let metrics = BookViewportMetrics(width: 390, height: 844, topInset: 52, bottomInset: 44)

        for theme in BookTheme.allCases {
            for overridePublisherColors in [true, false] {
                let prefs = BookReaderPreferences(
                    theme: theme,
                    overridePublisherColors: overridePublisherColors
                )
                let css = BookThemeCSSGenerator.makeCSS(preferences: prefs, metrics: metrics)

                #expect(css.contains("mark.taiyaku-search-hit"))
                if theme.isDark {
                    #expect(css.contains("rgba(232, 168, 72, 0.38)"))
                    #expect(css.contains("#FFFFFF"))
                } else {
                    #expect(css.contains("rgba(255, 204, 64, 0.45)"))
                    #expect(css.contains("#1A1A1A"))
                }
                if overridePublisherColors {
                    #expect(css.contains(":not(mark.taiyaku-search-hit)"))
                }
            }
        }
    }

    @Test func testBridgeScriptDefinesSearchHighlightAPIsAndValidJavaScript() {
        let script = BookThemeCSSGenerator.makeBridgeScript(viewportWidth: 390, isPaged: true)

        #expect(script.contains("highlightSearchMatch"))
        #expect(script.contains("clearSearchHighlight"))
        for skippedTag in ["rt", "rp", "script", "style", "noscript", "svg"] {
            #expect(script.contains(skippedTag))
        }
        #expect(script.contains("NFKC"))
        #expect(script.contains("ß"))
        #expect(script.contains("ς"))
        #expect(script.contains("ı"))
        #expect(script.contains("0307"))
        #expect(script.lowercased().contains("fe00"))
        #expect(script.contains(".normalize()"))

        let context = JSContext()!
        var exceptionMessage: String?
        context.exceptionHandler = { _, exception in
            exceptionMessage = exception?.toString()
        }
        context.setObject(script, forKeyedSubscript: "__taiyakuBridgeSource" as NSString)
        context.evaluateScript("new Function(__taiyakuBridgeSource);")
        #expect(exceptionMessage == nil)
    }

    @Test func testBridgeScriptAnchorsOnActiveSearchHitDuringReflow() {
        let script = BookThemeCSSGenerator.makeBridgeScript(viewportWidth: 1024, isPaged: true)
        guard let captureRange = script.range(of: "function captureAnchor()"),
              let restoreRange = script.range(of: "function restoreAnchor(")
        else {
            Issue.record("Missing captureAnchor or restoreAnchor in bridge script")
            return
        }
        let captureBody = String(script[captureRange.lowerBound..<restoreRange.lowerBound])
        #expect(captureBody.contains("mark.taiyaku-search-hit"))
    }

    @Test func testBridgeScriptSearchHighlightRuntimeDOMAndFoldingParity() {
        let script = BookThemeCSSGenerator.makeBridgeScript(viewportWidth: 400, isPaged: true)
        let context = JSContext()!
        var exceptionMessage: String?
        context.exceptionHandler = { _, exception in
            exceptionMessage = exception?.toString()
        }

        // Minimal DOM + CSSOM shim inside JavaScriptCore to execute the real bridge script.
        let domShim = """
        var window = this;
        window.innerWidth = 400;
        window.innerHeight = 800;
        window.scrollX = 0;
        window.scrollY = 0;
        window.scrollTo = function(x, y) { window.scrollX = x; window.scrollY = y; };
        window.requestAnimationFrame = function() {};
        window.addEventListener = function() {};
        var NodeFilter = { SHOW_TEXT: 4 };

        function MockNode(nodeType) {
          this.nodeType = nodeType;
          this.parentNode = null;
          this.childNodes = [];
          this.firstChild = null;
          this.nextSibling = null;
          this._rect = { left: 0, right: 100, top: 0, bottom: 20, width: 100, height: 20 };
        }
        MockNode.prototype.relayout = function() {
          for (var i = 0; i < this.childNodes.length; i++) {
            this.childNodes[i].parentNode = this;
            this.childNodes[i].nextSibling = (i + 1 < this.childNodes.length) ? this.childNodes[i + 1] : null;
          }
          this.firstChild = this.childNodes.length > 0 ? this.childNodes[0] : null;
        };
        MockNode.prototype.appendChild = function(child) {
          if (child.parentNode) { child.parentNode.removeChild(child); }
          this.childNodes.push(child);
          this.relayout();
          return child;
        };
        MockNode.prototype.insertBefore = function(newNode, refNode) {
          if (newNode.parentNode) { newNode.parentNode.removeChild(newNode); }
          var idx = refNode ? this.childNodes.indexOf(refNode) : -1;
          if (idx === -1) {
            this.childNodes.push(newNode);
          } else {
            this.childNodes.splice(idx, 0, newNode);
          }
          this.relayout();
          return newNode;
        };
        MockNode.prototype.removeChild = function(child) {
          var idx = this.childNodes.indexOf(child);
          if (idx !== -1) {
            this.childNodes.splice(idx, 1);
            child.parentNode = null;
            child.nextSibling = null;
            this.relayout();
          }
          return child;
        };
        MockNode.prototype.contains = function(target) {
          var cur = target;
          while (cur) {
            if (cur === this) { return true; }
            cur = cur.parentNode;
          }
          return false;
        };
        MockNode.prototype.normalize = function() {
          var i = 0;
          while (i < this.childNodes.length) {
            var c = this.childNodes[i];
            if (c.nodeType === 3) {
              if (!c.nodeValue) {
                this.removeChild(c);
                continue;
              }
              while (i + 1 < this.childNodes.length && this.childNodes[i + 1].nodeType === 3) {
                c.nodeValue += this.childNodes[i + 1].nodeValue;
                this.removeChild(this.childNodes[i + 1]);
              }
            } else if (c.nodeType === 1) {
              c.normalize();
            }
            i++;
          }
        };

        function TextNode(text) {
          MockNode.call(this, 3);
          this.nodeValue = text;
        }
        TextNode.prototype = Object.create(MockNode.prototype);
        TextNode.prototype.splitText = function(offset) {
          var right = new TextNode(this.nodeValue.slice(offset));
          this.nodeValue = this.nodeValue.slice(0, offset);
          if (this.parentNode) {
            this.parentNode.insertBefore(right, this.nextSibling);
          }
          return right;
        };

        function ElementNode(tag) {
          MockNode.call(this, 1);
          this.tagName = tag.toUpperCase();
          this.attrs = {};
          this.id = '';
          this.scrollWidth = 1200;
          this.scrollHeight = 800;
        }
        ElementNode.prototype = Object.create(MockNode.prototype);
        ElementNode.prototype.setAttribute = function(k, v) {
          this.attrs[k] = v;
          if (k === 'id') { this.id = v; }
        };
        ElementNode.prototype.getAttribute = function(k) {
          return this.attrs[k] || null;
        };
        ElementNode.prototype.getBoundingClientRect = function() {
          return {
            left: this._rect.left - window.scrollX,
            right: this._rect.right - window.scrollX,
            top: this._rect.top - window.scrollY,
            bottom: this._rect.bottom - window.scrollY,
            width: this._rect.width,
            height: this._rect.height
          };
        };
        ElementNode.prototype.getClientRects = function() {
          return [this.getBoundingClientRect()];
        };
        ElementNode.prototype.querySelectorAll = function(selector) {
          var out = [];
          function matches(el, sel) {
            if (sel === 'mark.taiyaku-search-hit') {
              return el.tagName === 'MARK' && (el.attrs['class'] || '').split(/\\s+/).indexOf('taiyaku-search-hit') !== -1;
            }
            var parts = sel.split(',').map(function(s) { return s.trim().toUpperCase(); });
            return parts.indexOf(el.tagName) !== -1;
          }
          function walk(node) {
            for (var i = 0; i < node.childNodes.length; i++) {
              var ch = node.childNodes[i];
              if (ch.nodeType === 1) {
                if (matches(ch, selector)) { out.push(ch); }
                walk(ch);
              }
            }
          }
          walk(this);
          return out;
        };
        ElementNode.prototype.querySelector = function(selector) {
          return this.querySelectorAll(selector)[0] || null;
        };

        var document = {
          readyState: 'loading',
          documentElement: new ElementNode('html'),
          head: new ElementNode('head'),
          body: new ElementNode('body'),
          addEventListener: function() {},
          createElementNS: function(ns, tag) { return new ElementNode(tag); },
          createElement: function(tag) { return new ElementNode(tag); },
          getElementById: function(id) {
            var all = document.documentElement.querySelectorAll('div, style, p');
            for (var i = 0; i < all.length; i++) {
              if (all[i].id === id) { return all[i]; }
            }
            return null;
          },
          querySelectorAll: function(sel) { return document.body.querySelectorAll(sel); },
          createTreeWalker: function(root, whatToShow) {
            var list = [];
            function walk(node) {
              for (var i = 0; i < node.childNodes.length; i++) {
                var c = node.childNodes[i];
                if (whatToShow === 4 && c.nodeType === 3) { list.push(c); }
                walk(c);
              }
            }
            walk(root);
            var idx = -1;
            return {
              nextNode: function() {
                idx++;
                return idx < list.length ? list[idx] : null;
              }
            };
          }
        };
        document.documentElement.appendChild(document.head);
        document.documentElement.appendChild(document.body);
        """

        context.evaluateScript(domShim)
        #expect(exceptionMessage == nil)
        context.evaluateScript(script)
        #expect(exceptionMessage == nil)

        // Build test DOM:
        // <p>私は<ruby>\n  漢<rp>(</rp><rt>かん</rt><rp>)</rp>\n  字<rt>じ</rt>\n</ruby>とｶﾞﾗｽとStraße。</p>
        // <p>quick\n  brown</p><p>jumps</p>
        // <pre>a   b\nc</pre>
        // <p>line1<br/>line2</p>
        // <script>漢字 ignored</script><svg><text>漢字 svg</text></svg>
        let buildDOMJS = """
        function makeEl(tag, children) {
          var el = new ElementNode(tag);
          for (var i = 0; i < (children || []).length; i++) {
            var c = children[i];
            el.appendChild(typeof c === 'string' ? new TextNode(c) : c);
          }
          return el;
        }
        var pRuby = makeEl('p', [
          '私は',
          makeEl('ruby', [
            '\\n  漢',
            makeEl('rp', ['(']),
            makeEl('rt', ['かん']),
            makeEl('rp', [')']),
            '\\n  字',
            makeEl('rt', ['じ']),
            '\\n'
          ]),
          'とｶﾞﾗｽとStraßeとStraße。'
        ]);
        pRuby._rect = { left: 520, right: 760, top: 40, bottom: 80, width: 240, height: 40 };
        var p1 = makeEl('p', ['quick\\n  brown']);
        p1._rect = { left: 820, right: 980, top: 40, bottom: 80, width: 160, height: 40 };
        var p2 = makeEl('p', ['jumps']);
        var pre = makeEl('pre', ['a   b\\nc']);
        var pCode = makeEl('p', ['use ', makeEl('code', ['x   y']), ' now']);
        var pBr = makeEl('p', ['line1', makeEl('br', []), 'line2']);
        var pUnicode = makeEl('p', ['葛\\u{E0100}飾 ㈱東京 İ ı ς ﬃﬃﬃ']);
        var scr = makeEl('script', ['漢字 ignored']);
        var svg = makeEl('svg', [makeEl('text', ['漢字 svg'])]);
        document.body.appendChild(pRuby);
        document.body.appendChild(p1);
        document.body.appendChild(p2);
        document.body.appendChild(pre);
        document.body.appendChild(pCode);
        document.body.appendChild(pBr);
        document.body.appendChild(pUnicode);
        document.body.appendChild(scr);
        document.body.appendChild(svg);
        """
        context.evaluateScript(buildDOMJS)
        #expect(exceptionMessage == nil)

        // 1. Furigana reading must return found: false; kanji inside ruby must highlight both nodes.
        let rtMiss = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('かんじ', 0, 0)")!
        #expect(rtMiss.objectForKeyedSubscript("found").toBool() == false)

        let rubyHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('漢字', 0, 0)")!
        #expect(rubyHit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit').length")!.toInt32() == 2)
        let markedKanji = context.evaluateScript("Array.prototype.map.call(document.querySelectorAll('mark.taiyaku-search-hit'), function(m) { return m.firstChild.nodeValue; }).join('')")!.toString()
        #expect(markedKanji == "漢字")
        #expect(context.evaluateScript("pRuby.querySelectorAll('rt').length")!.toInt32() == 2)

        // 2. Half-width kana + voiced mark ("ガラス" -> "ｶﾞﾗｽ") highlights original text.
        let kanaHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('ガラス', 0, 0)")!
        #expect(kanaHit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].firstChild.nodeValue")!.toString() == "ｶﾞﾗｽ")

        // 3. Length-changing fold "strasse" occurrence 1 highlights second "Straße"; OOB occurrence falls back by offset.
        let strasseHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('strasse', 1, 0)")!
        #expect(strasseHit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].firstChild.nodeValue")!.toString() == "Straße")
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].nextSibling.nodeValue")!.toString() == "。")

        let fallbackHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('strasse', 99, 100)")!
        #expect(fallbackHit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit').length")!.toInt32() == 1)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].firstChild.nodeValue")!.toString() == "Straße")
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].nextSibling.nodeValue")!.toString() == "。")
        #expect(context.evaluateScript("pRuby.childNodes[2].nodeValue")!.toString() == "とｶﾞﾗｽとStraßeと")

        let fallbackFirstHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('strasse', 99, 0)")!
        #expect(fallbackFirstHit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].firstChild.nodeValue")!.toString() == "Straße")
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].nextSibling.nodeValue")!.toString() == "とStraße。")

        // 4. Paragraph boundary + whitespace collapse ("quick brown jumps") & <br/> ("line1 line2") & <pre>/<code> preservation.
        let blockHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('brown jumps', 0, 0)")!
        #expect(blockHit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit').length")!.toInt32() == 2)

        let brHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('line1 line2', 0, 0)")!
        #expect(brHit.objectForKeyedSubscript("found").toBool() == true)

        let preCollapsedMiss = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('a b', 0, 0)")!
        #expect(preCollapsedMiss.objectForKeyedSubscript("found").toBool() == false)

        let preMatch = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('b', 0, 0)")!
        #expect(preMatch.objectForKeyedSubscript("found").toBool() == true)

        let codeCollapsedMiss = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('x y', 0, 0)")!
        #expect(codeCollapsedMiss.objectForKeyedSubscript("found").toBool() == false)

        // 5. Astral variation selector, NFKC ㈱ -> (株), İ/ı/ς, and shared ligature occurrences.
        let ivsHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('葛飾', 0, 0)")!
        #expect(ivsHit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].firstChild.nodeValue")!.toString() == "葛\u{E0100}飾")

        let kabuHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('株', 0, 0)")!
        #expect(kabuHit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].firstChild.nodeValue")!.toString() == "㈱")

        let dottedIHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('i i σ', 0, 0)")!
        #expect(dottedIHit.objectForKeyedSubscript("found").toBool() == true)

        let ligatureHit1 = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('if', 1, 0)")!
        #expect(ligatureHit1.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].firstChild.nodeValue")!.toString() == "ﬃﬃ")

        // 6. Reflow via applyStyle anchors on active on-screen <mark> and keeps it on screen (paged & scroll).
        context.evaluateScript("""
        window.__taiyakuReader.highlightSearchMatch('quick brown', 0, 0);
        var mark = document.querySelectorAll('mark.taiyaku-search-hit')[0];
        mark._rect = { left: 820, right: 920, top: 40, bottom: 80, width: 100, height: 40 };
        window.scrollX = 800;
        """)
        let reflowMetrics = context.evaluateScript("window.__taiyakuReader.applyStyle('body {}', 400, true)")!
        #expect(reflowMetrics.objectForKeyedSubscript("currentPage").toInt32() == 2)

        context.evaluateScript("""
        window.__taiyakuReader.applyStyle('body {}', 400, false);
        var scrollMark = document.querySelectorAll('mark.taiyaku-search-hit')[0];
        scrollMark._rect = { left: 20, right: 120, top: 500, bottom: 540, width: 100, height: 40 };
        window.scrollX = 0;
        window.scrollY = 0;
        """)
        let scrollReflow = context.evaluateScript("window.__taiyakuReader.applyStyle('body {}', 400, false)")!
        #expect(scrollReflow.objectForKeyedSubscript("pageCount").toInt32() == 1)
        #expect(context.evaluateScript("window.scrollY")!.toDouble() == 260)

        // Multi-mark hit spanning a column/viewport edge picks the first visible <mark> during captureAnchor.
        // Place multiMarks[1] on page 1 (distinct from p1._rect on page 2) so the test proves the mark anchored it.
        context.evaluateScript("""
        window.__taiyakuReader.applyStyle('body {}', 400, true);
        window.__taiyakuReader.highlightSearchMatch('brown jumps', 0, 0);
        var multiMarks = document.querySelectorAll('mark.taiyaku-search-hit');
        multiMarks[0]._rect = { left: 100, right: 200, top: 40, bottom: 80, width: 100, height: 40 };
        multiMarks[1]._rect = { left: 420, right: 520, top: 40, bottom: 80, width: 100, height: 40 };
        window.scrollX = 400;
        """)
        let multiMarkReflow = context.evaluateScript("window.__taiyakuReader.applyStyle('body {}', 400, true)")!
        #expect(multiMarkReflow.objectForKeyedSubscript("currentPage").toInt32() == 1)

        // 7. clearSearchHighlight unwraps and normalizes Text nodes back cleanly.
        context.evaluateScript("window.__taiyakuReader.clearSearchHighlight()")
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit').length")!.toInt32() == 0)
        #expect(context.evaluateScript("p1.childNodes.length")!.toInt32() == 1)
        #expect(context.evaluateScript("p1.firstChild.nodeValue")!.toString() == "quick\n  brown")
        #expect(exceptionMessage == nil)
    }
}
