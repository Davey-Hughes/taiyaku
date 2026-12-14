import CoreGraphics
import Foundation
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
}
