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

    @Test func testHorizontalCSSForcesHorizontalWritingModeAndLogicalHR() {
        let prefs = BookReaderPreferences(
            layoutMode: .paged,
            overridePublisherColors: true,
            showFurigana: true
        )
        let metrics = BookViewportMetrics(width: 390, height: 844, topInset: 52, bottomInset: 44)
        let css = BookThemeCSSGenerator.makeCSS(preferences: prefs, metrics: metrics, isVertical: false)

        #expect(css.contains("writing-mode: horizontal-tb !important"))
        #expect(css.contains("-webkit-writing-mode: horizontal-tb !important"))
        #expect(css.contains("border-block-start: 1px solid"))
        #expect(!css.contains("border-top: 1px solid"))
        #expect(css.contains("ruby rt"))
        #expect(css.contains("user-select: none !important"))
        #expect(css.contains("-webkit-user-select: none !important"))
        #expect(!css.contains("ruby rt, ruby rp { display: none"))
    }

    @Test func testShowFuriganaFalseHidesRubyRTAndRPInBothModes() {
        let prefs = BookReaderPreferences(layoutMode: .paged, showFurigana: false)
        let metrics = BookViewportMetrics(width: 390, height: 844, topInset: 52, bottomInset: 44)

        let horizontalCSS = BookThemeCSSGenerator.makeCSS(preferences: prefs, metrics: metrics, isVertical: false)
        let verticalCSS = BookThemeCSSGenerator.makeCSS(preferences: prefs, metrics: metrics, isVertical: true)

        #expect(horizontalCSS.contains("ruby rt, ruby rp { display: none !important; }"))
        #expect(verticalCSS.contains("ruby rt, ruby rp { display: none !important; }"))
    }

    @Test func testVerticalPagedSingleAndTwoColumnCSS() {
        let phonePrefs = BookReaderPreferences(
            marginSize: .normal,
            layoutMode: .paged,
            twoColumnOnWideScreens: true
        )
        let phoneMetrics = BookViewportMetrics(width: 390, height: 844, topInset: 52, bottomInset: 44)
        let phoneCSS = BookThemeCSSGenerator.makeCSS(preferences: phonePrefs, metrics: phoneMetrics, isVertical: true)

        #expect(phoneCSS.contains("writing-mode: vertical-rl !important"))
        #expect(phoneCSS.contains("text-orientation: mixed !important"))
        #expect(phoneCSS.contains("-webkit-column-axis: horizontal !important"))
        #expect(phoneCSS.contains("column-count: 1 !important"))
        #expect(phoneCSS.contains("width: 390.00px !important"))
        #expect(phoneCSS.contains("column-gap: 48.00px !important"))
        #expect(phoneCSS.contains("position: relative !important"))
        #expect(phoneCSS.contains(".\(BookThemeCSSGenerator.uprightClassName)"))
        #expect(phoneCSS.contains("text-combine-upright: all !important"))

        let ipadPrefs = BookReaderPreferences(
            marginSize: .wide,
            layoutMode: .paged,
            twoColumnOnWideScreens: true
        )
        let ipadMetrics = BookViewportMetrics(width: 1024, height: 768, topInset: 48, bottomInset: 40)
        let ipadCSS = BookThemeCSSGenerator.makeCSS(preferences: ipadPrefs, metrics: ipadMetrics, isVertical: true)

        #expect(ipadCSS.contains("width: 512.00px !important"))
        #expect(ipadCSS.contains("column-gap: 76.00px !important"))
        #expect(ipadCSS.contains("max-block-size: 436.00px !important"))
    }

    @Test func testVerticalScrollCSSOmitsHTMLOverflowXAutoAndDisablesColumns() {
        let prefs = BookReaderPreferences(layoutMode: .scroll)
        let metrics = BookViewportMetrics(width: 1024, height: 768, topInset: 48, bottomInset: 40)
        let css = BookThemeCSSGenerator.makeCSS(preferences: prefs, metrics: metrics, isVertical: true)

        #expect(css.contains("writing-mode: vertical-rl !important"))
        #expect(css.contains("height: 768.00px !important"))
        #expect(css.contains("overflow-y: hidden !important"))
        #expect(css.contains("column-count: auto !important"))
        #expect(!css.contains("overflow-x: auto"))
    }

    @Test func testInjectsStyleIntoXHTMLWithoutBreakingXMLDeclaration() {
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
            css: "body { color: #111; }"
        )
        #expect(injected.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"))
        #expect(injected.contains("<style id=\"taiyaku-reader-style\">"))
        #expect(injected.contains("body { color: #111; }"))
        #expect(!injected.contains("<script"))
        // Style placed before </head>.
        let styleRange = injected.range(of: "taiyaku-reader-style")!
        let headEndRange = injected.range(of: "</head>")!
        #expect(styleRange.lowerBound < headEndRange.lowerBound)
    }

    @Test func testInjectsIntoMinimalHTMLFragmentMissingHeadAndBody() {
        let fragment = "<p>Bare paragraph</p>"
        let injected = BookThemeCSSGenerator.injectReaderAssets(
            into: fragment,
            css: "p { margin: 0; }"
        )
        #expect(injected.contains("<style id=\"taiyaku-reader-style\">"))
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

    @Test func testTapGesturePolicyExpandsDriftToleranceDuringRapidInstantTaps() {
        var policy = BookTapGesturePolicy()

        // Baseline thresholds before any rapid-tap burst.
        #expect(policy.allowableMovement(layoutMode: .scroll, pageTransition: .instant, at: 10.0) == 12.0)
        #expect(policy.allowableMovement(layoutMode: .paged, pageTransition: .slide, at: 10.0) == 16.0)
        #expect(policy.allowableMovement(layoutMode: .paged, pageTransition: .instant, at: 10.0) == 24.0)

        // First instant tap with 22pt drift succeeds and starts the rapid-tap burst window.
        #expect(
            policy.shouldRecognizeTap(
                dx: 22.0,
                dy: 0.0,
                duration: 0.08,
                layoutMode: .paged,
                pageTransition: .instant,
                at: 10.0
            ) == true
        )
        policy.recordPageTurnTap(at: 10.0)

        // Within the burst window, 42pt drift in instant mode still registers as a tap (not a swipe).
        #expect(policy.allowableMovement(layoutMode: .paged, pageTransition: .instant, at: 10.2) == 48.0)
        #expect(
            policy.shouldRecognizeTap(
                dx: 42.0,
                dy: 4.0,
                duration: 0.09,
                layoutMode: .paged,
                pageTransition: .instant,
                at: 10.2
            ) == true
        )
        // Slide/fade burst expands modestly without swallowing intentional swipes.
        #expect(policy.allowableMovement(layoutMode: .paged, pageTransition: .slide, at: 10.2) == 28.0)
        // Scroll mode never expands into a tap burst.
        #expect(policy.allowableMovement(layoutMode: .scroll, pageTransition: .instant, at: 10.2) == 12.0)

        // Once the burst window expires, threshold returns to baseline.
        #expect(policy.allowableMovement(layoutMode: .paged, pageTransition: .instant, at: 11.0) == 24.0)
        #expect(
            policy.shouldRecognizeTap(
                dx: 42.0,
                dy: 0.0,
                duration: 0.09,
                layoutMode: .paged,
                pageTransition: .instant,
                at: 11.0
            ) == false
        )
    }

    @Test func testTapGesturePolicyResetsOnDragAndRejectsLongOrInvalidTouches() {
        var policy = BookTapGesturePolicy()
        policy.recordPageTurnTap(at: 5.0)
        #expect(policy.allowableMovement(layoutMode: .paged, pageTransition: .instant, at: 5.1) == 48.0)

        // Starting a real drag resets the burst window immediately.
        policy.recordDragOrReset()
        #expect(policy.allowableMovement(layoutMode: .paged, pageTransition: .instant, at: 5.2) == 24.0)

        // Long press (> maxTapDuration) or non-finite values fail tap recognition.
        #expect(
            policy.shouldRecognizeTap(
                dx: 2.0,
                dy: 2.0,
                duration: 0.45,
                layoutMode: .paged,
                pageTransition: .instant,
                at: 5.3
            ) == false
        )
        #expect(
            policy.shouldRecognizeTap(
                dx: .nan,
                dy: 0.0,
                duration: 0.05,
                layoutMode: .paged,
                pageTransition: .instant,
                at: 5.3
            ) == false
        )
    }

    @Test func testBridgeScriptHandleTapAtClassifiesPageLinkAndSelectionDismissal() {
        let script = BookThemeCSSGenerator.makeBridgeScript(
            viewportWidth: 1024,
            viewportHeight: 768,
            isPaged: true,
            isVertical: false
        )
        let context = JSContext()!
        var exceptionMessage: String?
        context.exceptionHandler = { _, exception in
            exceptionMessage = exception?.toString()
        }

        context.evaluateScript(Self.makeDOMShimScript(
            innerWidth: 1024,
            innerHeight: 768,
            scrollWidth: 2048,
            scrollHeight: 768,
            readyState: "complete",
            executeRAFs: true
        ))
        context.evaluateScript("""
        var currentSelectionText = '';
        var removeAllRangesCount = 0;
        window.getSelection = function() {
          return {
            toString: function() { return currentSelectionText; },
            removeAllRanges: function() {
              removeAllRangesCount += 1;
              currentSelectionText = '';
            }
          };
        };
        var linkEl = makeEl('a', [makeEl('span', ['Chapter 2'])]);
        linkEl.setAttribute('href', 'ch2.xhtml#sec1');
        linkEl.href = 'taiyaku-epub://book/ch2.xhtml#sec1';
        var plainPara = makeEl('p', ['Ordinary text']);
        document.body.appendChild(linkEl);
        document.body.appendChild(plainPara);
        var hitTarget = plainPara;
        document.elementFromPoint = function(x, y) { return hitTarget; };
        """)
        context.evaluateScript(script)
        #expect(exceptionMessage == nil)

        // Plain paragraph with empty selection triggers a normal page turn.
        let pageResult = context.evaluateScript("window.__taiyakuReader.handleTapAt(900, 400)")!
        #expect(pageResult.objectForKeyedSubscript("kind").toString() == "page")

        // Tapping a nested element inside <a href> resolves the link href for native navigation.
        context.evaluateScript("hitTarget = linkEl.firstChild;")
        let linkResult = context.evaluateScript("window.__taiyakuReader.handleTapAt(100, 100)")!
        #expect(linkResult.objectForKeyedSubscript("kind").toString() == "link")
        #expect(linkResult.objectForKeyedSubscript("href").toString() == "taiyaku-epub://book/ch2.xhtml#sec1")

        // Tapping with an active text selection clears the selection and does NOT turn the page.
        context.evaluateScript("hitTarget = plainPara; currentSelectionText = 'selected';")
        let selResult = context.evaluateScript("window.__taiyakuReader.handleTapAt(900, 400)")!
        #expect(selResult.objectForKeyedSubscript("kind").toString() == "selection")
        #expect(context.evaluateScript("removeAllRangesCount")!.toInt32() == 1)

        // Subsequent tap immediately resumes normal page turning with zero cooldown drop.
        let nextPageResult = context.evaluateScript("window.__taiyakuReader.handleTapAt(900, 400)")!
        #expect(nextPageResult.objectForKeyedSubscript("kind").toString() == "page")

        // Old click-based tap posting must not exist to avoid double-firing with native gesture.
        #expect(!script.contains("post('tap'"))
        #expect(exceptionMessage == nil)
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
        let script = BookThemeCSSGenerator.makeBridgeScript(
            viewportWidth: .nan,
            viewportHeight: .infinity,
            isPaged: true
        )
        #expect(css.contains("font-size: 18.0px !important"))
        #expect(css.contains("line-height: 1.50 !important"))
        #expect(!css.lowercased().contains("nanpx"))
        #expect(!css.lowercased().contains("infpx"))
        #expect(script.contains("viewportWidth: 200.00"))
        #expect(script.contains("viewportHeight: 200.00"))
        #expect(BookThemeCSSGenerator.columnCount(for: prefs, viewportWidth: .infinity) == 1)
        #expect(BookThemeCSSGenerator.columnCount(for: prefs, viewportWidth: .nan) == 1)
    }

    @Test func testNonHTMLSpineDocumentWrapsRasterAndSVGWithStyleInjection() {
        let rasterURL = URL(string: "taiyaku-epub://book/OEBPS/Images/cover.jpg")!
        let rasterDoc = BookThemeCSSGenerator.makeNonHTMLSpineDocument(
            data: Data([0xFF, 0xD8, 0xFF]),
            mimeType: "image/jpeg",
            rawResourceURL: rasterURL
        )
        let injectedRaster = BookThemeCSSGenerator.injectReaderAssets(
            into: rasterDoc,
            css: "body {}"
        )
        #expect(injectedRaster.contains("<img src=\"taiyaku-epub://book/OEBPS/Images/cover.jpg\""))
        #expect(injectedRaster.contains("id=\"taiyaku-reader-style\""))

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
            css: "body {}"
        )
        #expect(injectedSVG.contains("<svg xmlns=\"http://www.w3.org/2000/svg\""))
        #expect(injectedSVG.contains("<image href=\"../Images/cover.jpg\""))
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

    @Test func testChapterBoundaryDetectorHandlesRTLVerticalPaging() {
        let viewportWidth = 1024.0
        let contentWidth = 3072.0
        let pageCount = 3

        #expect(BookChapterBoundaryDetector.contentOffsetX(forPage: 0, viewportWidth: viewportWidth, contentWidth: contentWidth, pageCount: pageCount, isRTL: true) == 2048.0)
        #expect(BookChapterBoundaryDetector.contentOffsetX(forPage: 1, viewportWidth: viewportWidth, contentWidth: contentWidth, pageCount: pageCount, isRTL: true) == 1024.0)
        #expect(BookChapterBoundaryDetector.contentOffsetX(forPage: 2, viewportWidth: viewportWidth, contentWidth: contentWidth, pageCount: pageCount, isRTL: true) == 0.0)

        #expect(BookChapterBoundaryDetector.contentOffsetX(forPage: 0, viewportWidth: viewportWidth, contentWidth: contentWidth, pageCount: pageCount, isRTL: false) == 0.0)
        #expect(BookChapterBoundaryDetector.contentOffsetX(forPage: 1, viewportWidth: viewportWidth, contentWidth: contentWidth, pageCount: pageCount, isRTL: false) == 1024.0)
        #expect(BookChapterBoundaryDetector.contentOffsetX(forPage: 2, viewportWidth: viewportWidth, contentWidth: contentWidth, pageCount: pageCount, isRTL: false) == 2048.0)

        #expect(BookChapterBoundaryDetector.pageIndex(forOffsetX: 2048.0, viewportWidth: viewportWidth, contentWidth: contentWidth, pageCount: pageCount, isRTL: true) == 0)
        #expect(BookChapterBoundaryDetector.pageIndex(forOffsetX: 1024.0, viewportWidth: viewportWidth, contentWidth: contentWidth, pageCount: pageCount, isRTL: true) == 1)
        #expect(BookChapterBoundaryDetector.pageIndex(forOffsetX: 0.0, viewportWidth: viewportWidth, contentWidth: contentWidth, pageCount: pageCount, isRTL: true) == 2)

        // Swiping left-to-right from page 0 advances to page 1.
        let landOnMiddle = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 0,
            pageCount: pageCount,
            viewportWidth: viewportWidth,
            contentWidth: contentWidth,
            contentOffsetX: 1900.0,
            targetOffsetX: 1024.0,
            velocityX: -0.9,
            isRTL: true
        )
        #expect(landOnMiddle == .stayInChapter(targetPage: 1))

        // Over-pulling / flicking past page 2 (leftmost) advances to next chapter.
        let nextChapter = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 2,
            pageCount: pageCount,
            viewportWidth: viewportWidth,
            contentWidth: contentWidth,
            contentOffsetX: -16.0,
            targetOffsetX: 0.0,
            velocityX: -0.4,
            isRTL: true
        )
        #expect(nextChapter == .nextChapter)

        // Over-pulling / flicking back past page 0 (rightmost) retreats to previous chapter.
        let previousChapter = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 0,
            pageCount: pageCount,
            viewportWidth: viewportWidth,
            contentWidth: contentWidth,
            contentOffsetX: 2070.0,
            targetOffsetX: 2048.0,
            velocityX: 0.4,
            isRTL: true
        )
        #expect(previousChapter == .previousChapter)

        // Cancelled over-pull at page 2 stays on page 2.
        let cancelledAtEnd = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 2,
            pageCount: pageCount,
            viewportWidth: viewportWidth,
            contentWidth: contentWidth,
            contentOffsetX: -36.0,
            targetOffsetX: 0.0,
            velocityX: 0.45,
            isRTL: true
        )
        #expect(cancelledAtEnd == .stayInChapter(targetPage: 2))

        // Single-page RTL cover: flick left-to-right -> .nextChapter, right-to-left -> .previousChapter.
        let singleForward = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 0,
            pageCount: 1,
            viewportWidth: viewportWidth,
            contentWidth: viewportWidth,
            contentOffsetX: -14.0,
            targetOffsetX: 0.0,
            velocityX: -0.35,
            isRTL: true
        )
        #expect(singleForward == .nextChapter)

        let singleBackward = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: 0,
            pageCount: 1,
            viewportWidth: viewportWidth,
            contentWidth: viewportWidth,
            contentOffsetX: 14.0,
            targetOffsetX: 0.0,
            velocityX: 0.35,
            isRTL: true
        )
        #expect(singleBackward == .previousChapter)
    }

    @Test func testBoundarySwipeMathComputesOneToOneLTRAndRTLTransforms() {
        // LTR forward (.next): dragging finger left 200pt with 92pt UIScrollView rubber-band overscroll.
        let ltrNext = BookBoundarySwipeMath.computeInteractiveTransform(
            direction: .next,
            viewportWidth: 1000,
            overscrollMagnitude: 92,
            fingerTranslationX: -200,
            isRTL: false
        )
        #expect(ltrNext.currentExtraShiftX == -108)
        #expect(ltrNext.neighborOffsetX == 800)
        #expect(abs(ltrNext.progress - 0.20) < 0.0001)
        #expect(ltrNext.commitCurrentExtraShiftX == -908)
        #expect(ltrNext.cancelNeighborOffsetX == 1000)

        // LTR backward (.previous): dragging finger right 250pt with 110pt overscroll.
        let ltrPrev = BookBoundarySwipeMath.computeInteractiveTransform(
            direction: .previous,
            viewportWidth: 1000,
            overscrollMagnitude: 110,
            fingerTranslationX: 250,
            isRTL: false
        )
        #expect(ltrPrev.currentExtraShiftX == 140)
        #expect(ltrPrev.neighborOffsetX == -750)
        #expect(abs(ltrPrev.progress - 0.25) < 0.0001)
        #expect(ltrPrev.commitCurrentExtraShiftX == 890)
        #expect(ltrPrev.cancelNeighborOffsetX == -1000)

        // RTL vertical Japanese forward (.next): dragging finger right 300pt pulls next chapter in from left.
        let rtlNext = BookBoundarySwipeMath.computeInteractiveTransform(
            direction: .next,
            viewportWidth: 1000,
            overscrollMagnitude: 120,
            fingerTranslationX: 300,
            isRTL: true
        )
        #expect(rtlNext.currentExtraShiftX == 180)
        #expect(rtlNext.neighborOffsetX == -700)
        #expect(abs(rtlNext.progress - 0.30) < 0.0001)
        #expect(rtlNext.commitCurrentExtraShiftX == 880)
        #expect(rtlNext.cancelNeighborOffsetX == -1000)

        // RTL vertical Japanese backward (.previous): dragging finger left pulls previous chapter in from right.
        let rtlPrev = BookBoundarySwipeMath.computeInteractiveTransform(
            direction: .previous,
            viewportWidth: 1000,
            overscrollMagnitude: 80,
            fingerTranslationX: -180,
            isRTL: true
        )
        #expect(rtlPrev.currentExtraShiftX == -100)
        #expect(rtlPrev.neighborOffsetX == 820)
        #expect(rtlPrev.commitCurrentExtraShiftX == -920)
        #expect(rtlPrev.cancelNeighborOffsetX == 1000)
    }

    @Test func testBoundarySwipeCommitDecisionRespectsProgressAndFlickVelocity() {
        // LTR forward: slow drag past 50% midpoint commits; slow drag under 50% glides back like UIScrollView.
        #expect(
            BookBoundarySwipeMath.shouldCommit(
                progress: 0.52,
                fingerVelocityX: 0.0,
                viewportWidth: 1000,
                direction: .next,
                isRTL: false
            ) == true
        )
        #expect(
            BookBoundarySwipeMath.shouldCommit(
                progress: 0.30,
                fingerVelocityX: 0.0,
                viewportWidth: 1000,
                direction: .next,
                isRTL: false
            ) == false
        )
        // LTR forward: leftward finger flick (negative pan velocityX) commits even at small drag distance.
        #expect(
            BookBoundarySwipeMath.shouldCommit(
                progress: 0.08,
                fingerVelocityX: -450.0,
                viewportWidth: 1000,
                direction: .next,
                isRTL: false
            ) == true
        )
        // LTR forward: dragging forward past midpoint then flicking back right cancels cleanly.
        #expect(
            BookBoundarySwipeMath.shouldCommit(
                progress: 0.65,
                fingerVelocityX: 500.0,
                viewportWidth: 1000,
                direction: .next,
                isRTL: false
            ) == false
        )
        // RTL forward: rightward finger flick (positive pan velocityX) commits.
        #expect(
            BookBoundarySwipeMath.shouldCommit(
                progress: 0.09,
                fingerVelocityX: 450.0,
                viewportWidth: 1000,
                direction: .next,
                isRTL: true
            ) == true
        )
        // RTL previous: leftward finger flick (negative pan velocityX) commits.
        #expect(
            BookBoundarySwipeMath.shouldCommit(
                progress: 0.09,
                fingerVelocityX: -450.0,
                viewportWidth: 1000,
                direction: .previous,
                isRTL: true
            ) == true
        )

        // Critically damped spring matches finger release velocity without overshoot.
        let commitSpring = BookBoundarySwipeMath.springParameters(
            remainingDistanceX: -700.0,
            fingerVelocityX: -1400.0
        )
        #expect(commitSpring.mass == 1.0)
        #expect(abs(commitSpring.damping - 2.0 * sqrt(commitSpring.stiffness)) < 0.0001)
        #expect(abs(commitSpring.initialVelocityDX - 2.0) < 0.0001)

        // Opposing velocity on cancel stays negative so the page decelerates to zero before reversing.
        let reverseSpring = BookBoundarySwipeMath.springParameters(
            remainingDistanceX: 200.0,
            fingerVelocityX: -100.0
        )
        #expect(abs(reverseSpring.initialVelocityDX - (-0.5)) < 0.0001)

        // Very high velocity right near the destination clamps below critical frequency to prevent overshoot.
        let nearTargetSpring = BookBoundarySwipeMath.springParameters(
            remainingDistanceX: -10.0,
            fingerVelocityX: -3000.0
        )
        #expect(nearTargetSpring.initialVelocityDX > 0)
        #expect(nearTargetSpring.initialVelocityDX < sqrt(nearTargetSpring.stiffness))

        // Pinned interactive transform (overscrollMagnitude = 0) tracks 1:1 with zero rubber-band offset.
        let pinnedLTR = BookBoundarySwipeMath.computeInteractiveTransform(
            direction: .next,
            viewportWidth: 1000,
            fingerTranslationX: -240,
            isRTL: false
        )
        #expect(pinnedLTR.currentExtraShiftX == -240)
        #expect(pinnedLTR.neighborOffsetX == 760)
        #expect(pinnedLTR.commitCurrentExtraShiftX == -1000)
        #expect(pinnedLTR.cancelNeighborOffsetX == 1000)

        // Unified closed-form critically damped spring preserves start position, matches release velocity,
        // never overshoots target even under very fast flicks, and settles cleanly.
        let spring = BookSwipeSpringState(
            startValue: -200.0,
            targetValue: -1000.0,
            initialVelocity: -1600.0
        )
        let t0 = spring.evaluate(at: 0.0)
        #expect(abs(t0.value - (-200.0)) < 0.0001)
        #expect(abs(t0.velocity - (-1600.0)) < 0.0001)
        #expect(t0.isSettled == false)

        // Monotonic approach with zero overshoot past -1000 across the entire trajectory.
        var prev = t0.value
        for step in 1...60 {
            let sample = spring.evaluate(at: Double(step) * 0.02)
            #expect(sample.value <= prev + 0.001)
            #expect(sample.value >= -1000.0 - 0.001)
            prev = sample.value
        }
        let settled = spring.evaluate(at: 1.2)
        #expect(settled.isSettled == true)
        #expect(settled.value == -1000.0)

        // Extreme near-target flick clamps velocity so it never overshoots target.
        let extremeFlick = BookSwipeSpringState(
            startValue: -990.0,
            targetValue: -1000.0,
            initialVelocity: -5000.0
        )
        for step in 1...40 {
            let sample = extremeFlick.evaluate(at: Double(step) * 0.01)
            #expect(sample.value >= -1000.0 - 0.001)
        }

        // Rubber-band damping stays monotonic and strictly below linear drag at book edges.
        let rb = BookBoundarySwipeMath.rubberBand(200.0, dimension: 1000.0)
        #expect(rb > 0 && rb < 200.0)
        #expect(abs(BookBoundarySwipeMath.rubberBand(-200.0, dimension: 1000.0) + rb) < 0.0001)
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
        guard let captureRange = script.range(of: "function searchHitOnScreen("),
              let restoreRange = script.range(of: "function restoreAnchor(")
        else {
            Issue.record("Missing searchHitOnScreen or restoreAnchor in bridge script")
            return
        }
        let captureBody = String(script[captureRange.lowerBound..<restoreRange.lowerBound])
        #expect(captureBody.contains("mark.taiyaku-search-hit"))
    }

    static func makeDOMShimScript(
        innerWidth: Double = 400,
        innerHeight: Double = 800,
        scrollWidth: Double = 1200,
        scrollHeight: Double = 800,
        readyState: String = "loading",
        executeRAFs: Bool = false
    ) -> String {
        let rafImpl = executeRAFs
            ? "function(cb) { if (typeof cb === 'function') { cb(); } }"
            : "function() {}"
        return """
        var window = this;
        window.innerWidth = \(innerWidth);
        window.innerHeight = \(innerHeight);
        window.scrollX = 0;
        window.scrollY = 0;
        window.scrollTo = function(x, y) { window.scrollX = x; window.scrollY = y; };
        window.requestAnimationFrame = \(rafImpl);
        window.addEventListener = function() {};
        window.__postedMessages = [];
        window.webkit = {
          messageHandlers: {
            taiyakuBook: {
              postMessage: function(msg) { window.__postedMessages.push(msg); }
            }
          }
        };
        var NodeFilter = { SHOW_TEXT: 4 };

        function makeStyleObject() {
          var st = {};
          var raw = '';
          Object.defineProperty(st, 'cssText', {
            enumerable: true,
            get: function() { return raw; },
            set: function(val) {
              raw = String(val || '');
              var decls = raw.split(';');
              for (var i = 0; i < decls.length; i++) {
                var idx = decls[i].indexOf(':');
                if (idx === -1) { continue; }
                var prop = decls[i].slice(0, idx).trim().toLowerCase();
                var v = decls[i].slice(idx + 1).trim();
                if (!prop) { continue; }
                var camel = prop.replace(/^-webkit-/, 'webkit-').replace(/-([a-z])/g, function(_, ch) { return ch.toUpperCase(); });
                st[camel] = v;
                st[prop] = v;
              }
            }
          });
          st.getPropertyValue = function(name) {
            return st[String(name || '').toLowerCase()] || '';
          };
          return st;
        }

        function MockNode(nodeType) {
          this.nodeType = nodeType;
          this.parentNode = null;
          this.childNodes = [];
          this.firstChild = null;
          this.nextSibling = null;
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

        // A character has the rectangle of the element around it. A test that lays out text replaces this.
        function Range() {}
        Range.prototype.setStart = function(node, offset) { this.node = node; this.start = offset; };
        Range.prototype.setEnd = function(node, offset) { this.end = offset; };
        Range.prototype.getClientRects = function() {
          return this.start < this.end ? this.node.parentNode.getClientRects() : [];
        };

        function ElementNode(tag) {
          MockNode.call(this, 1);
          this.tagName = tag.toUpperCase();
          this.attrs = {};
          this.id = '';
          this.style = makeStyleObject();
          this.scrollWidth = \(scrollWidth);
          this.scrollHeight = \(scrollHeight);
          this._customRect = null;
        }
        ElementNode.prototype = Object.create(MockNode.prototype);
        Object.defineProperty(ElementNode.prototype, '_rect', {
          configurable: true,
          get: function() {
            var cur = this;
            while (cur) {
              if (cur._customRect) { return cur._customRect; }
              cur = cur.parentNode;
            }
            return { left: 0, right: 100, top: 0, bottom: 20, width: 100, height: 20 };
          },
          set: function(v) {
            this._customRect = v;
          }
        });
        Object.defineProperty(ElementNode.prototype, 'textContent', {
          configurable: true,
          get: function() {
            var out = '';
            for (var i = 0; i < this.childNodes.length; i++) {
              var c = this.childNodes[i];
              out += (c.nodeType === 3) ? (c.nodeValue || '') : (c.textContent || '');
            }
            return out;
          },
          set: function(v) {
            this.childNodes = [];
            if (v !== null && v !== undefined && String(v).length > 0) {
              this.appendChild(new TextNode(String(v)));
            } else {
              this.relayout();
            }
          }
        });
        ElementNode.prototype.setAttribute = function(k, v) {
          this.attrs[k] = v;
          if (k === 'id') { this.id = v; }
        };
        ElementNode.prototype.getAttribute = function(k) {
          return this.attrs[k] || null;
        };
        ElementNode.prototype.getBoundingClientRect = function() {
          var r = this._rect;
          return {
            left: r.left - window.scrollX,
            right: r.right - window.scrollX,
            top: r.top - window.scrollY,
            bottom: r.bottom - window.scrollY,
            width: r.width,
            height: r.height
          };
        };
        ElementNode.prototype.getClientRects = function() {
          return [this.getBoundingClientRect()];
        };
        ElementNode.prototype.querySelectorAll = function(selector) {
          var out = [];
          var selectors = selector.split(',').map(function(s) { return s.trim(); });
          function matchesSingle(el, sel) {
            if (sel === '*') { return true; }
            if (sel.charAt(0) === '#') {
              return el.id === sel.slice(1);
            }
            var dotIdx = sel.indexOf('.');
            if (dotIdx !== -1) {
              var tagPart = sel.slice(0, dotIdx).toUpperCase();
              var clsPart = sel.slice(dotIdx + 1);
              if (tagPart && el.tagName !== tagPart) { return false; }
              var classes = (el.attrs['class'] || '').split(/\\s+/);
              return classes.indexOf(clsPart) !== -1;
            }
            return el.tagName === sel.toUpperCase();
          }
          function matches(el) {
            for (var i = 0; i < selectors.length; i++) {
              if (matchesSingle(el, selectors[i])) { return true; }
            }
            return false;
          }
          function walk(node) {
            for (var i = 0; i < node.childNodes.length; i++) {
              var ch = node.childNodes[i];
              if (ch.nodeType === 1) {
                if (matches(ch)) { out.push(ch); }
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

        function makeEl(tag, children) {
          var el = new ElementNode(tag);
          for (var i = 0; i < (children || []).length; i++) {
            var c = children[i];
            el.appendChild(typeof c === 'string' ? new TextNode(c) : c);
          }
          return el;
        }

        var document = {
          readyState: '\(readyState)',
          documentElement: new ElementNode('html'),
          head: new ElementNode('head'),
          body: new ElementNode('body'),
          addEventListener: function() {},
          createElementNS: function(ns, tag) { return new ElementNode(tag); },
          createElement: function(tag) { return new ElementNode(tag); },
          getElementById: function(id) {
            var all = document.documentElement.querySelectorAll('*');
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
    }

    @Test func testBridgeScriptSearchHighlightRuntimeDOMAndFoldingParity() {
        let script = BookThemeCSSGenerator.makeBridgeScript(viewportWidth: 400, isPaged: true)
        let context = JSContext()!
        var exceptionMessage: String?
        context.exceptionHandler = { _, exception in
            exceptionMessage = exception?.toString()
        }

        context.evaluateScript(Self.makeDOMShimScript())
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

        // 6. Reflow via applyStyle anchors on active on-screen <mark> and keeps it on screen (paged & scroll),
        // where it is when there is room for it, and in view when there is not.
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
        #expect(context.evaluateScript("window.scrollY")!.toDouble() == 0)
        context.evaluateScript("window.__taiyakuReader.applyStyle('body {}', 400, 400, false, false)")
        #expect(context.evaluateScript("window.scrollY")!.toDouble() == 300)
        context.evaluateScript("window.__taiyakuReader.applyStyle('body {}', 400, 800, false, false)")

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

    @Test func testBridgeScriptVerticalPagedAxisMetricsSentinelAndAnchors() {
        let script = BookThemeCSSGenerator.makeBridgeScript(
            viewportWidth: 1024,
            viewportHeight: 768,
            isPaged: true,
            isVertical: true
        )
        let context = JSContext()!
        var exceptionMessage: String?
        context.exceptionHandler = { _, exception in
            exceptionMessage = exception?.toString()
        }

        context.evaluateScript(Self.makeDOMShimScript(
            innerWidth: 1024,
            innerHeight: 768,
            scrollWidth: 6120,
            scrollHeight: 768,
            readyState: "complete",
            executeRAFs: true
        ))
        #expect(exceptionMessage == nil)

        context.evaluateScript("""
        var p0 = makeEl('p', ['第12章のはじめ']);
        p0._rect = { left: 100, right: 980, top: 40, bottom: 80, width: 880, height: 40 };
        var pVis = makeEl('p', ['見えている12段落']);
        Object.defineProperty(pVis, '_rect', {
          configurable: true,
          get: function() {
            var st = document.getElementById('taiyaku-reader-style');
            if (st && st.textContent && st.textContent.indexOf('horizontal-tb') !== -1) {
              return { left: 2100, right: 2900, top: 40, bottom: 80, width: 800, height: 40 };
            }
            return { left: -900, right: -100, top: 40, bottom: 80, width: 800, height: 40 };
          }
        });
        var pLast = makeEl('p', ['最後の段落']);
        pLast.setAttribute('id', 'pLast');
        pLast._rect = { left: -4350, right: -4301, top: 40, bottom: 80, width: 49, height: 40 };
        document.body.appendChild(p0);
        document.body.appendChild(pVis);
        document.body.appendChild(pLast);
        """)
        #expect(exceptionMessage == nil)

        context.evaluateScript(script)
        #expect(exceptionMessage == nil)

        // 1. #taiyaku-rtl-end sentinel created on documentElement at left: -5120px when pages == 6.
        #expect(context.evaluateScript("document.getElementById('taiyaku-rtl-end') !== null")!.toBool() == true)
        #expect(context.evaluateScript("document.getElementById('taiyaku-rtl-end').parentNode === document.documentElement")!.toBool() == true)
        #expect(context.evaluateScript("document.getElementById('taiyaku-rtl-end').style.left")!.toString() == "-5120px")
        #expect(context.evaluateScript("window.__postedMessages.length")!.toInt32() == 1)
        #expect(context.evaluateScript("window.__postedMessages[0].pageCount")!.toInt32() == 6)

        // 2. scrollToProgress(0) and scrollToProgress(1) and computeMetrics() at -1024.
        let p0Metrics = context.evaluateScript("window.__taiyakuReader.scrollToProgress(0)")!
        #expect(context.evaluateScript("window.scrollX")!.toDouble() == 0)
        #expect(context.evaluateScript("Object.is(window.scrollX, -0)")!.toBool() == false)
        #expect(p0Metrics.objectForKeyedSubscript("currentPage").toInt32() == 0)

        let pEndMetrics = context.evaluateScript("window.__taiyakuReader.scrollToProgress(1)")!
        #expect(context.evaluateScript("window.scrollX")!.toDouble() == -5120)
        #expect(pEndMetrics.objectForKeyedSubscript("currentPage").toInt32() == 5)
        #expect(pEndMetrics.objectForKeyedSubscript("pageCount").toInt32() == 6)

        context.evaluateScript("window.scrollX = -1024;")
        let midMetrics = context.evaluateScript("window.__taiyakuReader.computeMetrics()")!
        #expect(midMetrics.objectForKeyedSubscript("currentPage").toInt32() == 1)
        #expect(midMetrics.objectForKeyedSubscript("pageCount").toInt32() == 6)
        #expect(midMetrics.objectForKeyedSubscript("scrollWidth").toInt32() == 6144)

        // 3. scrollToFragment and highlightSearchMatch compute W - rect.right - scrollX -> -page * W.
        context.evaluateScript("window.scrollX = 0;")
        let fragMetrics = context.evaluateScript("window.__taiyakuReader.scrollToFragment('pLast')")!
        #expect(context.evaluateScript("window.scrollX")!.toDouble() == -5120)
        #expect(fragMetrics.objectForKeyedSubscript("currentPage").toInt32() == 5)

        context.evaluateScript("window.scrollX = -1024;")
        let fragFromPage1 = context.evaluateScript("window.__taiyakuReader.scrollToFragment('pLast')")!
        #expect(context.evaluateScript("window.scrollX")!.toDouble() == -5120)
        #expect(fragFromPage1.objectForKeyedSubscript("currentPage").toInt32() == 5)

        context.evaluateScript("window.scrollX = 0;")
        let hitResult = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('最後の段落', 0, 0)")!
        #expect(hitResult.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("window.scrollX")!.toDouble() == -5120)
        #expect(hitResult.objectForKeyedSubscript("metrics").objectForKeyedSubscript("currentPage").toInt32() == 5)
        context.evaluateScript("window.__taiyakuReader.clearSearchHighlight()")

        // 4. Sentinel omitted when pages == 1.
        context.evaluateScript("document.documentElement.scrollWidth = 1024; document.body.scrollWidth = 1024;")
        let singleMetrics = context.evaluateScript("window.__taiyakuReader.applyStyle('body {}', 1024, 768, true, true)")!
        #expect(singleMetrics.objectForKeyedSubscript("pageCount").toInt32() == 1)
        #expect(context.evaluateScript("document.getElementById('taiyaku-rtl-end') === null")!.toBool() == true)

        // 5. Switching vertical -> horizontal removes #taiyaku-rtl-end, unwraps .taiyaku-upright, and restores visible anchor in LTR.
        context.evaluateScript("document.documentElement.scrollWidth = 6120; document.body.scrollWidth = 6120;")
        context.evaluateScript("window.__taiyakuReader.applyStyle('body {}', 1024, 768, true, true);")
        #expect(context.evaluateScript("document.querySelectorAll('span.taiyaku-upright').length")!.toInt32() == 2)
        context.evaluateScript("window.scrollX = -1024;")

        let ltrMetrics = context.evaluateScript("window.__taiyakuReader.applyStyle('html, body { writing-mode: horizontal-tb !important; }', 1024, 768, true, false)")!
        #expect(context.evaluateScript("document.getElementById('taiyaku-rtl-end') === null")!.toBool() == true)
        #expect(context.evaluateScript("document.querySelectorAll('span.taiyaku-upright').length")!.toInt32() == 0)
        #expect(context.evaluateScript("pVis.childNodes.length")!.toInt32() == 1)
        #expect(context.evaluateScript("pVis.firstChild.nodeValue")!.toString() == "見えている12段落")
        #expect(context.evaluateScript("window.scrollX")!.toDouble() == 2048)
        #expect(ltrMetrics.objectForKeyedSubscript("currentPage").toInt32() == 2)
        #expect(exceptionMessage == nil)
    }

    @Test func testBridgeScriptVerticalScrollAxis() {
        let script = BookThemeCSSGenerator.makeBridgeScript(
            viewportWidth: 1024,
            viewportHeight: 768,
            isPaged: false,
            isVertical: true
        )
        let context = JSContext()!
        var exceptionMessage: String?
        context.exceptionHandler = { _, exception in
            exceptionMessage = exception?.toString()
        }

        context.evaluateScript(Self.makeDOMShimScript(
            innerWidth: 1024,
            innerHeight: 768,
            scrollWidth: 5148,
            scrollHeight: 768,
            readyState: "complete",
            executeRAFs: true
        ))
        #expect(exceptionMessage == nil)

        context.evaluateScript("""
        var pStart = makeEl('p', ['冒頭の文章']);
        pStart._rect = { left: 850, right: 980, top: 40, bottom: 80, width: 130, height: 40 };
        var pMid = makeEl('p', ['途中の目標語を含む段落']);
        pMid._rect = { left: -2100, right: -1976, top: 40, bottom: 80, width: 124, height: 40 };
        var pFrag = makeEl('p', ['移動先']);
        pFrag.setAttribute('id', 'pFrag');
        pFrag._rect = { left: -500, right: -376, top: 40, bottom: 80, width: 124, height: 40 };
        document.body.appendChild(pStart);
        document.body.appendChild(pMid);
        document.body.appendChild(pFrag);
        """)
        context.evaluateScript(script)
        #expect(exceptionMessage == nil)

        #expect(context.evaluateScript("document.getElementById('taiyaku-rtl-end') === null")!.toBool() == true)

        let halfMetrics = context.evaluateScript("window.__taiyakuReader.scrollToProgress(0.5)")!
        #expect(context.evaluateScript("window.scrollX")!.toDouble() == -2062)
        #expect(halfMetrics.objectForKeyedSubscript("pageCount").toInt32() == 1)
        #expect(abs(halfMetrics.objectForKeyedSubscript("progress").toDouble() - 0.5) < 0.0001)

        let readBack = context.evaluateScript("window.__taiyakuReader.computeMetrics()")!
        #expect(abs(readBack.objectForKeyedSubscript("progress").toDouble() - 0.5) < 0.0001)

        // highlightSearchMatch scrolls window.scrollTo(-Math.max(0, start - W * 0.3), 0).
        // With scrollX = -2062, rect.right = -1976 - (-2062) = 86, so start = 1024 - 86 - (-2062) = 3000.
        let hitResult = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('目標語', 0, 0)")!
        #expect(hitResult.objectForKeyedSubscript("found").toBool() == true)
        #expect(abs(context.evaluateScript("window.scrollX")!.toDouble() - (-2692.8)) < 0.001)

        let nearStartHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('冒頭', 0, 0)")!
        #expect(nearStartHit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("window.scrollX")!.toDouble() == 0)

        context.evaluateScript("window.__taiyakuReader.scrollToFragment('pFrag')")
        #expect(context.evaluateScript("window.scrollX")!.toDouble() == -1352)
        #expect(exceptionMessage == nil)
    }

    @Test func testBridgeScriptTateChuYokoRulesAndSearchOffsetParity() {
        let script = BookThemeCSSGenerator.makeBridgeScript(
            viewportWidth: 1024,
            viewportHeight: 768,
            isPaged: true,
            isVertical: true
        )
        let context = JSContext()!
        var exceptionMessage: String?
        context.exceptionHandler = { _, exception in
            exceptionMessage = exception?.toString()
        }

        context.evaluateScript(Self.makeDOMShimScript(
            innerWidth: 1024,
            innerHeight: 768,
            scrollWidth: 2048,
            scrollHeight: 768,
            readyState: "complete",
            executeRAFs: true
        ))
        #expect(exceptionMessage == nil)

        context.evaluateScript("""
        var chapter = makeEl('p', [
          '第12章と3年、123人、１2個、1２個、',
          makeEl('span', ['1']),
          makeEl('span', ['2']),
          '、',
          makeEl('span', ['1']),
          makeEl('span', ['23']),
          '、',
          makeEl('ruby', ['漢字', makeEl('rt', ['12']), makeEl('rp', ['99'])]),
          '、'
        ]);
        chapter.setAttribute('id', 'chapter');
        var preEl = makeEl('pre', ['45']);
        var codeEl = makeEl('p', [makeEl('code', ['88'])]);
        var scriptEl = makeEl('script', ['67']);
        var styleEl = makeEl('style', ['56']);
        var noscriptEl = makeEl('noscript', ['34']);
        var svgEl = makeEl('svg', [makeEl('text', ['21'])]);
        document.body.appendChild(chapter);
        document.body.appendChild(preEl);
        document.body.appendChild(codeEl);
        document.body.appendChild(scriptEl);
        document.body.appendChild(styleEl);
        document.body.appendChild(noscriptEl);
        document.body.appendChild(svgEl);
        """)
        context.evaluateScript(script)
        #expect(exceptionMessage == nil)

        // 1. Only standalone 1-2 ASCII digits ("12" and "3") are wrapped in span.taiyaku-upright.
        let uprightTexts = context.evaluateScript("""
        Array.prototype.map.call(document.querySelectorAll('span.taiyaku-upright'), function(s) {
          return s.textContent;
        }).join('|');
        """)!.toString()
        #expect(uprightTexts == "12|3")

        // Skipped tags and split spans must contain zero .taiyaku-upright wrappers.
        #expect(context.evaluateScript("preEl.querySelectorAll('span.taiyaku-upright').length")!.toInt32() == 0)
        #expect(context.evaluateScript("codeEl.querySelectorAll('span.taiyaku-upright').length")!.toInt32() == 0)
        #expect(context.evaluateScript("scriptEl.querySelectorAll('span.taiyaku-upright').length")!.toInt32() == 0)
        #expect(context.evaluateScript("styleEl.querySelectorAll('span.taiyaku-upright').length")!.toInt32() == 0)
        #expect(context.evaluateScript("noscriptEl.querySelectorAll('span.taiyaku-upright').length")!.toInt32() == 0)
        #expect(context.evaluateScript("svgEl.querySelectorAll('span.taiyaku-upright').length")!.toInt32() == 0)
        #expect(context.evaluateScript("chapter.querySelector('rt').querySelectorAll('span.taiyaku-upright').length")!.toInt32() == 0)
        #expect(context.evaluateScript("chapter.querySelector('rp').querySelectorAll('span.taiyaku-upright').length")!.toInt32() == 0)

        // 2. highlightSearchMatch("12章", 0, 0) highlights exact match without broken .taiyaku-upright inside <mark>,
        // and clearSearchHighlight() restores <span class="taiyaku-upright">12</span>.
        let fullHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('12章', 0, 0)")!
        #expect(fullHit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit').length")!.toInt32() == 1)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].textContent")!.toString() == "12章")
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].querySelectorAll('span.taiyaku-upright').length")!.toInt32() == 0)
        #expect(context.evaluateScript("Array.prototype.map.call(document.querySelectorAll('span.taiyaku-upright'), function(s) { return s.textContent; }).join('|')")!.toString() == "3")

        context.evaluateScript("window.__taiyakuReader.clearSearchHighlight()")
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit').length")!.toInt32() == 0)
        #expect(context.evaluateScript("Array.prototype.map.call(document.querySelectorAll('span.taiyaku-upright'), function(s) { return s.textContent; }).join('|')")!.toString() == "12|3")

        // 3. highlightSearchMatch("2章", 0, 0) splits "12" mid-number, leaving adjacent "1" unwrapped while highlighted,
        // and restores <span class="taiyaku-upright">12</span> after clearSearchHighlight().
        let splitHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('2章', 0, 0)")!
        #expect(splitHit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit').length")!.toInt32() == 1)
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit')[0].textContent")!.toString() == "2章")
        #expect(context.evaluateScript("chapter.firstChild.nodeValue")!.toString() == "第1")
        #expect(context.evaluateScript("Array.prototype.map.call(document.querySelectorAll('span.taiyaku-upright'), function(s) { return s.textContent; }).join('|')")!.toString() == "3")

        context.evaluateScript("window.__taiyakuReader.clearSearchHighlight()")
        #expect(context.evaluateScript("document.querySelectorAll('mark.taiyaku-search-hit').length")!.toInt32() == 0)
        #expect(context.evaluateScript("Array.prototype.map.call(document.querySelectorAll('span.taiyaku-upright'), function(s) { return s.textContent; }).join('|')")!.toString() == "12|3")
        #expect(context.evaluateScript("chapter.firstChild.nodeValue")!.toString() == "第")
        #expect(context.evaluateScript("chapter.childNodes[1].textContent")!.toString() == "12")

        // 4. Non-matching search preserves upright spans in vertical mode.
        let missHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('存在しない', 0, 0)")!
        #expect(missHit.objectForKeyedSubscript("found").toBool() == false)
        #expect(context.evaluateScript("Array.prototype.map.call(document.querySelectorAll('span.taiyaku-upright'), function(s) { return s.textContent; }).join('|')")!.toString() == "12|3")

        // 5. Reverse split ("第1") leaves trailing "2" unwrapped, while non-splitting adjacent match ("章") keeps "12" upright.
        let prefixSplit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('第1', 0, 0)")!
        #expect(prefixSplit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("Array.prototype.map.call(document.querySelectorAll('span.taiyaku-upright'), function(s) { return s.textContent; }).join('|')")!.toString() == "3")

        let adjacentHit = context.evaluateScript("window.__taiyakuReader.highlightSearchMatch('章', 0, 0)")!
        #expect(adjacentHit.objectForKeyedSubscript("found").toBool() == true)
        #expect(context.evaluateScript("Array.prototype.map.call(document.querySelectorAll('span.taiyaku-upright'), function(s) { return s.textContent; }).join('|')")!.toString() == "12|3")
        context.evaluateScript("window.__taiyakuReader.clearSearchHighlight()")

        // 6. Ruby base digits, <br/>-separated digits, and inline text-combine-upright handling.
        context.evaluateScript("""
        var inlineCombined = makeEl('span', ['77']);
        inlineCombined.setAttribute('style', 'text-combine-upright: all');
        var extra = makeEl('p', [
          makeEl('ruby', ['20歳', makeEl('rt', ['はたち'])]),
          '、',
          '5', makeEl('br', []), '6',
          '、',
          inlineCombined
        ]);
        document.body.appendChild(extra);
        window.__taiyakuReader.applyStyle('body {}', 1024, 768, true, true);
        """)
        #expect(context.evaluateScript("Array.prototype.map.call(extra.querySelectorAll('span.taiyaku-upright'), function(s) { return s.textContent; }).join('|')")!.toString() == "20|5|6")
        #expect(context.evaluateScript("inlineCombined.querySelectorAll('span.taiyaku-upright').length")!.toInt32() == 0)
        #expect(exceptionMessage == nil)
    }

    @Test("BookViewportMetrics.resolve starts text near the edges and above the reading line")
    func viewportMetricsResolveInitial() {
        for safeAreaTop in [0.0, 24, 32] {
            let ipad = BookViewportMetrics.resolve(
                width: 1032,
                height: 1376,
                safeAreaTop: safeAreaTop,
                safeAreaBottom: 20,
                readingLineReserve: 40,
                windowFillsScreen: true,
                previous: nil
            )
            #expect(ipad.topInset == 16, "safeAreaTop=\(safeAreaTop)")
            #expect(ipad.bottomInset == 50)
        }

        let iphone = BookViewportMetrics.resolve(
            width: 440,
            height: 956,
            safeAreaTop: 59,
            safeAreaBottom: 34,
            readingLineReserve: 48,
            windowFillsScreen: true,
            previous: nil
        )
        #expect(iphone.topInset == 63)
        #expect(iphone.bottomInset == 58)

        let iphoneWithoutLine = BookViewportMetrics.resolve(
            width: 440,
            height: 956,
            safeAreaTop: 59,
            safeAreaBottom: 34,
            readingLineReserve: 0,
            windowFillsScreen: true,
            previous: nil
        )
        #expect(iphoneWithoutLine.bottomInset == 34)
    }

    @Test("BookViewportMetrics.resolve keeps insets invariant when HUD toggles safe area at unchanged size")
    func viewportMetricsResolveIgnoresHUDChromeSafeAreaToggle() {
        let reading = BookViewportMetrics.resolve(
            width: 1032,
            height: 1376,
            safeAreaTop: 0,
            safeAreaBottom: 0,
            readingLineReserve: 40,
            windowFillsScreen: true,
            previous: nil
        )

        // Opening HUD shows iPadOS top bar / status bar and home indicator.
        let hudOpen = BookViewportMetrics.resolve(
            width: 1032,
            height: 1376,
            safeAreaTop: 32,
            safeAreaBottom: 20,
            readingLineReserve: 40,
            windowFillsScreen: true,
            previous: reading
        )
        #expect(hudOpen == reading)

        // Closing HUD hides them again.
        let hudClosed = BookViewportMetrics.resolve(
            width: 1032,
            height: 1376,
            safeAreaTop: 0,
            safeAreaBottom: 0,
            readingLineReserve: 40,
            windowFillsScreen: true,
            previous: hudOpen
        )
        #expect(hudClosed == reading)
    }

    @Test("BookViewportMetrics.resolve recomputes only the bottom when the reading line changes")
    func viewportMetricsResolveFollowsReadingLineAtUnchangedSize() {
        let shown = BookViewportMetrics.resolve(
            width: 1032,
            height: 1376,
            safeAreaTop: 0,
            safeAreaBottom: 0,
            readingLineReserve: 40,
            windowFillsScreen: true,
            previous: nil
        )
        let hidden = BookViewportMetrics.resolve(
            width: 1032,
            height: 1376,
            safeAreaTop: 50,
            safeAreaBottom: 20,
            readingLineReserve: 0,
            windowFillsScreen: true,
            previous: shown
        )
        #expect(hidden.topInset == shown.topInset)
        #expect(hidden.bottomInset == 16)
    }

    @Test("BookViewportMetrics.resolve preserves vertical insets across width-only resize and recomputes on height change")
    func viewportMetricsResolveHandlesSidePanelAndRotation() {
        let initial = BookViewportMetrics.resolve(
            width: 1032,
            height: 1376,
            safeAreaTop: 0,
            safeAreaBottom: 0,
            readingLineReserve: 40,
            windowFillsScreen: true,
            previous: nil
        )

        // Opening docked search panel while HUD is visible narrows width but keeps height unchanged.
        let withSearchPanel = BookViewportMetrics.resolve(
            width: 692,
            height: 1376,
            safeAreaTop: 50,
            safeAreaBottom: 40,
            readingLineReserve: 40,
            windowFillsScreen: true,
            previous: initial
        )
        #expect(withSearchPanel.width == 692)
        #expect(withSearchPanel.height == 1376)
        #expect(withSearchPanel.topInset == initial.topInset)
        #expect(withSearchPanel.bottomInset == initial.bottomInset)

        // Rotating iPhone from portrait (Dynamic Island top=59) to landscape (top=0) changes height -> recompute insets.
        let iphonePortrait = BookViewportMetrics.resolve(
            width: 440,
            height: 956,
            safeAreaTop: 59,
            safeAreaBottom: 34,
            readingLineReserve: 48,
            windowFillsScreen: true,
            previous: nil
        )
        let iphoneLandscape = BookViewportMetrics.resolve(
            width: 956,
            height: 440,
            safeAreaTop: 0,
            safeAreaBottom: 21,
            readingLineReserve: 0,
            windowFillsScreen: true,
            previous: iphonePortrait
        )
        #expect(iphoneLandscape.topInset == 16)
        #expect(iphoneLandscape.bottomInset == 16)
    }

    @Test("A window smaller than its screen keeps the text below the window controls")
    func viewportMetricsResolveClearsWindowControls() {
        func resolve(
            safeAreaTop: Double = 0,
            fills: Bool,
            previous: BookViewportMetrics? = nil
        ) -> BookViewportMetrics {
            BookViewportMetrics.resolve(
                width: 700,
                height: 1032,
                safeAreaTop: safeAreaTop,
                safeAreaBottom: 20,
                readingLineReserve: 40,
                windowFillsScreen: fills,
                previous: previous
            )
        }

        let full = resolve(fills: true)
        #expect(full.topInset == 16)
        #expect(resolve(fills: false).topInset == 40)

        // Tiling a window can change its width and not its height.
        let tiled = resolve(fills: false, previous: full)
        #expect(tiled.topInset == 40)
        #expect(resolve(fills: true, previous: tiled).topInset == 16)

        let cutout = resolve(safeAreaTop: 59, fills: true)
        #expect(cutout.topInset == 63)
        #expect(resolve(safeAreaTop: 59, fills: false).topInset == 63)
        #expect(resolve(safeAreaTop: 59, fills: false, previous: cutout).topInset == 63)
    }

    @Test("Showing or hiding the reading line is a layout change")
    func readingLinePreferenceIsALayoutChange() {
        let shown = BookReaderPreferences()
        var hidden = shown
        hidden.showsReadingLine = false
        #expect(!BookThemeCSSGenerator.hasMatchingLayoutPreferences(shown, hidden))
    }

    @Test("BookBoundarySwipeMath.shouldTriggerVolumeBoundary respects overscroll threshold and rejects backward cancel flicks")
    func boundarySwipeMathVolumeBoundaryTrigger() {
        // Deliberate pull >= 36pt past end of LTR book triggers volume boundary.
        #expect(BookBoundarySwipeMath.shouldTriggerVolumeBoundary(
            rawPull: 42,
            fingerVelocityX: -10,
            viewportWidth: 1032,
            direction: .next,
            isRTL: false
        ))

        // Pulling > 36pt then flicking backward to cancel (> 250 pt/s opposite direction) must NOT trigger.
        #expect(!BookBoundarySwipeMath.shouldTriggerVolumeBoundary(
            rawPull: 90,
            fingerVelocityX: 400,
            viewportWidth: 1032,
            direction: .next,
            isRTL: false
        ))

        // RTL vertical Japanese: forward is rightward (+X), backward cancel is leftward (-X).
        #expect(BookBoundarySwipeMath.shouldTriggerVolumeBoundary(
            rawPull: 40,
            fingerVelocityX: 15,
            viewportWidth: 1032,
            direction: .next,
            isRTL: true
        ))
        #expect(!BookBoundarySwipeMath.shouldTriggerVolumeBoundary(
            rawPull: 90,
            fingerVelocityX: -350,
            viewportWidth: 1032,
            direction: .next,
            isRTL: true
        ))

        // Small accidental nudge below threshold with low velocity does not trigger.
        #expect(!BookBoundarySwipeMath.shouldTriggerVolumeBoundary(
            rawPull: 18,
            fingerVelocityX: -40,
            viewportWidth: 1032,
            direction: .next,
            isRTL: false
        ))
    }

    @Test("BookThemeCSSGenerator.hasMatchingLayoutPreferences ignores pageTransition changes only")
    func layoutPreferencesIgnorePageTransition() {
        let base = BookReaderPreferences(pageTransition: .slide)
        let instant = BookReaderPreferences(pageTransition: .instant)
        let fade = BookReaderPreferences(pageTransition: .fade)
        let biggerFont = BookReaderPreferences(fontSize: base.fontSize + 2, pageTransition: .slide)

        #expect(BookThemeCSSGenerator.hasMatchingLayoutPreferences(base, instant))
        #expect(BookThemeCSSGenerator.hasMatchingLayoutPreferences(base, fade))
        #expect(!BookThemeCSSGenerator.hasMatchingLayoutPreferences(base, biggerFont))
    }

    @Test("JS handleTapAt resolves SVG anchor href.baseVal strings")
    func jsHandleTapAtResolvesSVGAnchorBaseVal() {
        let script = BookThemeCSSGenerator.makeBridgeScript(
            viewportWidth: 800,
            viewportHeight: 1000,
            isPaged: true,
            isVertical: false
        )
        let context = JSContext()!
        var exceptionMessage: String?
        context.exceptionHandler = { _, exception in
            exceptionMessage = exception?.toString()
        }
        context.evaluateScript(Self.makeDOMShimScript(
            innerWidth: 800,
            innerHeight: 1000,
            scrollWidth: 800,
            scrollHeight: 1000,
            readyState: "complete",
            executeRAFs: false
        ))
        context.evaluateScript("""
        var svgAnchor = makeEl('a', ['SVG Link']);
        svgAnchor.setAttribute('href', 'ch2.xhtml#sec1');
        svgAnchor.href = { baseVal: 'taiyaku-epub://book/ch2.xhtml#sec1', animVal: 'taiyaku-epub://book/ch2.xhtml#sec1' };
        document.elementFromPoint = function() { return svgAnchor; };
        """)
        context.evaluateScript(script)
        let result = context.evaluateScript("window.__taiyakuReader.handleTapAt(100, 100)")!
        #expect(exceptionMessage == nil)
        #expect(result.objectForKeyedSubscript("kind").toString() == "link")
        #expect(result.objectForKeyedSubscript("href").toString() == "taiyaku-epub://book/ch2.xhtml#sec1")
    }

    @Test("decodeText falls back to Latin-1 instead of BOM-less UTF-16 and preserves BOM UTF-16")
    func decodeTextHandlesLatin1AndUTF16BOM() throws {
        // Even-length Latin-1 HTML (no BOM) must decode as Latin-1, not UTF-16 gibberish.
        let latin1HTML = "<p>Caf\u{00E9} na\u{00EF}ve - test</p>"
        let latin1Data = try #require(latin1HTML.data(using: .isoLatin1))
        #expect(latin1Data.count % 2 == 0)
        #expect(String(data: latin1Data, encoding: .utf8) == nil)
        #expect(BookThemeCSSGenerator.decodeText(latin1Data) == "<p>Café naïve - test</p>")

        // UTF-8 with BOM strips the BOM and decodes cleanly.
        let utf8BOM = Data([0xEF, 0xBB, 0xBF]) + Data("<p>Café</p>".utf8)
        #expect(BookThemeCSSGenerator.decodeText(utf8BOM) == "<p>Café</p>")

        // UTF-16BE and UTF-16LE with BOM still decode properly.
        let sample = "<p>日本語とCafé</p>"
        let utf16BE = Data([0xFE, 0xFF]) + (sample.data(using: .utf16BigEndian) ?? Data())
        let utf16LE = Data([0xFF, 0xFE]) + (sample.data(using: .utf16LittleEndian) ?? Data())
        #expect(BookThemeCSSGenerator.decodeText(utf16BE) == sample)
        #expect(BookThemeCSSGenerator.decodeText(utf16LE) == sample)

        // UTF-32LE BOM prefix [0xFF, 0xFE, 0x00, 0x00] must not be misread as UTF-16LE.
        let utf32Prefix = Data([0xFF, 0xFE, 0x00, 0x00, 0x41, 0x00, 0x00, 0x00])
        #expect(BookThemeCSSGenerator.decodeText(utf32Prefix) == String(data: utf32Prefix, encoding: .isoLatin1))
    }
}
