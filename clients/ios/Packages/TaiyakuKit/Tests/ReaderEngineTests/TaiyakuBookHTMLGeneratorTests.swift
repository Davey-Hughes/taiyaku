import Foundation
import JavaScriptCore
import Testing
@testable import CoreModels
@testable import ReaderEngine
@testable import TaiyakuAPI

struct TaiyakuBookHTMLGeneratorTests {
    @Test func testUTF16SurrogatePairsAndTrailingZeroWidthImageMark() {
        let block = TaiyakuBookBlock(
            text: "😀漢字",
            heading: false,
            sentences: [[0, 4]],
            marks: [
                .italic(start: 0, end: 2),
                .ruby(start: 2, end: 4, reading: "かんじ"),
                .image(start: 4, end: 4, image: 7, alt: "fig", link: nil),
            ]
        )

        let html = TaiyakuBookHTMLGenerator.renderBlockHTML(
            block: block,
            editionKey: "ja",
            blockIndex: 0,
            firstSentenceIndex: 0,
            schemeHost: "host",
            isVertical: false,
            interlinearProvider: nil
        )

        #expect(html.contains("<i>😀</i>"))
        #expect(html.contains("<ruby>漢字<rt data-aside>かんじ</rt></ruby>"))
        #expect(html.contains("src=\"taiyaku-book://host/image/ja/7\""))
        #expect(html.contains("alt=\"fig\""))

        // Trailing image appears after the ruby closing tag.
        let rubyEnd = html.range(of: "</ruby>")?.upperBound
        let imgStart = html.range(of: "<img ")?.lowerBound
        #expect(rubyEnd != nil && imgStart != nil && imgStart! >= rubyEnd!)

        // Misaligned surrogate-interior offsets must never crash.
        let misaligned = TaiyakuBookBlock(
            text: "😀漢字",
            heading: false,
            sentences: [[1, 3]],
            marks: [.bold(start: 1, end: 3)]
        )
        let safeHTML = TaiyakuBookHTMLGenerator.renderBlockHTML(
            block: misaligned,
            editionKey: "ja",
            blockIndex: 1,
            firstSentenceIndex: 1,
            schemeHost: "host",
            isVertical: false,
            interlinearProvider: nil
        )
        #expect(safeHTML.contains("<b>😀漢</b>"))
    }

    @Test func testMarkNestingOrderMatchesWeb() {
        let block = TaiyakuBookBlock(
            text: "word",
            heading: false,
            sentences: [[0, 4]],
            marks: [
                .ruby(start: 0, end: 4, reading: "r"),
                .sub(start: 0, end: 4),
                .sup(start: 0, end: 4),
                .italic(start: 0, end: 4),
                .bold(start: 0, end: 4),
                .link(start: 0, end: 4, target: TaiyakuBookLinkTarget(note: true, block: 9, url: nil)),
            ]
        )

        let html = TaiyakuBookHTMLGenerator.renderBlockHTML(
            block: block,
            editionKey: "en",
            blockIndex: 2,
            firstSentenceIndex: 0,
            schemeHost: "host",
            isVertical: false,
            interlinearProvider: nil
        )

        #expect(html.contains("<b><i><sup><sub><ruby>word<rt data-aside>r</rt></ruby></sub></sup></i></b></a>"))
        #expect(html.contains("data-link-block=\"9\""))
        #expect(html.contains("data-link-edition=\"en\""))
        #expect(html.contains("data-link-note=\"1\""))
    }

    @Test func testHTMLInjectionEscapingAndStrictCSP() {
        let payload = "<script>alert(1)</script>"
        let book = TaiyakuBookDocument(
            title: payload,
            hub: "en",
            editions: [
                "en": TaiyakuBookEdition(
                    label: "English",
                    language: "en\" onclick=\"evil",
                    blocks: [
                        TaiyakuBookBlock(
                            text: payload,
                            heading: false,
                            sentences: [[0, payload.utf16.count]],
                            marks: [
                                .ruby(start: 0, end: payload.utf16.count, reading: payload),
                                .link(
                                    start: 0,
                                    end: 8,
                                    target: TaiyakuBookLinkTarget(note: false, block: nil, url: "javascript:alert(1)")
                                ),
                            ]
                        ),
                    ],
                    documentStarts: [0],
                    figures: [
                        TaiyakuBookFigure(before: 0, image: 1, alt: payload, isFullPage: false),
                    ]
                ),
            ],
            alignments: []
        )

        let html = TaiyakuBookHTMLGenerator.renderDocument(
            book: book,
            mode: .oneEdition,
            activeEditionKey: "en",
            companionEditionKey: nil,
            preferences: .default,
            viewport: BookViewportMetrics(width: 390, height: 844),
            isVertical: false,
            schemeHost: "host",
            hideInterlinearTranslation: false,
            reduceMotion: false
        )

        #expect(html.contains("<meta http-equiv=\"Content-Security-Policy\" content=\""))
        #expect(html.contains("script-src 'none'"))
        #expect(html.contains("img-src taiyaku-book: data:"))
        #expect(!html.contains("<script>alert(1)</script>"))
        #expect(!html.contains("<script"))
        #expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        #expect(html.contains("alt=\"&lt;script&gt;alert(1)&lt;/script&gt;\""))
        #expect(!html.contains("href=\"javascript:"))
        #expect(!html.contains("data-link-url=\"javascript:"))
        #expect(!html.contains("src=\"http://"))
        #expect(!html.contains("src=\"https://"))
        #expect(html.contains("src=\"taiyaku-book://host/image/en/1\""))
    }

    @Test func testCompareModeRendersAlignedRowsAndResponsiveGridCSS() {
        let book = TaiyakuBookDocument(
            title: "Aligned",
            hub: "ja",
            editions: [
                "ja": TaiyakuBookEdition(
                    label: "Japanese",
                    language: "ja",
                    blocks: [
                        TaiyakuBookBlock(text: "一。", heading: false, sentences: [[0, 2]]),
                        TaiyakuBookBlock(text: "二。", heading: false, sentences: [[0, 2]]),
                    ],
                    documentStarts: [0],
                    figures: [
                        TaiyakuBookFigure(before: 0, image: 3, alt: "ja-fig"),
                    ]
                ),
                "en": TaiyakuBookEdition(
                    label: "English",
                    language: "en",
                    blocks: [
                        TaiyakuBookBlock(text: "One.", heading: false, sentences: [[0, 4]]),
                    ],
                    documentStarts: [0],
                    figures: []
                ),
            ],
            alignments: [
                TaiyakuBookAlignment(
                    to: "en",
                    links: [
                        [0, 1, 0, 1],
                        [1, 2, 1, 1],
                    ],
                    sentences: [
                        [0, 1, 0, 1],
                        [1, 2, 1, 1],
                    ]
                ),
            ]
        )

        let expectedRows = TaiyakuBookEngine.alignedRows(in: book, primary: "ja", companion: "en")
        #expect(expectedRows.count == 2)

        let wideHTML = TaiyakuBookHTMLGenerator.renderDocument(
            book: book,
            mode: .compare,
            activeEditionKey: "ja",
            companionEditionKey: "en",
            preferences: .default,
            viewport: BookViewportMetrics(width: 760, height: 1024),
            isVertical: false,
            schemeHost: "host",
            hideInterlinearTranslation: false,
            reduceMotion: false
        )

        let rowMatches = wideHTML.components(separatedBy: "class=\"taiyaku-row\"").count - 1
        #expect(rowMatches == expectedRows.count)
        #expect(wideHTML.contains("data-column=\"active\""))
        #expect(wideHTML.contains("data-column=\"companion\""))
        #expect(wideHTML.contains("<div class=\"taiyaku-cell\" data-column=\"companion\" data-edition=\"en\" lang=\"en\"></div>"))
        #expect(wideHTML.contains("src=\"taiyaku-book://host/image/ja/3\""))
        #expect(wideHTML.contains("grid-template-columns: minmax(0, 1fr) minmax(0, 1fr)"))

        let narrowCSS = TaiyakuBookHTMLGenerator.makeStyleCSS(
            mode: .compare,
            preferences: .default,
            viewport: BookViewportMetrics(width: 759.9, height: 844),
            isVertical: false,
            hideInterlinearTranslation: false,
            reduceMotion: false
        )
        #expect(!narrowCSS.contains("grid-template-columns: minmax(0, 1fr) minmax(0, 1fr)"))
        #expect(narrowCSS.contains(".taiyaku-row {\n  display: block;"))
    }

    @Test func testInterlinearRendersSharedTranslationOnceAndRespectsHideTranslation() {
        let book = TaiyakuBookDocument(
            title: "Interlinear",
            hub: "ja",
            editions: [
                "ja": TaiyakuBookEdition(
                    label: "Japanese",
                    language: "ja",
                    blocks: [
                        TaiyakuBookBlock(
                            text: "一。二。",
                            heading: false,
                            sentences: [[0, 2], [2, 4]]
                        ),
                    ],
                    documentStarts: [0]
                ),
                "en": TaiyakuBookEdition(
                    label: "English",
                    language: "en",
                    blocks: [
                        TaiyakuBookBlock(
                            text: "One and two.",
                            heading: false,
                            sentences: [[0, 12]]
                        ),
                    ],
                    documentStarts: [0]
                ),
            ],
            alignments: [
                TaiyakuBookAlignment(
                    to: "en",
                    links: [[0, 1, 0, 1]],
                    sentences: [[0, 2, 0, 1]]
                ),
            ]
        )

        let shownHTML = TaiyakuBookHTMLGenerator.renderDocument(
            book: book,
            mode: .interlinear,
            activeEditionKey: "ja",
            companionEditionKey: "en",
            preferences: .default,
            viewport: BookViewportMetrics(width: 390, height: 844),
            isVertical: false,
            schemeHost: "host",
            hideInterlinearTranslation: false,
            reduceMotion: false
        )
        let shownBody = shownHTML.components(separatedBy: "</head>").last ?? shownHTML
        #expect(shownBody.components(separatedBy: "class=\"taiyaku-interlinear\"").count - 1 == 1)
        #expect(shownBody.contains("data-interlinear=\"1\""))
        #expect(!shownBody.contains("data-interlinear=\"0\""))
        #expect(shownBody.contains("One and two."))
        #expect(!shownBody.contains("data-hidden=\"1\""))

        let hiddenHTML = TaiyakuBookHTMLGenerator.renderDocument(
            book: book,
            mode: .interlinear,
            activeEditionKey: "ja",
            companionEditionKey: "en",
            preferences: .default,
            viewport: BookViewportMetrics(width: 390, height: 844),
            isVertical: false,
            schemeHost: "host",
            hideInterlinearTranslation: true,
            reduceMotion: true
        )
        let hiddenBody = hiddenHTML.components(separatedBy: "</head>").last ?? hiddenHTML
        #expect(hiddenBody.components(separatedBy: "class=\"taiyaku-interlinear\"").count - 1 == 1)
        #expect(hiddenBody.contains("data-hidden=\"1\""))
        #expect(hiddenHTML.contains("transition: none"))
    }

    @Test func testOneEditionFullPageFigureVerseLineAndVerticalTateChuYoko() {
        let block = TaiyakuBookBlock(
            text: "12月123日",
            heading: false,
            line: 15,
            sentences: [[0, 7]],
            marks: [.bold(start: 0, end: 2)]
        )
        let book = TaiyakuBookDocument(
            title: "Verse",
            hub: "ja",
            editions: [
                "ja": TaiyakuBookEdition(
                    label: "Japanese",
                    language: "ja",
                    pageProgressionDirection: "rtl",
                    blocks: [block],
                    documentStarts: [0],
                    figures: [
                        TaiyakuBookFigure(before: 0, image: 2, alt: "Cover", isFullPage: true),
                    ]
                ),
            ],
            alignments: []
        )

        let prefs = BookReaderPreferences(layoutMode: .paged, showFurigana: false)
        let html = TaiyakuBookHTMLGenerator.renderDocument(
            book: book,
            mode: .oneEdition,
            activeEditionKey: "ja",
            companionEditionKey: nil,
            preferences: prefs,
            viewport: BookViewportMetrics(width: 390, height: 844),
            isVertical: true,
            schemeHost: "host",
            hideInterlinearTranslation: false,
            reduceMotion: false
        )

        #expect(html.contains("data-page-image=\"1\""))
        #expect(html.contains("class=\"taiyaku-line-num\""))
        #expect(html.contains(">15</span>"))
        #expect(html.contains("<b><span class=\"taiyaku-upright\">12</span></b>"))
        #expect(!html.contains("<span class=\"taiyaku-upright\">123</span>"))
        #expect(!html.contains("<span class=\"taiyaku-upright\">12</span>3"))
        #expect(html.contains("ruby rt, ruby rp { display: none !important; }"))
        #expect(html.contains("writing-mode: vertical-rl !important"))
    }

    /// The bridge's `putFirst` takes the marks of a row for the companion as the active edition from the row itself.
    @Test(arguments: [("hub", "b"), ("b", "hub"), ("b", "c")])
    func testCompareRowsCarryTheMarksOfTheOtherEditionFirst(_ active: String, _ companion: String) throws {
        let rows = Self.compareRowMarks(active: active, companion: companion)
        let otherWayRound = Self.compareRowMarks(active: companion, companion: active)

        try #require(rows.count == 5)
        try #require(otherWayRound.count == 5)
        #expect(rows.map(\.otherBlock) == otherWayRound.map(\.block))
        #expect(rows.map(\.otherPinned) == otherWayRound.map(\.pinned))

        // The two sides differ in the number of a block and in what is pinned, so one cannot stand for the other.
        #expect(rows.map(\.otherBlock) != rows.map(\.block))
        #expect(rows.map(\.otherPinned) != rows.map(\.pinned))
        #expect(rows.contains { $0.otherPinned == "1" })
        // An empty cell starts where the next one does, and only that one is pinned.
        if companion == "b" {
            #expect(rows.map(\.otherPinned) == [nil, "1", nil, "1", nil])
        }
    }

    private struct CompareRowMarks {
        let block: String?
        let pinned: String?
        let otherBlock: String?
        let otherPinned: String?
    }

    /// `b` has one block for the hub's second and third, and none for its fourth. `c` has two for the hub's first.
    private static func compareRowMarks(active: String, companion: String) -> [CompareRowMarks] {
        func edition(_ key: String, blocks: Int) -> TaiyakuBookEdition {
            TaiyakuBookEdition(
                label: key,
                language: nil,
                blocks: (0..<blocks).map { _ in TaiyakuBookBlock(text: "One.", heading: false, sentences: [[0, 4]]) },
                documentStarts: [0],
                figures: []
            )
        }
        let toB = [[0, 1, 0, 1], [1, 3, 1, 2], [3, 4, 2, 2], [4, 5, 2, 3], [5, 6, 3, 4]]
        let toC = [[0, 1, 0, 2], [1, 2, 2, 3], [2, 3, 3, 4], [3, 4, 4, 5], [4, 5, 5, 6], [5, 6, 6, 7]]
        let html = TaiyakuBookHTMLGenerator.renderDocument(
            book: TaiyakuBookDocument(
                title: "Marks",
                hub: "hub",
                editions: ["hub": edition("hub", blocks: 6), "b": edition("b", blocks: 4), "c": edition("c", blocks: 7)],
                alignments: [
                    TaiyakuBookAlignment(to: "b", links: toB, sentences: toB, pins: [[2, 1], [4, 2]]),
                    TaiyakuBookAlignment(to: "c", links: toC, sentences: toC, pins: [[5, 6]]),
                ]
            ),
            mode: .compare,
            activeEditionKey: active,
            companionEditionKey: companion,
            preferences: .default,
            viewport: BookViewportMetrics(width: 760, height: 1024),
            isVertical: false,
            schemeHost: "host",
            hideInterlinearTranslation: false,
            reduceMotion: false
        )
        return html.components(separatedBy: "<div class=\"taiyaku-row\"").dropFirst().map { row in
            let tag = String(row.prefix { $0 != ">" })
            func value(_ name: String) -> String? {
                let parts = tag.components(separatedBy: " \(name)=\"")
                return parts.count > 1 ? parts[1].components(separatedBy: "\"")[0] : nil
            }
            return CompareRowMarks(
                block: value("data-block"),
                pinned: value("data-pinned"),
                otherBlock: value("data-other-block"),
                otherPinned: value("data-other-pinned")
            )
        }
    }

    @Test func testBridgeScriptParsesAndExposesExpectedAPI() {
        let script = TaiyakuBookHTMLGenerator.makeBridgeScript()
        let context = JSContext()!
        var jsError: String?
        context.exceptionHandler = { _, exc in
            jsError = exc?.toString()
        }
        context.evaluateScript("""
        var window = this;
        var document = {
          readyState: 'loading',
          documentElement: { scrollWidth: 390, scrollHeight: 844, appendChild: function() {} },
          body: { scrollWidth: 390, scrollHeight: 844, getAttribute: function() { return null; }, setAttribute: function() {}, removeAttribute: function() {}, querySelectorAll: function() { return []; } },
          head: { appendChild: function() {} },
          getElementById: function() { return null; },
          querySelectorAll: function() { return []; },
          elementFromPoint: function() { return null; },
          createElement: function() { return { setAttribute: function() {}, style: {} }; }
        };
        window.innerWidth = 390;
        window.innerHeight = 844;
        window.scrollX = 0;
        window.scrollY = 0;
        window.scrollTo = function() {};
        window.addEventListener = function() {};
        window.getComputedStyle = function() { return { direction: 'ltr' }; };
        window.webkit = { messageHandlers: { taiyakuBookEngine: { postMessage: function() {} } } };
        """)
        context.evaluateScript(script)
        #expect(jsError == nil, "JS exception: \(jsError ?? "")")

        let expectedMethods = [
            "prepare",
            "computeAnchor",
            "savePlace",
            "scrollToBlock",
            "applyStyle",
            "sidesOnScreen",
            "putFirst",
            "highlightSentencePair",
            "takeSelectedSentence",
            "clearSentenceHighlight",
            "toggleInterlinearReveal",
            "setHideTranslation",
            "highlightSearchMatch",
            "clearSearchHighlight",
            "noteSelection",
            "handleTapAt",
        ]
        for method in expectedMethods {
            let kind = context.evaluateScript("typeof window.__taiyakuBookBridge.\(method)")?.toString()
            #expect(kind == "function", "Expected bridge method \(method) to be a function, got \(kind ?? "nil")")
        }

        // Exercise interactive bridge state transitions against a minimal DOM stub.
        context.evaluateScript("""
        var interlinearEl = {
          attrs: { 'data-interlinear': '1', 'data-hidden': '1' },
          getAttribute: function(k) { return this.attrs[k] || null; },
          setAttribute: function(k, v) { this.attrs[k] = String(v); },
          removeAttribute: function(k) { delete this.attrs[k]; }
        };
        var sentEl = {
          attrs: { 'data-sentence': '1' },
          getAttribute: function(k) { return this.attrs[k] || null; },
          setAttribute: function(k, v) { this.attrs[k] = String(v); },
          removeAttribute: function(k) { delete this.attrs[k]; }
        };
        document.querySelectorAll = function(sel) {
          if (sel.indexOf('data-interlinear="1"') !== -1 || sel === '.taiyaku-interlinear') { return [interlinearEl]; }
          if (sel.indexOf('data-sentence="1"') !== -1) { return [sentEl]; }
          if (sel === '[data-lit]') { return sentEl.attrs['data-lit'] ? [sentEl] : []; }
          return [];
        };
        """)
        let litCount = context.evaluateScript("window.__taiyakuBookBridge.highlightSentencePair('ja', 1, null, 0, 0)")?.toInt32()
        #expect(litCount == 1)
        #expect(context.evaluateScript("sentEl.getAttribute('data-lit')")?.toString() == "1")
        context.evaluateScript("window.__taiyakuBookBridge.clearSentenceHighlight()")
        #expect(context.evaluateScript("sentEl.getAttribute('data-lit') == null")?.toBool() == true)

        let afterReveal = context.evaluateScript("window.__taiyakuBookBridge.toggleInterlinearReveal(1)")?.toBool()
        #expect(afterReveal == false)
        #expect(context.evaluateScript("interlinearEl.getAttribute('data-hidden') == null")?.toBool() == true)
        context.evaluateScript("window.__taiyakuBookBridge.setHideTranslation(true)")
        #expect(context.evaluateScript("interlinearEl.getAttribute('data-hidden')")?.toString() == "1")
        let pageTap = context.evaluateScript("window.__taiyakuBookBridge.handleTapAt(10, 10).kind")?.toString()
        #expect(pageTap == "page")
        #expect(jsError == nil, "JS exception during runtime smoke test: \(jsError ?? "")")
    }

    @Test(arguments: BookEditionViewMode.allCases)
    func testEveryDocumentIsHiddenWhileItLoads(_ mode: BookEditionViewMode) throws {
        func edition(_ language: String) -> TaiyakuBookEdition {
            TaiyakuBookEdition(
                label: language,
                language: language,
                blocks: [TaiyakuBookBlock(text: "One.", heading: false, sentences: [[0, 4]])],
                documentStarts: [0]
            )
        }
        let html = TaiyakuBookHTMLGenerator.renderDocument(
            book: TaiyakuBookDocument(
                title: "Hidden",
                hub: "en",
                editions: ["en": edition("en"), "de": edition("de")],
                alignments: [TaiyakuBookAlignment(to: "de", links: [[0, 1, 0, 1]], sentences: [[0, 1, 0, 1]])]
            ),
            mode: mode,
            activeEditionKey: "en",
            companionEditionKey: mode == .oneEdition ? nil : "de",
            preferences: .default,
            viewport: BookViewportMetrics(width: 1024, height: 768),
            isVertical: false,
            schemeHost: "host",
            hideInterlinearTranslation: false,
            reduceMotion: false
        )

        let parts = html.components(separatedBy: "<style id=\"taiyaku-book-loading\">body{display:none !important}</style>")
        #expect(parts.count == 2)
        #expect(parts[0].contains("<head>") && !parts[0].contains("<body"))
        #expect(html.contains("One."))
    }

    /// Measured before that, the book would have no length and one page.
    @Test(arguments: ["loading", "complete"])
    func testBridgeShowsTheTextBeforeItMeasuresAnything(_ readyState: String) {
        let context = JSContext()!
        var jsError: String?
        context.exceptionHandler = { _, exc in
            jsError = exc?.toString()
        }
        context.evaluateScript("""
        var window = this;
        var events = [];
        var onLoad = null;
        function measured(value) { events.push('measured'); return value; }
        var box = {
          get scrollWidth() { return measured(390); },
          get scrollHeight() { return measured(844); },
          appendChild: function() {}
        };
        var loadingStyle = { parentNode: { removeChild: function(el) { if (el === loadingStyle) { events.push('shown'); } } } };
        var document = {
          readyState: '\(readyState)',
          documentElement: box,
          body: box,
          head: { appendChild: function() {} },
          getElementById: function(id) { return id === 'taiyaku-book-loading' ? loadingStyle : null; },
          querySelectorAll: function() { return []; },
          createElement: function() { return { setAttribute: function() {}, style: {} }; }
        };
        window.innerWidth = 390;
        window.innerHeight = 844;
        window.scrollX = 0;
        window.scrollY = 0;
        window.addEventListener = function(name, listener) { if (name === 'load') { onLoad = listener; } };
        window.webkit = { messageHandlers: { taiyakuBookEngine: { postMessage: function(m) { events.push(m.type); } } } };
        """)
        context.evaluateScript(TaiyakuBookHTMLGenerator.makeBridgeScript())
        if readyState == "loading" {
            #expect(context.evaluateScript("events.length")?.toInt32() == 0)
            context.evaluateScript("onLoad()")
        }

        #expect(jsError == nil, "JS exception: \(jsError ?? "")")
        let events = context.evaluateScript("events")?.toArray() as? [String] ?? []
        #expect(events.first == "shown")
        #expect(events.contains("measured"))
        #expect(events.last == "ready")
    }

    @Test func testBridgeAnchorAndScrollIgnoreCompareRowDivs() {
        let script = TaiyakuBookHTMLGenerator.makeBridgeScript()
        let context = JSContext()!
        var jsError: String?
        context.exceptionHandler = { _, exc in
            jsError = exc?.toString()
        }
        context.evaluateScript("""
        var window = this;
        var lastScrollY = null;
        var queriedSelectors = [];
        var styleEl = { textContent: '' };

        function makeEl(tag, attrs, docRect) {
          return {
            tagName: tag,
            attrs: attrs,
            docRect: docRect,
            getAttribute: function(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k) ? this.attrs[k] : null; },
            getBoundingClientRect: function() {
              return {
                top: this.docRect.top - window.scrollY,
                bottom: this.docRect.bottom - window.scrollY,
                left: this.docRect.left - window.scrollX,
                right: this.docRect.right - window.scrollX,
                width: this.docRect.width,
                height: this.docRect.height
              };
            },
            querySelector: function() { return null; }
          };
        }

        // Row 0 is a companion-only gap row with row data-block="1" (primary range 1..<1),
        // colliding with active block 1 in Row 1 (which is a multi-block row holding blocks 0, 1, 2).
        var gapRowDiv = makeEl('DIV', { 'class': 'taiyaku-row', 'data-row': '0', 'data-block': '1' }, { top: 0, bottom: 100, left: 0, right: 760, width: 760, height: 100 });
        var gapCompanionBlock = makeEl('P', { 'data-block': '0', 'data-edition': 'en' }, { top: 0, bottom: 90, left: 400, right: 760, width: 360, height: 90 });
        var multiRowDiv = makeEl('DIV', { 'class': 'taiyaku-row', 'data-row': '1', 'data-block': '0' }, { top: 100, bottom: 400, left: 0, right: 760, width: 760, height: 300 });
        var activeBlock0 = makeEl('P', { 'data-block': '0', 'data-edition': 'ja' }, { top: 100, bottom: 180, left: 0, right: 360, width: 360, height: 80 });
        var activeBlock1 = makeEl('P', { 'data-block': '1', 'data-edition': 'ja' }, { top: 200, bottom: 320, left: 0, right: 360, width: 360, height: 120 });
        var companionBlock1 = makeEl('P', { 'data-block': '1', 'data-edition': 'en' }, { top: 210, bottom: 330, left: 400, right: 760, width: 360, height: 120 });

        var document = {
          readyState: 'loading',
          documentElement: { scrollWidth: 760, scrollHeight: 1000, appendChild: function() {} },
          body: { scrollWidth: 760, scrollHeight: 1000, getAttribute: function() { return null; }, setAttribute: function() {}, removeAttribute: function() {}, querySelectorAll: function() { return []; } },
          head: { appendChild: function() {} },
          getElementById: function(id) { return id === 'taiyaku-book-style' ? styleEl : null; },
          querySelectorAll: function(sel) {
            queriedSelectors.push(sel);
            if (sel === '[data-block]') { return [gapRowDiv, gapCompanionBlock, multiRowDiv, activeBlock0, activeBlock1, companionBlock1]; }
            if (sel === 'p[data-block], h2[data-block]') { return [gapCompanionBlock, activeBlock0, activeBlock1, companionBlock1]; }
            if (sel === 'p[data-edition="ja"][data-block="1"], h2[data-edition="ja"][data-block="1"]') { return [activeBlock1]; }
            if (sel === 'p[data-edition="en"][data-block="1"], h2[data-edition="en"][data-block="1"]') { return [companionBlock1]; }
            if (sel === '[data-column="active"] p[data-block="1"], [data-column="active"] h2[data-block="1"]') { return [activeBlock1]; }
            if (sel === 'p[data-block="1"], h2[data-block="1"]') { return [activeBlock1, companionBlock1]; }
            return [];
          },
          elementFromPoint: function() { return null; },
          createElement: function() { return { setAttribute: function() {}, style: {} }; }
        };
        window.innerWidth = 760;
        window.innerHeight = 800;
        window.scrollX = 0;
        window.scrollY = 0;
        window.scrollTo = function(x, y) { lastScrollY = y; };
        window.addEventListener = function() {};
        window.getComputedStyle = function() { return { direction: 'ltr' }; };
        window.webkit = { messageHandlers: { taiyakuBookEngine: { postMessage: function() {} } } };
        """)
        context.evaluateScript(script)
        #expect(jsError == nil, "JS exception: \(jsError ?? "")")

        // At scroll position 220 (inside multi-block row 1, past block 0), anchor must report block 1 of 'ja'.
        context.evaluateScript("window.__taiyakuBookBridge.prepare({ viewportWidth: 760, viewportHeight: 800, isPaged: false, isVertical: false, mode: 'compare' });")
        context.evaluateScript("window.scrollY = 220;")
        let anchorBlock = context.evaluateScript("window.__taiyakuBookBridge.computeAnchor().blockIndex")?.toInt32()
        let anchorEdition = context.evaluateScript("window.__taiyakuBookBridge.computeAnchor().editionKey")?.toString()
        #expect(anchorBlock == 1)
        #expect(anchorEdition == "ja")

        // applyStyle must restore using savedAnchor.editionKey ('ja') and target activeBlock1 (top 200 -> scroll 176),
        // never gapRowDiv (top 0 -> scroll 0).
        context.evaluateScript("window.__taiyakuBookBridge.applyStyle('body{}', 760, 800, false, false, false);")
        let restoredScroll = context.evaluateScript("lastScrollY")?.toDouble()
        #expect(restoredScroll == 176.0)

        // scrollToBlock without editionKey must prefer [data-column="active"] p[data-block="1"] over gapRowDiv.
        context.evaluateScript("lastScrollY = null; window.__taiyakuBookBridge.scrollToBlock(1, 0, null);")
        #expect(context.evaluateScript("lastScrollY")?.toDouble() == 176.0)

        // scrollToBlock with explicit companion editionKey targets companionBlock1 (top 210 -> scroll 186).
        context.evaluateScript("lastScrollY = null; window.__taiyakuBookBridge.scrollToBlock(1, 0, { editionKey: 'en' });")
        #expect(context.evaluateScript("lastScrollY")?.toDouble() == 186.0)
        #expect(jsError == nil, "JS exception: \(jsError ?? "")")
    }

    @Test func testBridgeHighlightSentencePairLightsBothSidesAndClears() {
        let script = TaiyakuBookHTMLGenerator.makeBridgeScript()
        let context = JSContext()!
        var jsError: String?
        context.exceptionHandler = { _, exc in
            jsError = exc?.toString()
        }
        context.evaluateScript("""
        var window = this;
        function makeSent(edition, index) {
          return {
            edition: edition,
            index: index,
            attrs: { 'data-sentence': String(index) },
            getAttribute: function(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k) ? this.attrs[k] : null; },
            setAttribute: function(k, v) { this.attrs[k] = String(v); },
            removeAttribute: function(k) { delete this.attrs[k]; }
          };
        }
        var allSents = [
          makeSent('ja', 0),
          makeSent('ja', 1),
          makeSent('en', 1),
          makeSent('en', 2),
          makeSent('en', 3)
        ];
        var document = {
          readyState: 'loading',
          documentElement: { scrollWidth: 760, scrollHeight: 844, appendChild: function() {} },
          body: { scrollWidth: 760, scrollHeight: 844, getAttribute: function() { return null; }, setAttribute: function() {}, removeAttribute: function() {}, querySelectorAll: function() { return []; } },
          head: { appendChild: function() {} },
          getElementById: function() { return null; },
          querySelectorAll: function(sel) {
            if (sel === '[data-lit]') {
              return allSents.filter(function(s) { return s.attrs['data-lit'] === '1'; });
            }
            var m = sel.match(/^\\[data-edition="([^"]+)"\\] \\[data-sentence="([0-9]+)"\\]$/);
            if (m) {
              var ed = m[1];
              var idx = parseInt(m[2], 10);
              return allSents.filter(function(s) { return s.edition === ed && s.index === idx; });
            }
            return [];
          },
          elementFromPoint: function() { return null; },
          createElement: function() { return { setAttribute: function() {}, style: {} }; }
        };
        window.innerWidth = 760;
        window.innerHeight = 844;
        window.scrollX = 0;
        window.scrollY = 0;
        window.scrollTo = function() {};
        window.addEventListener = function() {};
        window.getComputedStyle = function() { return { direction: 'ltr' }; };
        window.webkit = { messageHandlers: { taiyakuBookEngine: { postMessage: function() {} } } };
        """)
        context.evaluateScript(script)

        // Seed an older highlight on ja:0 and verify highlightSentencePair replaces it while lighting ja:1 + en:2..4.
        context.evaluateScript("allSents[0].setAttribute('data-lit', '1');")
        let count = context.evaluateScript("window.__taiyakuBookBridge.highlightSentencePair('ja', 1, 'en', 2, 4)")?.toInt32()
        #expect(count == 3)
        #expect(context.evaluateScript("allSents.map(function(s) { return s.attrs['data-lit'] === '1' ? s.edition + ':' + s.index : null; }).filter(Boolean).join(',')")?.toString() == "ja:1,en:2,en:3")

        // Empty target range lights only source.
        let singleCount = context.evaluateScript("window.__taiyakuBookBridge.highlightSentencePair('ja', 0, 'en', 2, 2)")?.toInt32()
        #expect(singleCount == 1)
        #expect(context.evaluateScript("allSents.map(function(s) { return s.attrs['data-lit'] === '1' ? s.edition + ':' + s.index : null; }).filter(Boolean).join(',')")?.toString() == "ja:0")

        // clearSentenceHighlight removes all lit markers.
        context.evaluateScript("window.__taiyakuBookBridge.clearSentenceHighlight();")
        #expect(context.evaluateScript("document.querySelectorAll('[data-lit]').length")?.toInt32() == 0)
        #expect(jsError == nil, "JS exception: \(jsError ?? "")")
    }

    @Test func testBridgeTakeSelectedSentenceNamesWhereTheSelectionBegins() {
        let script = TaiyakuBookHTMLGenerator.makeBridgeScript()
        let context = JSContext()!
        var jsError: String?
        context.exceptionHandler = { _, exc in
            jsError = exc?.toString()
        }
        context.evaluateScript("""
        var window = this;
        function sentence(edition, index) {
          var block = { getAttribute: function(k) { return k === 'data-edition' ? edition : null; } };
          return {
            nodeType: 1,
            tagName: 'SPAN',
            getAttribute: function(k) { return k === 'data-sentence' ? String(index) : null; },
            closest: function(sel) {
              if (sel === '[data-sentence]') { return this; }
              return sel === '[data-block]' || sel === '[data-edition]' ? block : null;
            }
          };
        }
        // The page's texts in their order. `at` is a node's place among them.
        var texts = [];
        function text(parent, value) {
          var node = { nodeType: 3, nodeValue: value, length: value.length, parentNode: parent, parentElement: parent, at: texts.length };
          texts.push(node);
          return node;
        }
        var margin = { nodeType: 1, tagName: 'P', getAttribute: function() { return null; }, closest: function() { return null; } };
        var one = sentence('ja', 1);
        var two = sentence('ja', 2);
        var reading = { nodeType: 1, tagName: 'RT', parentNode: one, getAttribute: function() { return null; }, closest: function(sel) { return one.closest(sel); } };
        var aside = text(margin, 'aside');
        var oneText = text(one, 'one ends');
        var readingText = text(reading, 'reading');
        var spaceText = text(margin, ' ');
        var twoText = text(two, 'two');
        var selection = null;
        var dropped = 0;
        function select(start, startOffset, end, endOffset) {
          var range = {
            startContainer: start, startOffset: startOffset, endContainer: end, endOffset: endOffset,
            comparePoint: function(node, offset) {
              if (node.at < start.at || (node === start && offset < startOffset)) { return -1; }
              return node.at > end.at || (node === end && offset > endOffset) ? 1 : 0;
            }
          };
          selection = {
            isCollapsed: false,
            rangeCount: 1,
            getRangeAt: function() { return range; },
            removeAllRanges: function() { dropped += 1; },
            toString: function() { return 'selected'; }
          };
        }
        var document = {
          readyState: 'loading',
          documentElement: { scrollWidth: 760, scrollHeight: 844, appendChild: function() {} },
          body: { scrollWidth: 760, scrollHeight: 844, getAttribute: function() { return null; }, setAttribute: function() {}, removeAttribute: function() {}, querySelectorAll: function() { return []; } },
          head: { appendChild: function() {} },
          getElementById: function() { return null; },
          querySelectorAll: function() { return []; },
          elementFromPoint: function() { return null; },
          createElement: function() { return { setAttribute: function() {}, style: {} }; },
          createTreeWalker: function() {
            return {
              currentNode: null,
              nextNode: function() {
                var next = texts[this.currentNode.nodeType === 3 ? this.currentNode.at + 1 : 0] || null;
                this.currentNode = next || this.currentNode;
                return next;
              }
            };
          }
        };
        var NodeFilter = { SHOW_TEXT: 4 };
        window.innerWidth = 760;
        window.innerHeight = 844;
        window.scrollX = 0;
        window.scrollY = 0;
        window.scrollTo = function() {};
        window.addEventListener = function() {};
        window.getSelection = function() { return selection; };
        window.getComputedStyle = function() { return { direction: 'ltr' }; };
        window.webkit = { messageHandlers: { taiyakuBookEngine: { postMessage: function() {} } } };
        """)
        context.evaluateScript(script)

        /// The sentence taken from a selection, as `edition:sentence`, and how often the selection was dropped.
        func take(_ selecting: String) -> [String] {
            context.evaluateScript("dropped = 0; \(selecting)")
            let taken = context.evaluateScript("window.__taiyakuBookBridge.takeSelectedSentence()")
            let dropped = context.evaluateScript("dropped")?.toString() ?? ""
            guard let sentence = taken?.toDictionary() else { return [taken?.isNull == true ? "null" : "other", dropped] }
            return ["\(sentence["edition"] ?? "-"):\(sentence["sentenceIndex"] ?? "-")", dropped]
        }

        #expect(take("select(oneText, 2, twoText, 2);") == ["ja:1", "1"])
        // From the end of a sentence, past its reading and the space after it, to the next one's first word.
        #expect(take("select(oneText, 8, twoText, 3);") == ["ja:2", "1"])
        // No further than the selection goes.
        #expect(take("select(oneText, 8, spaceText, 1);") == ["null", "0"])
        #expect(take("select(oneText, 8, twoText, 0);") == ["null", "0"])
        // A reading that is itself selected belongs to its sentence.
        #expect(take("select(readingText, 0, readingText, 7);") == ["ja:1", "1"])
        // From an element, such as the block that an image stands in, past the texts before the place in it.
        #expect(take("select({ nodeType: 1, at: 3.5 }, 2, twoText, 3);") == ["ja:2", "1"])
        #expect(take("select(aside, 0, twoText, 2);") == ["null", "0"])
        // A caret has a range as well.
        #expect(take("select(oneText, 2, oneText, 2); selection.isCollapsed = true;") == ["null", "0"])

        context.evaluateScript("""
        selection = {
          isCollapsed: true,
          rangeCount: 0,
          getRangeAt: function() { throw new Error('IndexSizeError'); },
          removeAllRanges: function() { dropped += 1; },
          toString: function() { return ''; }
        };
        """)
        #expect(take("") == ["null", "0"])
        #expect(jsError == nil, "JS exception: \(jsError ?? "")")
    }

    @Test func testBridgeTapWithTextSelectedOnlyDropsTheSelection() {
        let script = TaiyakuBookHTMLGenerator.makeBridgeScript()
        let context = JSContext()!
        var jsError: String?
        context.exceptionHandler = { _, exc in
            jsError = exc?.toString()
        }
        context.evaluateScript("""
        var window = this;
        function element(tagName, selector, attributes) {
          return {
            tagName: tagName,
            getAttribute: function(k) { return attributes[k] || null; },
            closest: function(sel) { return sel === selector ? this : null; }
          };
        }
        var targets = {
          sentence: element('SPAN', '[data-sentence]', { 'data-sentence': '4' }),
          shownLine: element('SPAN', '.taiyaku-interlinear', { 'data-interlinear': '3' }),
          margin: element('MAIN', '', {}),
          nothing: null,
          link: element('A', 'a[data-link]', { 'data-link-url': 'https://example.org' }),
          linkToBlock: element('A', 'a[data-link]', { 'data-link': '1', 'data-link-block': '9' }),
          linkToNowhere: element('A', 'a[data-link]', { 'data-link': '1' }),
          figure: element('IMG', '', { 'src': 'map.png' }),
          hiddenLine: element('SPAN', '.taiyaku-interlinear', { 'data-interlinear': '3', 'data-hidden': '1' })
        };
        var target = null;
        var isSelected = false;
        // Where the selected text is drawn, on a page 400 points wide and 800 high.
        var selectionRects = [];
        var selection = {
          get isCollapsed() { return !isSelected; },
          get rangeCount() { return isSelected ? 1 : 0; },
          getRangeAt: function() { return { getClientRects: function() { return selectionRects; } }; },
          removeAllRanges: function() { isSelected = false; dropped += 1; },
          toString: function() { return isSelected ? 'word' : ''; }
        };
        var dropped = 0;
        var document = {
          readyState: 'loading',
          documentElement: { scrollWidth: 400, scrollHeight: 800, appendChild: function() {} },
          body: { scrollWidth: 400, scrollHeight: 800, getAttribute: function() { return null; }, setAttribute: function() {}, removeAttribute: function() {}, querySelectorAll: function() { return []; } },
          head: { appendChild: function() {} },
          getElementById: function() { return null; },
          querySelectorAll: function() { return []; },
          elementFromPoint: function() { return target; },
          createElement: function() { return { setAttribute: function() {}, style: {} }; }
        };
        window.innerWidth = 400;
        window.innerHeight = 800;
        window.scrollX = 0;
        window.scrollY = 0;
        window.scrollTo = function() {};
        window.addEventListener = function() {};
        window.getSelection = function() { return selection; };
        window.getComputedStyle = function() { return { direction: 'ltr' }; };
        window.webkit = { messageHandlers: { taiyakuBookEngine: { postMessage: function() {} } } };
        """)
        context.evaluateScript(script)

        let onPage = "[{ left: 40, right: 90, top: 60, bottom: 90 }]"

        /// The answer to a tap on `target`, and how often the selection was dropped since the touch.
        func tap(_ target: String, selectedAtTouch: Bool, selectedAtTap: Bool, isHold: Bool = false, at rects: String? = nil) -> [String] {
            context.evaluateScript("""
            target = targets.\(target);
            dropped = 0;
            selectionRects = \(rects ?? onPage);
            isSelected = \(selectedAtTouch);
            window.__taiyakuBookBridge.noteSelection();
            isSelected = \(selectedAtTap);
            """)
            return tapAgain(isHold: isHold)
        }
        func tapAgain(isHold: Bool = false) -> [String] {
            let answer = context.evaluateScript("JSON.stringify(window.__taiyakuBookBridge.handleTapAt(10, 10, \(isHold)))")
            return [answer?.toString() ?? "", context.evaluateScript("dropped")?.toString() ?? ""]
        }

        let onlyDrops = #"{"kind":"page","hasSelection":true}"#
        for target in ["sentence", "shownLine", "margin", "nothing"] {
            let plain = tap(target, selectedAtTouch: false, selectedAtTap: false)
            #expect(plain[0] != onlyDrops, "\(target)")
            #expect(plain[1] == "0", "\(target)")
            #expect(tap(target, selectedAtTouch: true, selectedAtTap: false) == [onlyDrops, "1"], "\(target)")
            // One touch's note is not the next one's.
            #expect(tapAgain() == [plain[0], "1"], "\(target)")
            #expect(tap(target, selectedAtTouch: true, selectedAtTap: true) == [onlyDrops, "1"], "\(target)")
            // A selection that this touch made stays, with its menu.
            #expect(tap(target, selectedAtTouch: false, selectedAtTap: true) == [onlyDrops, "0"], "\(target)")
            // A hold does nothing and leaves what it selected, whatever was selected before.
            for (atTouch, atTap) in [(false, false), (false, true), (true, false), (true, true)] {
                #expect(tap(target, selectedAtTouch: atTouch, selectedAtTap: atTap, isHold: true) == [onlyDrops, "0"], "\(target)")
            }
            // A selection on another page takes no tap, and goes.
            for beside in [
                "[{ left: -360, right: -310, top: 60, bottom: 90 }]", "[{ left: 440, right: 490, top: 60, bottom: 90 }]",
                "[{ left: 40, right: 90, top: -90, bottom: -60 }]", "[{ left: 40, right: 90, top: 860, bottom: 890 }]", "[]",
            ] {
                #expect(tap(target, selectedAtTouch: true, selectedAtTap: false, at: beside) == [plain[0], "1"], "\(target), \(beside)")
                #expect(tap(target, selectedAtTouch: false, selectedAtTap: true, at: beside) == [plain[0], "1"], "\(target), \(beside)")
            }
            // One that begins on the page before and ends on this one is seen.
            let across = "[{ left: -360, right: -10, top: 760, bottom: 790 }, { left: 40, right: 90, top: 60, bottom: 90 }]"
            #expect(tap(target, selectedAtTouch: true, selectedAtTap: true, at: across) == [onlyDrops, "1"], "\(target)")
        }
        for (target, kind) in [("figure", "image"), ("hiddenLine", "interlinear")] {
            let plain = tap(target, selectedAtTouch: false, selectedAtTap: false)
            #expect(plain[0].hasPrefix(#"{"kind":"\#(kind)""#), "\(target)")
            for (atTouch, atTap) in [(true, false), (true, true), (false, true)] {
                for isHold in [false, true] {
                    #expect(tap(target, selectedAtTouch: atTouch, selectedAtTap: atTap, isHold: isHold) == [plain[0], "0"], "\(target)")
                }
            }
            #expect(tap(target, selectedAtTouch: false, selectedAtTap: false, isHold: true) == plain, "\(target)")
        }
        // A link is text for a hold, wherever it leads. A mailto: link is drawn with neither an address nor a block.
        for (target, start) in [
            ("link", #"{"kind":"link","url":"https://example.org""#), ("linkToBlock", #"{"kind":"link","url":null,"block":9"#),
            ("linkToNowhere", #"{"kind":"link","url":null,"block":null"#),
        ] {
            let plain = tap(target, selectedAtTouch: false, selectedAtTap: false)
            #expect(plain[0].hasPrefix(start), "\(target)")
            for (atTouch, atTap) in [(false, false), (false, true), (true, false), (true, true)] {
                #expect(tap(target, selectedAtTouch: atTouch, selectedAtTap: atTap) == [plain[0], "0"], "\(target)")
                #expect(tap(target, selectedAtTouch: atTouch, selectedAtTap: atTap, isHold: true) == [onlyDrops, "0"], "\(target)")
            }
        }
        #expect(jsError == nil, "JS exception: \(jsError ?? "")")
    }

    @Test func testBridgeTapBesideASentenceCountsForItAndOffTheTextForNone() {
        let script = TaiyakuBookHTMLGenerator.makeBridgeScript()
        let context = JSContext()!
        var jsError: String?
        context.exceptionHandler = { _, exc in
            jsError = exc?.toString()
        }
        context.evaluateScript("""
        var window = this;
        function rect(left, right, top, bottom) {
          return { left: left, right: right, top: top, bottom: bottom, width: right - left, height: bottom - top };
        }
        // A paragraph that runs over three columns, with lines 30 high and text 20 high.
        var sentences = [];
        var paragraph = {
          getAttribute: function(k) { return k === 'data-block' ? '2' : (k === 'data-edition' ? 'en' : null); },
          getClientRects: function() { return [rect(10, 390, 100, 200), rect(410, 790, 100, 200), rect(810, 1190, 100, 200)]; },
          querySelectorAll: function(sel) { return sel === '[data-sentence]' ? sentences : []; }
        };
        function sentence(index, pieces) {
          return {
            getAttribute: function(k) { return k === 'data-sentence' ? String(index) : null; },
            getClientRects: function() { return pieces; },
            closest: function(sel) { return sel === '[data-block]' ? paragraph : null; }
          };
        }
        sentences.push(
          sentence(0, [rect(20, 200, 105, 125)]),
          sentence(1, [rect(220, 300, 105, 125), rect(20, 100, 135, 155)]),
          sentence(2, [rect(420, 500, 135, 155)]),
          // Further down than a line's height puts it, as under a reading.
          sentence(3, [rect(20, 140, 180, 200)]),
          // Two lines that overlap, as where they are set tighter than their text is high.
          sentence(4, [rect(820, 900, 105, 125)]),
          sentence(5, [rect(920, 1000, 105, 125)]),
          sentence(6, [rect(820, 900, 120, 140)])
        );
        var target = {
          tagName: 'P',
          getAttribute: function() { return null; },
          closest: function(sel) { return sel === 'p[data-block], h2[data-block]' ? paragraph : null; }
        };
        var document = {
          readyState: 'loading',
          documentElement: { scrollWidth: 400, scrollHeight: 800, appendChild: function() {} },
          body: { scrollWidth: 400, scrollHeight: 800, appendChild: function() {}, getAttribute: function() { return null; }, setAttribute: function() {}, removeAttribute: function() {}, querySelectorAll: function() { return []; } },
          head: { appendChild: function() {} },
          getElementById: function() { return null; },
          querySelectorAll: function() { return []; },
          elementFromPoint: function() { return target; },
          createElement: function() { return { setAttribute: function() {}, style: {} }; }
        };
        window.innerWidth = 400;
        window.innerHeight = 800;
        window.scrollX = 0;
        window.scrollY = 0;
        window.scrollTo = function() {};
        window.addEventListener = function() {};
        window.getSelection = function() { return null; };
        window.getComputedStyle = function() { return { direction: 'ltr', lineHeight: '30px' }; };
        window.webkit = { messageHandlers: { taiyakuBookEngine: { postMessage: function() {} } } };
        """)
        context.evaluateScript(script)

        /// The sentence that a tap is answered with, or the kind of an answer without one.
        func tap(_ x: Int, _ y: Int, isHold: Bool = false) -> String {
            context.evaluateScript("""
            (function() {
              var hit = window.__taiyakuBookBridge.handleTapAt(\(x), \(y), \(isHold));
              return hit.kind === 'sentence' ? hit.edition + ':' + hit.blockIndex + ':' + hit.sentenceIndex : hit.kind;
            })()
            """)?.toString() ?? ""
        }

        // Between two sentences of a line, the nearer one.
        #expect(tap(205, 115) == "en:2:0")
        #expect(tap(215, 115) == "en:2:1")
        // Between two lines, the nearer one.
        #expect(tap(50, 128) == "en:2:0")
        #expect(tap(50, 132) == "en:2:1")
        // Past a line's end, with text level with the tap in the next column only.
        #expect(tap(150, 145) == "page")
        // Just above or below a line that ends short of the tap: for the line on the other side, if that is as near as
        // a nearest line has to be.
        #expect(tap(150, 131) == "en:2:0")
        #expect(tap(120, 166) == "en:2:3")
        #expect(tap(120, 157) == "page")
        // Level with the blank rest of a line, also where the line above is near, and below the last line past its end.
        #expect(tap(150, 137) == "page")
        #expect(tap(600, 157) == "page")
        // In a room between lines that is taller than their leading.
        #expect(tap(50, 165) == "en:2:1")
        #expect(tap(50, 170) == "en:2:3")
        // Where two lines overlap, the one whose middle is nearer: between two sentences of the upper one here.
        #expect(tap(905, 122) == "en:2:4")
        // Before the start of a line, and more than half a line below the last one.
        #expect(tap(15, 115) == "page")
        #expect(tap(430, 190) == "page")
        // A hold does nothing here either.
        #expect(tap(205, 115, isHold: true) == "page")

        context.evaluateScript("window.__taiyakuBookBridge.prepare({ isVertical: true });")
        #expect(tap(205, 115) == "page")
        #expect(jsError == nil, "JS exception: \(jsError ?? "")")
    }

    @Test("A picture may be as large as the page's text area, along the lines' direction and across it", arguments: [
        // 844 - 52 - 44 - 16 = 732 high, and the page's width less two margins of 24.
        (BookEditionViewMode.oneEdition, BookLayoutMode.paged, 390.0, false, ["--figure-max-block": "732.00px"]),
        (.oneEdition, .scroll, 1032, false, ["--figure-max-block": "732.00px"]),
        (.interlinear, .paged, 1032, false, ["--figure-max-block": "732.00px"]),
        (.compare, .paged, 1032, false, ["--figure-max-block": "732.00px"]),
        (.oneEdition, .paged, 390, true, ["--figure-max-block": "342.00px", "--figure-max-inline": "732.00px"]),
        (.oneEdition, .scroll, 1032, true, ["--figure-max-block": "984.00px", "--figure-max-inline": "732.00px"]),
        // Two pages side by side, each half as wide.
        (.oneEdition, .paged, 1032, true, ["--figure-max-block": "468.00px", "--figure-max-inline": "732.00px"]),
    ])
    func aPictureMayBeAsLargeAsTheTextArea(
        mode: BookEditionViewMode, layoutMode: BookLayoutMode, width: Double, isVertical: Bool, limits: [String: String]
    ) {
        let preferences = BookReaderPreferences(marginSize: .normal, layoutMode: layoutMode)
        #expect(Self.geometry(mode, preferences, width: width, isVertical: isVertical).figures == limits)
    }

    @Test("A picture's limits are not less than 120 points")
    func aPicturesLimitsHaveALeastSize() {
        let geometry = TaiyakuBookHTMLGenerator.makePageGeometry(
            mode: .oneEdition,
            preferences: BookReaderPreferences(marginSize: .extraWide, layoutMode: .paged),
            viewport: BookViewportMetrics(width: 200, height: 200, topInset: 52, bottomInset: 44),
            isVertical: true
        )
        #expect(geometry.figures == ["--figure-max-block": "120.00px", "--figure-max-inline": "120.00px"])
    }

    @Test("The stylesheet reads the limits of a picture from its figure", arguments: [false, true])
    func theStylesheetReadsThePicturesLimits(isVertical: Bool) throws {
        let css = TaiyakuBookHTMLGenerator.makeStyleCSS(
            mode: .oneEdition,
            preferences: BookReaderPreferences(layoutMode: .paged),
            viewport: BookViewportMetrics(width: 390, height: 844, topInset: 52, bottomInset: 44),
            isVertical: isVertical,
            hideInterlinearTranslation: false,
            reduceMotion: false
        )
        func rule(_ selector: String) throws -> String {
            let start = try #require(css.range(of: "\n\(selector) {"), "no rule for \(selector)")
            return String(css[start.upperBound...].prefix { $0 != "}" })
        }
        // WebKit takes a declaration with a name that nobody sets for none at all, and the picture then has no limit.
        let picture = try rule(".taiyaku-figure img")
        #expect(picture.contains("max-block-size: var(--figure-max-block);"))
        #expect(picture.contains("max-inline-size: \(isVertical ? "var(--figure-max-inline)" : "100%");"))
        let page = try rule(".taiyaku-figure[data-page-image=\"1\"]")
        #expect(page.contains(" block-size: var(--figure-max-block);"))
        // The ratio is the width by the height, and the lines of a vertical book run along the height.
        #expect(css.contains("calc(var(--figure-max-block) \(isVertical ? "/" : "*") var(--figure-ratio))"))
    }

    @Test("The stylesheet has the same text at every size and with all safe areas", arguments: [
        (BookEditionViewMode.oneEdition, false),
        (.oneEdition, true),
        (.interlinear, false),
        (.compare, false),
    ], BookLayoutMode.allCases)
    func theStylesheetHasTheSameTextAtEverySize(_ kind: (BookEditionViewMode, Bool), _ layoutMode: BookLayoutMode) {
        let (mode, isVertical) = kind
        // Compare has a stylesheet for editions side by side and another for stacked ones.
        let layouts = mode == .compare ? [[1376.0, 1032, 760], [759.9, 672, 390]] : [[1376, 1032, 760, 759.9, 390]]
        for widths in layouts {
            var sheets: Set<String> = []
            for width in widths {
                for (height, top, bottom) in [(844.0, 52.0, 44.0), (1376, 16, 16), (1376, 40, 49), (300, 40, 16)] {
                    sheets.insert(TaiyakuBookHTMLGenerator.makeStyleCSS(
                        mode: mode,
                        preferences: BookReaderPreferences(layoutMode: layoutMode),
                        viewport: BookViewportMetrics(width: width, height: height, topInset: top, bottomInset: bottom),
                        isVertical: isVertical,
                        hideInterlinearTranslation: false,
                        reduceMotion: false
                    ))
                }
            }
            #expect(sheets.count == 1, "from \(widths)")
        }
    }

    @Test("Every figure of the document has the limits of its picture", arguments: [
        BookEditionViewMode.oneEdition, .interlinear, .compare,
    ])
    func everyFigureHasTheLimitsOfItsPicture(_ mode: BookEditionViewMode) {
        func edition(_ language: String) -> TaiyakuBookEdition {
            TaiyakuBookEdition(
                label: language,
                language: language,
                blocks: [TaiyakuBookBlock(text: "One.", heading: false, sentences: [[0, 4]])],
                documentStarts: [0],
                figures: [
                    TaiyakuBookFigure(before: 0, image: 1, alt: "", isFullPage: true),
                    TaiyakuBookFigure(before: 1, image: 2, alt: "", width: 300, height: 600),
                ]
            )
        }
        let html = TaiyakuBookHTMLGenerator.renderDocument(
            book: TaiyakuBookDocument(
                title: "Book",
                hub: "en",
                editions: ["en": edition("en"), "fr": edition("fr")],
                alignments: [TaiyakuBookAlignment(to: "fr", links: [[0, 1, 0, 1]], sentences: [], pins: [])]
            ),
            mode: mode,
            activeEditionKey: "en",
            companionEditionKey: "fr",
            preferences: BookReaderPreferences(marginSize: .normal, layoutMode: .paged),
            viewport: BookViewportMetrics(width: 1032, height: 844, topInset: 52, bottomInset: 44),
            isVertical: false,
            schemeHost: "host",
            hideInterlinearTranslation: false,
            reduceMotion: false
        )
        let figures = html.components(separatedBy: "<figure ").dropFirst()
        #expect(figures.count == (mode == .compare ? 4 : 2))
        for figure in figures {
            let tag = figure.prefix { $0 != ">" }
            #expect(tag.hasSuffix(" style=\"--figure-max-block: 732.00px !important\""), "\(tag)")
        }
    }

    @Test("A paged horizontal book has two columns from 760 points", arguments: [
        (BookEditionViewMode.oneEdition, 1032.0, true, "468.00px"),
        (.oneEdition, 760, true, "332.00px"),
        (.oneEdition, 759.9, true, "711.90px"),
        (.oneEdition, 1032, false, "984.00px"),
        (.interlinear, 1032, true, "984.00px"),
        (.compare, 1032, true, "984.00px"),
    ])
    func aPagedHorizontalBookHasTwoColumnsFrom760Points(
        mode: BookEditionViewMode, width: Double, allowsTwoColumns: Bool, columnWidth: String
    ) {
        let preferences = BookReaderPreferences(
            marginSize: .normal, layoutMode: .paged, twoColumnOnWideScreens: allowsTwoColumns
        )
        let geometry = Self.geometry(mode, preferences, width: width)
        #expect(geometry.html == ["height": "844.00px"])
        #expect(geometry.body == Self.padding(sides: "24.00px").merging([
            "width": String(format: "%.2fpx", width),
            "height": "844.00px",
            "column-width": columnWidth,
            "column-gap": "48.00px",
        ]) { $1 })
    }

    @Test("Wider margins narrow the columns and widen the gap between them")
    func widerMarginsNarrowTheColumns() {
        let geometry = Self.geometry(.oneEdition, BookReaderPreferences(marginSize: .wide), width: 1032)
        #expect(geometry.body["padding-left"] == "38.00px")
        #expect(geometry.body["padding-right"] == "38.00px")
        #expect(geometry.body["column-width"] == "440.00px")
        #expect(geometry.body["column-gap"] == "76.00px")
    }

    @Test("A paged vertical book has half the page's width when two pages stand side by side", arguments: [
        (1032.0, true, "516.00px"),
        (1032, false, "1032.00px"),
        (759.9, true, "759.90px"),
    ])
    func aPagedVerticalBookHasHalfThePagesWidth(width: Double, allowsTwoColumns: Bool, bodyWidth: String) {
        let preferences = BookReaderPreferences(
            marginSize: .normal, layoutMode: .paged, twoColumnOnWideScreens: allowsTwoColumns
        )
        let geometry = Self.geometry(.oneEdition, preferences, width: width, isVertical: true)
        #expect(geometry.html == ["width": String(format: "%.2fpx", width), "height": "844.00px"])
        #expect(geometry.body == Self.padding(sides: "24.00px").merging([
            "width": bodyWidth,
            "height": "844.00px",
            "column-gap": "48.00px",
        ]) { $1 })
    }

    @Test("A scrolling vertical book has the page's height and no width")
    func aScrollingVerticalBookHasThePagesHeight() {
        let preferences = BookReaderPreferences(marginSize: .normal, layoutMode: .scroll)
        let geometry = Self.geometry(.oneEdition, preferences, width: 1032, isVertical: true)
        #expect(geometry.html == ["height": "844.00px"])
        #expect(geometry.body == Self.padding(sides: "24.00px").merging(["height": "844.00px"]) { $1 })
    }

    @Test("The document has the page's geometry inline, and not in its stylesheet", arguments: [760.0, 759.9])
    func theDocumentHasThePagesGeometryInline(width: Double) throws {
        let edition = TaiyakuBookEdition(
            label: "English",
            language: "en",
            blocks: [TaiyakuBookBlock(text: "One.", heading: false, sentences: [[0, 4]])],
            documentStarts: [0]
        )
        let preferences = BookReaderPreferences(marginSize: .normal, layoutMode: .paged)
        let viewport = BookViewportMetrics(width: width, height: 844, topInset: 52, bottomInset: 44)
        let html = TaiyakuBookHTMLGenerator.renderDocument(
            book: TaiyakuBookDocument(title: "Book", hub: "en", editions: ["en": edition], alignments: []),
            mode: .compare,
            activeEditionKey: "en",
            companionEditionKey: nil,
            preferences: preferences,
            viewport: viewport,
            isVertical: false,
            schemeHost: "host",
            hideInterlinearTranslation: false,
            reduceMotion: false
        )
        #expect(html.contains("<html lang=\"en\" style=\"height: 844.00px !important\">"))
        let column = width == 760 ? "712.00px" : "711.90px"
        #expect(html.contains(
            "<body data-mode=\"compare\" data-paged=\"1\" style=\"column-gap: 48.00px !important; "
                + "column-width: \(column) !important; height: 844.00px !important; "
                + "padding-bottom: 44.00px !important; padding-left: 24.00px !important; "
                + "padding-right: 24.00px !important; padding-top: 52.00px !important; "
                + "width: \(width == 760 ? "760.00px" : "759.90px") !important\">"
        ))
        let styleElement = "<style id=\"\(TaiyakuBookHTMLGenerator.styleElementID)\">"
        let css = try #require(html.components(separatedBy: styleElement).last?.components(separatedBy: "</style>").first)
        // The bridge leaves the stylesheet alone as long as its text is this one.
        #expect(css == TaiyakuBookHTMLGenerator.makeStyleCSS(
            mode: .compare,
            preferences: preferences,
            viewport: viewport,
            isVertical: false,
            hideInterlinearTranslation: false,
            reduceMotion: false
        ))
        for length in ["844.00px", "24.00px", "48.00px"] {
            #expect(!css.contains(length), "\(length) is in the stylesheet")
        }
    }

    private static func geometry(
        _ mode: BookEditionViewMode,
        _ preferences: BookReaderPreferences,
        width: Double,
        isVertical: Bool = false
    ) -> BookPageGeometry {
        TaiyakuBookHTMLGenerator.makePageGeometry(
            mode: mode,
            preferences: preferences,
            viewport: BookViewportMetrics(width: width, height: 844, topInset: 52, bottomInset: 44),
            isVertical: isVertical
        )
    }

    private static func padding(sides: String) -> [String: String] {
        ["padding-top": "52.00px", "padding-right": sides, "padding-bottom": "44.00px", "padding-left": sides]
    }

    @Test func testRubySplitAcrossSentencesRendersReadingOnceAndEncodesEditionURLSegment() {
        let block = TaiyakuBookBlock(
            text: "漢字",
            heading: false,
            sentences: [[0, 1], [1, 2]],
            marks: [.ruby(start: 0, end: 2, reading: "かんじ"), .image(start: 2, end: 2, image: 4, alt: "ok", link: nil)]
        )
        let html = TaiyakuBookHTMLGenerator.renderBlockHTML(
            block: block,
            editionKey: "ja/v2?x=1",
            blockIndex: 0,
            firstSentenceIndex: 0,
            schemeHost: "host/evil",
            isVertical: false,
            interlinearProvider: nil
        )
        #expect(html.components(separatedBy: "<rt data-aside>").count - 1 == 1)
        #expect(html.contains("src=\"taiyaku-book://hostevil/image/ja%2Fv2%3Fx%3D1/4\""))
    }

    @Test func testBridgeCompareFirstBlockOnScreenScopesToActiveColumn() {
        let script = TaiyakuBookHTMLGenerator.makeBridgeScript()
        let context = JSContext()!
        var jsError: String?
        context.exceptionHandler = { _, exc in
            jsError = exc?.toString()
        }
        context.evaluateScript("""
        var window = this;
        var hasActiveColumn = true;
        function makeEl(attrs, docRect) {
          return {
            tagName: 'P',
            attrs: attrs,
            docRect: docRect,
            getAttribute: function(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k) ? this.attrs[k] : null; },
            getBoundingClientRect: function() {
              return {
                top: this.docRect.top - window.scrollY,
                bottom: this.docRect.bottom - window.scrollY,
                left: this.docRect.left - window.scrollX,
                right: this.docRect.right - window.scrollX,
                width: this.docRect.width,
                height: this.docRect.height
              };
            },
            querySelector: function() { return null; }
          };
        }

        // Row 0's active cell ends at y=80 (above scrollY=120), while its companion cell runs to y=220.
        var activeBlock0 = makeEl({ 'data-block': '0', 'data-edition': 'ja' }, { top: 0, bottom: 80, left: 0, right: 360, width: 360, height: 80 });
        var companionBlock0 = makeEl({ 'data-block': '0', 'data-edition': 'en' }, { top: 0, bottom: 220, left: 400, right: 760, width: 360, height: 220 });
        var activeBlock1 = makeEl({ 'data-block': '1', 'data-edition': 'ja' }, { top: 240, bottom: 360, left: 0, right: 360, width: 360, height: 120 });
        var companionBlock1 = makeEl({ 'data-block': '1', 'data-edition': 'en' }, { top: 240, bottom: 360, left: 400, right: 760, width: 360, height: 120 });

        var document = {
          readyState: 'loading',
          documentElement: { scrollWidth: 760, scrollHeight: 1000, appendChild: function() {} },
          body: { scrollWidth: 760, scrollHeight: 1000, getAttribute: function() { return null; }, setAttribute: function() {}, removeAttribute: function() {}, querySelectorAll: function() { return []; } },
          head: { appendChild: function() {} },
          getElementById: function() { return null; },
          querySelectorAll: function(sel) {
            if (sel === '[data-column="active"] p[data-block], [data-column="active"] h2[data-block]') {
              return hasActiveColumn ? [activeBlock0, activeBlock1] : [];
            }
            if (sel === 'p[data-block], h2[data-block]') {
              return [activeBlock0, companionBlock0, activeBlock1, companionBlock1];
            }
            return [];
          },
          elementFromPoint: function() { return null; },
          createElement: function() { return { setAttribute: function() {}, style: {} }; }
        };
        window.innerWidth = 760;
        window.innerHeight = 800;
        window.scrollX = 0;
        window.scrollY = 120;
        window.scrollTo = function() {};
        window.addEventListener = function() {};
        window.getComputedStyle = function() { return { direction: 'ltr' }; };
        window.webkit = { messageHandlers: { taiyakuBookEngine: { postMessage: function() {} } } };
        """)
        context.evaluateScript(script)
        context.evaluateScript("window.__taiyakuBookBridge.prepare({ viewportWidth: 760, viewportHeight: 800, isPaged: false, isVertical: false, mode: 'compare' });")

        #expect(context.evaluateScript("window.__taiyakuBookBridge.computeAnchor().editionKey")?.toString() == "ja")
        #expect(context.evaluateScript("window.__taiyakuBookBridge.computeAnchor().blockIndex")?.toInt32() == 1)

        // When no active column elements match, fall back to all blocks.
        context.evaluateScript("hasActiveColumn = false;")
        #expect(context.evaluateScript("window.__taiyakuBookBridge.computeAnchor().editionKey")?.toString() == "en")
        #expect(context.evaluateScript("window.__taiyakuBookBridge.computeAnchor().blockIndex")?.toInt32() == 0)
        #expect(jsError == nil, "JS exception: \(jsError ?? "")")
    }

    @Test("A book without text is prepared at a width that is not the window's")
    func aBookWithoutTextIsPrepared() {
        let context = JSContext()!
        var jsError: String?
        context.exceptionHandler = { _, exc in
            jsError = exc?.toString()
        }
        // The window has become wider while the book loaded, and the root is as wide as the window.
        context.evaluateScript("""
        var window = this;
        var added = [];
        var ready = [];
        var root = {
          scrollWidth: 1024, scrollHeight: 768, scrollLeft: 0, scrollTop: 0,
          appendChild: function(el) { added.push(el.id); }
        };
        var body = {
          scrollWidth: 672, scrollHeight: 768, lastElementChild: null,
          appendChild: function(el) { added.push(el.id); }
        };
        var document = {
          readyState: 'complete',
          documentElement: root,
          body: body,
          getElementById: function() { return null; },
          createElement: function() {
            return { style: {}, setAttribute: function(name, value) { if (name === 'id') { this.id = value; } } };
          }
        };
        window.innerWidth = 1024;
        window.innerHeight = 768;
        window.scrollX = 0;
        window.scrollY = 0;
        window.addEventListener = function() {};
        window.webkit = { messageHandlers: { taiyakuBookEngine: { postMessage: function(message) {
          if (message.type === 'ready') { ready.push(message.pageCount); }
        } } } };
        """)
        context.evaluateScript(TaiyakuBookHTMLGenerator.makeBridgeScript())
        context.evaluateScript("""
        window.__taiyakuBookBridge.prepare({
          viewportWidth: 672, viewportHeight: 768, isPaged: true, isVertical: false, mode: 'oneEdition'
        });
        """)
        #expect(jsError == nil, "JS exception: \(jsError ?? "")")
        // Once for the load and once when it is prepared.
        #expect(context.evaluateScript("ready.join()")?.toString() == "1,2")
        #expect(context.evaluateScript("added.join()")?.toString() == "taiyaku-book-col-pad,taiyaku-book-ltr-end")
    }

    @Test func testLiteralPercentInEditionKeyIsEncodedAndUnsafeLinksOmitDataLinkURL() {
        let block = TaiyakuBookBlock(
            text: "bad",
            heading: false,
            sentences: [[0, 3]],
            marks: [
                .link(start: 0, end: 3, target: TaiyakuBookLinkTarget(note: false, block: nil, url: "javascript:alert(1)")),
                .image(start: 3, end: 3, image: 2, alt: "fig", link: nil),
            ]
        )

        let html = TaiyakuBookHTMLGenerator.renderBlockHTML(
            block: block,
            editionKey: "ja%20v2",
            blockIndex: 0,
            firstSentenceIndex: 0,
            schemeHost: "host",
            isVertical: false,
            interlinearProvider: nil
        )

        #expect(html.contains("src=\"taiyaku-book://host/image/ja%2520v2/2\""))
        #expect(html.contains("<a data-link=\"1\">bad</a>"))
        #expect(!html.contains("data-link-url="))
        #expect(!html.contains("href="))

        let routeURL = TaiyakuBookRoute.imageURL(host: "host", editionKey: "ja%20v2", imageIndex: 2)
        #expect(routeURL.absoluteString == "taiyaku-book://host/image/ja%2520v2/2")
        #expect(TaiyakuBookRoute.parse(routeURL) == .image(editionKey: "ja%20v2", imageIndex: 2))
    }

    @Test func testBridgeHandleTapAtPrioritizesHiddenInterlinearAndRevealedInterlinearLinks() {
        let script = TaiyakuBookHTMLGenerator.makeBridgeScript()
        let context = JSContext()!
        var jsError: String?
        context.exceptionHandler = { _, exc in
            jsError = exc?.toString()
        }
        context.evaluateScript("""
        var window = this;
        var interlinearHidden = '1';
        var tapOnLink = true;
        var interlinearNode = {
          getAttribute: function(k) {
            if (k === 'data-interlinear') return '3';
            if (k === 'data-hidden') return interlinearHidden;
            return null;
          }
        };
        var linkNode = {
          getAttribute: function(k) {
            if (k === 'data-link-url') return 'https://example.org';
            if (k === 'data-link-block') return null;
            if (k === 'data-link-edition') return null;
            if (k === 'data-link-note') return null;
            return null;
          }
        };
        var hitTarget = {
          tagName: 'A',
          closest: function(sel) {
            if (sel === '.taiyaku-interlinear') return interlinearNode;
            if (sel === 'a[data-link]') return tapOnLink ? linkNode : null;
            return null;
          }
        };
        var document = {
          readyState: 'loading',
          documentElement: { scrollWidth: 400, scrollHeight: 800, appendChild: function() {} },
          body: { scrollWidth: 400, scrollHeight: 800, getAttribute: function() { return null; }, setAttribute: function() {}, removeAttribute: function() {}, querySelectorAll: function() { return []; } },
          head: { appendChild: function() {} },
          getElementById: function() { return null; },
          querySelectorAll: function() { return []; },
          elementFromPoint: function() { return hitTarget; },
          createElement: function() { return { setAttribute: function() {}, style: {} }; }
        };
        window.innerWidth = 400;
        window.innerHeight = 800;
        window.scrollX = 0;
        window.scrollY = 0;
        window.scrollTo = function() {};
        window.addEventListener = function() {};
        window.getComputedStyle = function() { return { direction: 'ltr' }; };
        window.webkit = { messageHandlers: { taiyakuBookEngine: { postMessage: function() {} } } };
        """)
        context.evaluateScript(script)

        // Hidden interlinear translation takes priority over links inside it.
        let hiddenTap = context.evaluateScript("window.__taiyakuBookBridge.handleTapAt(10, 10)")?.toDictionary()
        #expect(hiddenTap?["kind"] as? String == "interlinear")
        #expect((hiddenTap?["sentenceIndex"] as? NSNumber)?.intValue == 3)
        #expect(hiddenTap?["hidden"] as? Bool == true)

        // Revealed interlinear follows a tapped link inside it.
        context.evaluateScript("interlinearHidden = '0';")
        let revealedLinkTap = context.evaluateScript("window.__taiyakuBookBridge.handleTapAt(10, 10)")?.toDictionary()
        #expect(revealedLinkTap?["kind"] as? String == "link")
        #expect(revealedLinkTap?["url"] as? String == "https://example.org")

        // Revealed interlinear outside a link still returns interlinear so hideInterlinear can re-hide it.
        context.evaluateScript("tapOnLink = false;")
        let revealedBodyTap = context.evaluateScript("window.__taiyakuBookBridge.handleTapAt(10, 10)")?.toDictionary()
        #expect(revealedBodyTap?["kind"] as? String == "interlinear")
        #expect((revealedBodyTap?["sentenceIndex"] as? NSNumber)?.intValue == 3)
        #expect(revealedBodyTap?["hidden"] as? Bool == false)
        #expect(jsError == nil, "JS exception: \(jsError ?? "")")
    }
}
