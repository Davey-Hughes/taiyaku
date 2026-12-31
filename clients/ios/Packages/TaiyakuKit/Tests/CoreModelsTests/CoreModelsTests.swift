import Foundation
import Testing
@testable import CoreModels

@Test func editionDownloadPolicyDefaultsToPrompt() {
    let prefs = ReaderPreferences.default
    #expect(prefs.multiEditionDownloadPolicy == .prompt)
    #expect(prefs.readingDirection == .rtl)
    #expect(prefs.layoutMode == .single)
    #expect(prefs.instantPageTurns == false)
}

@Test func readerPreferencesInstantPageTurnsRoundTripAndLegacyDecode() throws {
    let custom = ReaderPreferences(
        readingDirection: .ltr,
        layoutMode: .doubleSpread,
        regroupPagesDefault: true,
        multiEditionDownloadPolicy: .allEditions,
        imageCacheLimitMB: 256,
        instantPageTurns: true
    )
    let encoded = try JSONEncoder().encode(custom)
    let decoded = try JSONDecoder().decode(ReaderPreferences.self, from: encoded)
    #expect(decoded == custom)
    #expect(decoded.instantPageTurns == true)

    let legacyJSON = """
    {
        "readingDirection": "ltr",
        "layoutMode": "vertical",
        "regroupPagesDefault": true,
        "multiEditionDownloadPolicy": "defaultOnly",
        "imageCacheLimitMB": 1024
    }
    """
    let legacyDecoded = try JSONDecoder().decode(
        ReaderPreferences.self,
        from: Data(legacyJSON.utf8)
    )
    #expect(legacyDecoded.readingDirection == .ltr)
    #expect(legacyDecoded.layoutMode == .vertical)
    #expect(legacyDecoded.regroupPagesDefault == true)
    #expect(legacyDecoded.multiEditionDownloadPolicy == .defaultOnly)
    #expect(legacyDecoded.imageCacheLimitMB == 1024)
    #expect(legacyDecoded.instantPageTurns == false)
}

@Test func modelsRoundTripCodable() throws {
    let edition = Edition(
        id: "ed1",
        key: "raw",
        label: "Japanese Edition",
        pageCount: 192,
        isDefault: true,
        mediaKind: .comic,
        downloadState: .remote,
        streamMetadata: OPDSStreamMetadata(
            pseStreamTemplate: "https://opds.example.com/pages/{pageNumber}",
            psePageCount: 192,
            pseZeroBased: true,
            readingOrder: [OPDSReadingOrderLink(url: URL(string: "https://opds.example.com/p0.jpg")!, width: 800, height: 1200)],
            manifestURL: URL(string: "https://opds.example.com/manifest.json")!
        )
    )
    let data = try JSONEncoder().encode(edition)
    let decoded = try JSONDecoder().decode(Edition.self, from: data)
    #expect(decoded == edition)
    #expect(decoded.streamMetadata?.hasDirectStream == true)
    #expect(decoded.streamMetadata?.needsManifestFetch == false)

    let manifestOnly = OPDSStreamMetadata(manifestURL: URL(string: "https://opds.example.com/manifest.json")!)
    #expect(manifestOnly.hasDirectStream == false)
    #expect(manifestOnly.needsManifestFetch == true)
}

@Test func aRefreshReadsNeitherLocalImportsNorALiveSource() {
    for kind in SourceKind.allCases {
        for live in [false, true] {
            let source = Source(id: "a", kind: kind, name: "A", browsesLive: live)
            let isRead = switch (kind, live) {
            case (.taiyaku, false), (.opds, false): true
            case (.taiyaku, true), (.opds, true), (.local, _): false
            }
            #expect(source.isReadByRefresh == isRead, "\(kind), live: \(live)")
        }
    }
}

@Test func allCoreModelsRoundTripCodableAndHashable() throws {
    let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
    let source = Source(
        id: "src1",
        kind: .taiyaku,
        name: "Home Server",
        baseURL: URL(string: "https://taiyaku.example.com"),
        authRef: "keychain-src1"
    )
    let progress = ReadingProgress(
        volumeID: "vol1",
        editionKey: "raw",
        pageIndex: 42,
        totalPages: 192,
        isCompleted: false,
        updatedAt: timestamp
    )
    let downloadingEdition = Edition(
        id: "ed2",
        key: "en",
        label: "English",
        pageCount: 190,
        isDefault: false,
        mediaKind: .comic,
        downloadState: .downloading(bytesReceived: 1024, totalBytes: 4096)
    )
    let completedEdition = Edition(
        id: "ed3",
        key: "epub",
        label: "EPUB",
        pageCount: 0,
        isDefault: false,
        mediaKind: .epub,
        downloadState: .completed(localPath: "/tmp/book.epub", byteSize: 2048)
    )
    let failedState = DownloadState.failed(reason: "401 Unauthorized")
    #expect(failedState != .paused)
    #expect(DownloadState.queued != .remote)

    let volume = Volume(
        id: "vol1",
        sourceID: source.id,
        seriesID: "ser1",
        title: "Volume 1",
        volumeNumber: 1,
        coverURL: URL(string: "https://taiyaku.example.com/cover.jpg"),
        mediaKind: .comic,
        editions: [downloadingEdition, completedEdition],
        progress: progress
    )
    let series = Series(
        id: "ser1",
        sourceID: source.id,
        title: "Yotsuba&!",
        coverURL: URL(string: "https://taiyaku.example.com/series.jpg"),
        volumeCount: 15,
        unreadCount: 3,
        updatedAt: timestamp
    )

    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    #expect(try decoder.decode(Source.self, from: encoder.encode(source)) == source)
    #expect(try decoder.decode(Series.self, from: encoder.encode(series)) == series)
    #expect(try decoder.decode(Volume.self, from: encoder.encode(volume)) == volume)
    #expect(try decoder.decode(ReadingProgress.self, from: encoder.encode(progress)) == progress)
    #expect(try decoder.decode(ReaderPreferences.self, from: encoder.encode(ReaderPreferences.default)) == ReaderPreferences.default)

    let set: Set<SourceKind> = [.taiyaku, .opds, .local]
    #expect(set.count == 3)
    let layouts: Set<PageLayoutMode> = [.single, .doubleSpread, .vertical, .compare]
    #expect(layouts.count == 4)
}

@Test func pageLayoutModeCompareCodableRoundTrip() throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    #expect(PageLayoutMode.compare.rawValue == "compare")
    #expect(try decoder.decode(PageLayoutMode.self, from: Data(#""compare""#.utf8)) == .compare)
    #expect(try String(data: encoder.encode(PageLayoutMode.compare), encoding: .utf8) == #""compare""#)

    var prefs = ReaderPreferences.default
    prefs.layoutMode = .compare
    #expect(try decoder.decode(ReaderPreferences.self, from: encoder.encode(prefs)) == prefs)
}

@Test func bookReaderPreferencesDefaultsThemesFontsAndLegacyDecode() throws {
    let defaults = BookReaderPreferences.default
    #expect(defaults.theme == .warmPaper)
    #expect(defaults.fontFamily == .iowanOldStyle)
    #expect(defaults.fontSize == 18.0)
    #expect(defaults.lineSpacing == 1.5)
    #expect(defaults.marginSize == .normal)
    #expect(defaults.textAlignment == .publisher)
    #expect(defaults.pageTransition == .slide)
    #expect(defaults.layoutMode == .paged)
    #expect(defaults.twoColumnOnWideScreens == true)
    #expect(defaults.overridePublisherColors == true)

    // Verify all 8 themes expose valid hex colors and expected dark/light classification.
    #expect(BookTheme.allCases.count == 8)
    for theme in BookTheme.allCases {
        #expect(theme.backgroundHex.hasPrefix("#") && theme.backgroundHex.count == 7)
        #expect(theme.textHex.hasPrefix("#") && theme.textHex.count == 7)
        #expect(theme.mutedTextHex.hasPrefix("#") && theme.mutedTextHex.count == 7)
        #expect(theme.linkHex.hasPrefix("#") && theme.linkHex.count == 7)
        #expect(!theme.displayName.isEmpty)
    }
    #expect(BookTheme.paper.isDark == false)
    #expect(BookTheme.sage.isDark == false)
    #expect(BookTheme.dusk.isDark == true)
    #expect(BookTheme.oledBlack.isDark == true)

    // Verify curated font catalog covers publisher default, serifs, sans, Japanese, and mono.
    #expect(BookFontFamily.allCases.count >= 12)
    #expect(BookFontFamily.publisher.cssFontFamily == nil)
    for font in BookFontFamily.allCases where font != .publisher {
        #expect(!(font.cssFontFamily ?? "").isEmpty)
        #expect(!font.displayName.isEmpty)
    }

    // Clamping keeps font size and line spacing in safe visual bounds.
    let clamped = BookReaderPreferences(
        theme: .oledBlack,
        fontFamily: .charter,
        fontSize: 99,
        lineSpacing: 0.4,
        marginSize: .wide,
        textAlignment: .justified,
        pageTransition: .instant,
        layoutMode: .scroll,
        twoColumnOnWideScreens: false,
        overridePublisherColors: false
    )
    #expect(clamped.fontSize == BookReaderPreferences.fontSizeRange.upperBound)
    #expect(clamped.lineSpacing == BookReaderPreferences.lineSpacingRange.lowerBound)
    #expect(clamped.pageTransition == .instant)

    // Round-trip inside ReaderPreferences.
    var prefs = ReaderPreferences.default
    prefs.bookPreferences = clamped
    let encoded = try JSONEncoder().encode(prefs)
    let decoded = try JSONDecoder().decode(ReaderPreferences.self, from: encoded)
    #expect(decoded.bookPreferences == clamped)

    // Legacy ReaderPreferences JSON without bookPreferences decodes cleanly with defaults.
    let legacyJSON = """
    {
        "readingDirection": "rtl",
        "layoutMode": "single",
        "regroupPagesDefault": false,
        "multiEditionDownloadPolicy": "prompt",
        "imageCacheLimitMB": 512,
        "instantPageTurns": true
    }
    """
    let legacyDecoded = try JSONDecoder().decode(ReaderPreferences.self, from: Data(legacyJSON.utf8))
    #expect(legacyDecoded.bookPreferences == .default)
}

@Test func testOldPreferencesDecodeWithProgressDefaults() throws {
    let stored = """
    {
        "readingDirection": "ltr",
        "layoutMode": "vertical",
        "regroupPagesDefault": true,
        "multiEditionDownloadPolicy": "defaultOnly",
        "imageCacheLimitMB": 1024,
        "instantPageTurns": true,
        "bookPreferences": { "fontSize": 22 }
    }
    """
    let decoded = try JSONDecoder().decode(ReaderPreferences.self, from: Data(stored.utf8))
    #expect(decoded.continueStrip == .progress)
    #expect(decoded.readingProgress)
    #expect(decoded.readingDirection == .ltr)
    #expect(decoded.layoutMode == .vertical)
    #expect(decoded.regroupPagesDefault)
    #expect(decoded.multiEditionDownloadPolicy == .defaultOnly)
    #expect(decoded.imageCacheLimitMB == 1024)
    #expect(decoded.instantPageTurns)
    #expect(decoded.bookPreferences.fontSize == 22)

    for strip in [ContinueStripMode.off, .covers] {
        let custom = ReaderPreferences(continueStrip: strip, readingProgress: false)
        let roundTripped = try JSONDecoder().decode(
            ReaderPreferences.self,
            from: JSONEncoder().encode(custom)
        )
        #expect(roundTripped == custom)
        #expect(roundTripped.continueStrip == strip)
        #expect(!roundTripped.readingProgress)
    }
}

@Test func pageMatchingIsOnUnlessTurnedOff() throws {
    #expect(ReaderPreferences.default.pageMatching)

    let stored = """
    {
        "readingDirection": "rtl",
        "layoutMode": "single",
        "regroupPagesDefault": false,
        "multiEditionDownloadPolicy": "prompt",
        "imageCacheLimitMB": 512,
        "instantPageTurns": true
    }
    """
    let decoded = try JSONDecoder().decode(ReaderPreferences.self, from: Data(stored.utf8))
    #expect(decoded.pageMatching)

    let off = ReaderPreferences(pageMatching: false)
    let roundTripped = try JSONDecoder().decode(ReaderPreferences.self, from: JSONEncoder().encode(off))
    #expect(!roundTripped.pageMatching)
    #expect(roundTripped == off)
}

@Test func readingProgressBookLocatorRoundTripsCodable() throws {
    let locator = BookLocator(chapterIndex: 4, chapterProgress: 0.375, bookProgress: 0.42)
    let progress = ReadingProgress(
        volumeID: "vol-book-1",
        editionKey: "epub",
        pageIndex: 42,
        totalPages: 100,
        isCompleted: false,
        updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
        bookLocator: locator
    )
    let encoded = try JSONEncoder().encode(progress)
    let decoded = try JSONDecoder().decode(ReadingProgress.self, from: encoded)
    #expect(decoded == progress)
    #expect(decoded.bookLocator == locator)
}

@Test func bookLocatorClampsNonFiniteAndOutOfRangeOnInitAndDecode() throws {
    let nanLocator = BookLocator(chapterIndex: -4, chapterProgress: .nan, bookProgress: .infinity)
    #expect(nanLocator.chapterIndex == 0)
    #expect(nanLocator.chapterProgress == 0.0)
    #expect(nanLocator.bookProgress == 0.0)

    let negInfLocator = BookLocator(chapterIndex: 3, chapterProgress: -.infinity, bookProgress: 1.75)
    #expect(negInfLocator.chapterIndex == 3)
    #expect(negInfLocator.chapterProgress == 0.0)
    #expect(negInfLocator.bookProgress == 1.0)

    let decoder = JSONDecoder()
    decoder.nonConformingFloatDecodingStrategy = .convertFromString(
        positiveInfinity: "Infinity",
        negativeInfinity: "-Infinity",
        nan: "NaN"
    )
    let corruptJSON = #"{"chapterIndex":-2,"chapterProgress":"NaN","bookProgress":"Infinity"}"#
    let decoded = try decoder.decode(BookLocator.self, from: Data(corruptJSON.utf8))
    #expect(decoded.chapterIndex == 0)
    #expect(decoded.chapterProgress == 0.0)
    #expect(decoded.bookProgress == 0.0)
    // Must encode cleanly without throwing invalidFloatingPointError.
    _ = try JSONEncoder().encode(decoded)

    let outOfRangeJSON = #"{"chapterIndex":-1,"chapterProgress":2.4,"bookProgress":-0.3}"#
    let clampedDecoded = try JSONDecoder().decode(BookLocator.self, from: Data(outOfRangeJSON.utf8))
    #expect(clampedDecoded == BookLocator(chapterIndex: 0, chapterProgress: 1.0, bookProgress: 0.0))
}

@Test func bookReaderPreferencesClampsNonFiniteValuesOnInitAndDecode() throws {
    let prefs = BookReaderPreferences(fontSize: .nan, lineSpacing: .infinity)
    #expect(prefs.fontSize.isFinite)
    #expect(prefs.lineSpacing.isFinite)
    #expect(prefs.fontSize == 18.0)
    #expect(prefs.lineSpacing == 1.5)

    let prefsNeg = BookReaderPreferences(fontSize: -.infinity, lineSpacing: .nan)
    #expect(prefsNeg.fontSize == 18.0)
    #expect(prefsNeg.lineSpacing == 1.5)

    let decoder = JSONDecoder()
    decoder.nonConformingFloatDecodingStrategy = .convertFromString(
        positiveInfinity: "Infinity",
        negativeInfinity: "-Infinity",
        nan: "NaN"
    )
    let corruptJSON = #"{"fontSize":"NaN","lineSpacing":"-Infinity"}"#
    let decoded = try decoder.decode(BookReaderPreferences.self, from: Data(corruptJSON.utf8))
    #expect(decoded.fontSize == 18.0)
    #expect(decoded.lineSpacing == 1.5)
    _ = try JSONEncoder().encode(decoded)
}

@Test func bookWritingDirectionResolutionMatrix() {
    #expect(BookWritingDirection.auto.resolvesToVertical(isJapanese: true, prefersVertical: true) == true)
    #expect(BookWritingDirection.auto.resolvesToVertical(isJapanese: true, prefersVertical: false) == false)
    #expect(BookWritingDirection.auto.resolvesToVertical(isJapanese: false, prefersVertical: true) == false)
    #expect(BookWritingDirection.vertical.resolvesToVertical(isJapanese: true, prefersVertical: false) == true)
    #expect(BookWritingDirection.vertical.resolvesToVertical(isJapanese: false, prefersVertical: true) == false)
    #expect(BookWritingDirection.horizontal.resolvesToVertical(isJapanese: true, prefersVertical: true) == false)
}

@Test func bookReaderPreferencesVerticalAndFuriganaRoundTripAndLegacyDecode() throws {
    let custom = BookReaderPreferences(writingDirection: .vertical, showFurigana: false)
    let encoded = try JSONEncoder().encode(custom)
    let decoded = try JSONDecoder().decode(BookReaderPreferences.self, from: encoded)
    #expect(decoded == custom)
    #expect(decoded.writingDirection == .vertical)
    #expect(decoded.showFurigana == false)

    let legacyJSON = """
    {"theme":"sepia","fontFamily":"charter","fontSize":20,"lineSpacing":1.6,"marginSize":"wide","textAlignment":"justified","pageTransition":"fade","layoutMode":"paged","twoColumnOnWideScreens":true,"overridePublisherColors":false}
    """
    let legacy = try JSONDecoder().decode(BookReaderPreferences.self, from: Data(legacyJSON.utf8))
    #expect(legacy.writingDirection == .auto)
    #expect(legacy.showFurigana == true)
    #expect(legacy.theme == .sepia)
}

@Test func bookReaderPreferencesReadingLineAndPairedViewMode() throws {
    let legacyJSON = #"{"theme":"sepia","editionViewMode":"interlinear"}"#
    let legacy = try JSONDecoder().decode(BookReaderPreferences.self, from: Data(legacyJSON.utf8))
    #expect(legacy.showsReadingLine)
    #expect(legacy.pairedViewMode == .interlinear)

    let oneEditionJSON = #"{"editionViewMode":"oneEdition"}"#
    let oneEdition = try JSONDecoder().decode(BookReaderPreferences.self, from: Data(oneEditionJSON.utf8))
    #expect(oneEdition.pairedViewMode == .compare)

    #expect(BookReaderPreferences(editionViewMode: .interlinear).pairedViewMode == .interlinear)

    var prefs = BookReaderPreferences()
    #expect(prefs.showsReadingLine)
    #expect(prefs.pairedViewMode == .compare)
    prefs.editionViewMode = .interlinear
    prefs.editionViewMode = .oneEdition
    #expect(prefs.pairedViewMode == .interlinear)
    prefs.pairedViewMode = .oneEdition
    #expect(prefs.pairedViewMode == .interlinear)

    prefs.showsReadingLine = false
    let decoded = try JSONDecoder().decode(BookReaderPreferences.self, from: JSONEncoder().encode(prefs))
    #expect(decoded.pairedViewMode == .interlinear)
    #expect(!decoded.showsReadingLine)
}

@Test func testSeriesDefaultsAndStandaloneBookFields() throws {
    let defaultSeries = Series(id: "s1", sourceID: "src", title: "Yotsuba")
    #expect(defaultSeries.itemKind == .series)
    #expect(defaultSeries.editionCount == 1)
    #expect(defaultSeries.standaloneVolumeID == nil)

    let book = Series(
        id: "src:unfiled:kokoro",
        sourceID: "src",
        title: "Kokoro",
        volumeCount: 1,
        unreadCount: 1,
        itemKind: .book,
        editionCount: 2,
        standaloneVolumeID: "src:work:kokoro"
    )
    let encoded = try JSONEncoder().encode(book)
    let decoded = try JSONDecoder().decode(Series.self, from: encoded)
    #expect(decoded == book)
    #expect(decoded.itemKind == .book)
    #expect(decoded.editionCount == 2)
    #expect(decoded.standaloneVolumeID == "src:work:kokoro")
}

@Test func testTaiyakuLibraryAndMembershipCodableRoundTrip() throws {
    let lib = TaiyakuLibrary(
        id: "src:library:4",
        sourceID: "src",
        remoteID: 4,
        name: "Manga",
        scanned: true,
        sortOrder: 0
    )
    let sm = TaiyakuLibrarySeriesMembership(
        libraryID: lib.id,
        seriesID: "src:series:7",
        sourceID: "src",
        coverURL: URL(string: "https://example.com/cover.jpg"),
        volumeCount: 3,
        editionCount: 5,
        unreadCount: 2,
        sortOrder: 1
    )
    let vm = TaiyakuLibraryVolumeMembership(
        libraryID: lib.id,
        volumeID: "src:work:yotsuba-1",
        sourceID: "src"
    )
    #expect(try JSONDecoder().decode(TaiyakuLibrary.self, from: JSONEncoder().encode(lib)) == lib)
    #expect(try JSONDecoder().decode(TaiyakuLibrarySeriesMembership.self, from: JSONEncoder().encode(sm)) == sm)
    #expect(try JSONDecoder().decode(TaiyakuLibraryVolumeMembership.self, from: JSONEncoder().encode(vm)) == vm)
}

private struct BookReaderPaletteContract: Decodable {
    struct BookPages: Decodable {
        struct PagePalette: Decodable {
            let background: [Int]
            let ink: [Int]
        }

        let sepia: PagePalette
    }

    let bookPages: BookPages
}

private struct BookJapaneseWritingContract: Decodable {
    struct WritingDirection: Decodable, Equatable {
        let id: String
        let label: String
    }

    struct VerticalResolution: Decodable {
        let direction: String
        let isJapanese: Bool
        let prefersVertical: Bool
        let expected: Bool
    }

    let writingDirections: [WritingDirection]
    let verticalResolution: [VerticalResolution]
}

private func loadCoreModelsContract<T: Decodable>(
    _ name: String,
    as type: T.Type,
    filePath: StaticString = #filePath
) throws -> T {
    var cursor = URL(fileURLWithPath: "\(filePath)").deletingLastPathComponent()
    var foundURL: URL?
    for _ in 0..<12 {
        let candidate = cursor.appendingPathComponent("docs/contracts/\(name).json")
        if FileManager.default.fileExists(atPath: candidate.path) {
            foundURL = candidate
            break
        }
        let parent = cursor.deletingLastPathComponent()
        if parent.path == cursor.path {
            break
        }
        cursor = parent
    }
    let contractURL = try #require(
        foundURL,
        "Missing cross-client contract file docs/contracts/\(name).json"
    )
    let data = try Data(contentsOf: contractURL)
    return try JSONDecoder().decode(T.self, from: data)
}

private func parseHexRGB(_ hex: String) throws -> [Int] {
    let cleaned = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
    try #require(cleaned.count == 6, "Expected 6-digit hex color, got \(hex)")
    let value = try #require(UInt64(cleaned, radix: 16), "Invalid hex color: \(hex)")
    return [
        Int((value >> 16) & 0xFF),
        Int((value >> 8) & 0xFF),
        Int(value & 0xFF),
    ]
}

@Test("Book sepia palette matches docs/contracts/reader-palette.json")
func bookSepiaPaletteMatchesContract() throws {
    let contract = try loadCoreModelsContract("reader-palette", as: BookReaderPaletteContract.self)
    #expect(try parseHexRGB(BookTheme.sepia.backgroundHex) == contract.bookPages.sepia.background)
    #expect(try parseHexRGB(BookTheme.sepia.textHex) == contract.bookPages.sepia.ink)
}

@Test("Writing direction options and resolution match docs/contracts/book-japanese.json")
func writingDirectionOptionsAndResolutionMatchContract() throws {
    let contract = try loadCoreModelsContract("book-japanese", as: BookJapaneseWritingContract.self)
    let actualOptions = BookWritingDirection.allCases.map {
        BookJapaneseWritingContract.WritingDirection(id: $0.rawValue, label: $0.displayName)
    }
    #expect(actualOptions == contract.writingDirections)

    for vector in contract.verticalResolution {
        let resolved = BookWritingDirection(rawValue: vector.direction)?.resolvesToVertical(
            isJapanese: vector.isJapanese,
            prefersVertical: vector.prefersVertical
        )
        #expect(
            resolved == vector.expected,
            "direction=\(vector.direction) isJapanese=\(vector.isJapanese) prefersVertical=\(vector.prefersVertical)"
        )
    }
}

private struct BookAppearanceContract: Decodable {
    struct Theme: Decodable, Equatable {
        let id: String
        let label: String
        let isDark: Bool
        let background: [Int]
        let ink: [Int]
    }
    struct Font: Decodable, Equatable {
        let id: String
        let label: String
        let category: String
        let cssFontFamily: String?
    }
    struct PageTransition: Decodable, Equatable {
        let id: String
        let label: String
    }
    let themes: [Theme]
    let iosFonts: [Font]
    let pageTransitions: [PageTransition]
}

@Test("Book themes, font options, and page transitions match docs/contracts/book-appearance.json")
func bookThemesAndFontsMatchContract() throws {
    let contract = try loadCoreModelsContract("book-appearance", as: BookAppearanceContract.self)
    let actualThemes = try BookTheme.allCases.map {
        BookAppearanceContract.Theme(
            id: $0.rawValue,
            label: $0.displayName,
            isDark: $0.isDark,
            background: try parseHexRGB($0.backgroundHex),
            ink: try parseHexRGB($0.textHex)
        )
    }
    #expect(actualThemes == contract.themes)

    let actualFonts = BookFontFamily.allCases.map {
        BookAppearanceContract.Font(
            id: $0.rawValue,
            label: $0.displayName,
            category: $0.categoryLabel,
            cssFontFamily: $0.cssFontFamily
        )
    }
    #expect(actualFonts == contract.iosFonts)

    let actualTransitions = BookPageTransition.allCases.map {
        BookAppearanceContract.PageTransition(
            id: $0.rawValue,
            label: $0.displayName
        )
    }
    #expect(actualTransitions == contract.pageTransitions)
}

@Test func testCatalogModelsRoundTripOptionalAuthor() throws {
    let defaultSeries = Series(id: "s-default", sourceID: "src", title: "Default Series")
    let defaultVolume = Volume(id: "v-default", sourceID: "src", seriesID: "s-default", title: "Default Volume")
    let defaultMembership = TaiyakuLibrarySeriesMembership(
        libraryID: "src:library:1",
        seriesID: "s-default",
        sourceID: "src"
    )
    #expect(defaultSeries.author == nil)
    #expect(defaultVolume.author == nil)
    #expect(defaultMembership.author == nil)

    let series = Series(
        id: "s-author",
        sourceID: "src",
        title: "Swann's Way",
        author: "Marcel Proust"
    )
    let volume = Volume(
        id: "v-author",
        sourceID: "src",
        seriesID: "s-author",
        title: "Volume 1",
        author: "Marcel Proust"
    )
    let membership = TaiyakuLibrarySeriesMembership(
        libraryID: "src:library:1",
        seriesID: "s-author",
        sourceID: "src",
        author: "Marcel Proust"
    )

    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    let decodedSeries = try decoder.decode(Series.self, from: encoder.encode(series))
    let decodedVolume = try decoder.decode(Volume.self, from: encoder.encode(volume))
    let decodedMembership = try decoder.decode(
        TaiyakuLibrarySeriesMembership.self,
        from: encoder.encode(membership)
    )

    #expect(decodedSeries == series)
    #expect(decodedSeries.author == "Marcel Proust")
    #expect(decodedVolume == volume)
    #expect(decodedVolume.author == "Marcel Proust")
    #expect(decodedMembership == membership)
    #expect(decodedMembership.author == "Marcel Proust")
}

@Test func testVolumeReadStatePredicatesAndPendingLibraryMarkCodable() throws {
    let base = Volume(id: "v1", sourceID: "src", seriesID: "s1", title: "Vol 1")
    #expect(base.remoteWorkID == nil)
    #expect(base.serverReadState == nil)
    #expect(base.isFinished == false)
    #expect(base.isInProgress == false)
    #expect(base.canMarkUnread == false)

    var serverUnread = base
    serverUnread.serverReadState = .unread
    #expect(serverUnread.isFinished == false)
    #expect(serverUnread.isInProgress == false)
    #expect(serverUnread.canMarkUnread == false)

    var serverFinished = base
    serverFinished.remoteWorkID = 42
    serverFinished.serverReadState = .finished
    #expect(serverFinished.isFinished == true)
    #expect(serverFinished.isInProgress == false)
    #expect(serverFinished.canMarkUnread == true)

    var serverInProgress = base
    serverInProgress.serverReadState = .inProgress
    #expect(serverInProgress.isFinished == false)
    #expect(serverInProgress.isInProgress == true)
    #expect(serverInProgress.canMarkUnread == true)

    var localInProgressOverServerFinished = serverFinished
    localInProgressOverServerFinished.progress = ReadingProgress(
        volumeID: "v1",
        editionKey: "raw",
        pageIndex: 10,
        totalPages: 100,
        isCompleted: false
    )
    #expect(localInProgressOverServerFinished.isFinished == false)
    #expect(localInProgressOverServerFinished.isInProgress == true)
    #expect(localInProgressOverServerFinished.canMarkUnread == true)

    var localFinishedOverServerUnread = serverUnread
    localFinishedOverServerUnread.progress = ReadingProgress(
        volumeID: "v1",
        editionKey: "raw",
        pageIndex: 99,
        totalPages: 100,
        isCompleted: true
    )
    #expect(localFinishedOverServerUnread.isFinished == true)
    #expect(localFinishedOverServerUnread.isInProgress == false)
    #expect(localFinishedOverServerUnread.canMarkUnread == true)

    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    #expect(try decoder.decode(Volume.self, from: encoder.encode(serverFinished)) == serverFinished)

    let mark = PendingLibraryMark(
        volumeID: "v1",
        sourceID: "src",
        remoteWorkID: 42,
        action: .unread,
        updatedAt: Date(timeIntervalSince1970: 1_700_000_123)
    )
    #expect(try decoder.decode(PendingLibraryMark.self, from: encoder.encode(mark)) == mark)
    #expect(Set(ServerReadState.allCases) == [.unread, .inProgress, .finished])
    #expect(Set(LibraryMarkAction.allCases) == [.read, .unread])
}

@Test func testBookEditionViewModeDefaultsAndLegacyDecode() throws {
    let defaults = BookReaderPreferences.default
    #expect(defaults.editionViewMode == .oneEdition)
    #expect(defaults.hideInterlinearTranslation == false)

    #expect(BookEditionViewMode.allCases == [.oneEdition, .compare, .interlinear])
    #expect(BookEditionViewMode.oneEdition.displayName == "One edition")
    #expect(BookEditionViewMode.compare.displayName == "Compare editions")
    #expect(BookEditionViewMode.interlinear.displayName == "Interlinear")

    let legacyJSON = """
    {"theme":"sepia","fontFamily":"charter","fontSize":20,"lineSpacing":1.6,"marginSize":"wide","textAlignment":"justified","pageTransition":"fade","layoutMode":"paged","twoColumnOnWideScreens":true,"overridePublisherColors":false,"writingDirection":"vertical","showFurigana":false}
    """
    let legacy = try JSONDecoder().decode(BookReaderPreferences.self, from: Data(legacyJSON.utf8))
    #expect(legacy.editionViewMode == .oneEdition)
    #expect(legacy.hideInterlinearTranslation == false)
    #expect(legacy.writingDirection == .vertical)
    #expect(legacy.showFurigana == false)

    let custom = BookReaderPreferences(
        editionViewMode: .compare,
        hideInterlinearTranslation: true
    )
    let encoded = try JSONEncoder().encode(custom)
    let decoded = try JSONDecoder().decode(BookReaderPreferences.self, from: encoded)
    #expect(decoded == custom)
    #expect(decoded.editionViewMode == .compare)
    #expect(decoded.hideInterlinearTranslation == true)

    let interlinear = BookReaderPreferences(editionViewMode: .interlinear)
    let interlinearDecoded = try JSONDecoder().decode(
        BookReaderPreferences.self,
        from: JSONEncoder().encode(interlinear)
    )
    #expect(interlinearDecoded.editionViewMode == .interlinear)
}

@Test func testBookLocatorBlockIndexBackwardCompatibility() throws {
    let legacyJSON = #"{"chapterIndex":2,"chapterProgress":0.25,"bookProgress":0.5}"#
    let legacy = try JSONDecoder().decode(BookLocator.self, from: Data(legacyJSON.utf8))
    #expect(legacy.chapterIndex == 2)
    #expect(legacy.chapterProgress == 0.25)
    #expect(legacy.bookProgress == 0.5)
    #expect(legacy.blockIndex == nil)
    #expect(legacy.charOffsetInBlock == nil)

    let precise = BookLocator(
        chapterIndex: 0,
        chapterProgress: 0,
        bookProgress: 0.4,
        blockIndex: 42,
        charOffsetInBlock: 17
    )
    let encoded = try JSONEncoder().encode(precise)
    let decoded = try JSONDecoder().decode(BookLocator.self, from: encoded)
    #expect(decoded == precise)
    #expect(decoded.blockIndex == 42)
    #expect(decoded.charOffsetInBlock == 17)

    let negative = BookLocator(
        chapterIndex: 0,
        chapterProgress: 0,
        bookProgress: 0.1,
        blockIndex: -5,
        charOffsetInBlock: -3
    )
    #expect(negative.blockIndex == 0)
    #expect(negative.charOffsetInBlock == 0)

    let negativeJSON = #"{"chapterIndex":0,"chapterProgress":0,"bookProgress":0.1,"blockIndex":-9,"charOffsetInBlock":-1}"#
    let negativeDecoded = try JSONDecoder().decode(BookLocator.self, from: Data(negativeJSON.utf8))
    #expect(negativeDecoded.blockIndex == 0)
    #expect(negativeDecoded.charOffsetInBlock == 0)
}

@Test func opdsLibraryIDAndCodableRoundTrip() throws {
    let expectedID = "src-1:opds-lib:0000000COMICS"
    #expect(OPDSLibrary.makeID(sourceID: "src-1", remoteKey: "0000000COMICS") == expectedID)

    let library = OPDSLibrary(
        id: expectedID,
        sourceID: "src-1",
        remoteKey: "0000000COMICS",
        name: "Comics",
        sortOrder: 2
    )
    #expect(library.id == expectedID)
    #expect(library.sourceID == "src-1")
    #expect(library.remoteKey == "0000000COMICS")
    #expect(library.name == "Comics")
    #expect(library.sortOrder == 2)

    let encoded = try JSONEncoder().encode(library)
    let decoded = try JSONDecoder().decode(OPDSLibrary.self, from: encoded)
    #expect(decoded == library)

    let defaulted = OPDSLibrary(sourceID: "src-1", remoteKey: "manga", name: "Manga")
    #expect(defaulted.id == "src-1:opds-lib:manga")
    #expect(defaulted.sortOrder == 0)
}

@Test func seriesAndMembershipOptionalAddedOrderAndFinishedCount() throws {
    let defaultSeries = Series(id: "s1", sourceID: "src", title: "Yotsuba")
    #expect(defaultSeries.addedOrder == nil)
    #expect(defaultSeries.finishedCount == nil)

    let populatedSeries = Series(
        id: "s2",
        sourceID: "src",
        title: "Aria",
        volumeCount: 12,
        unreadCount: 4,
        addedOrder: 105,
        finishedCount: 7
    )
    let decodedSeries = try JSONDecoder().decode(
        Series.self,
        from: try JSONEncoder().encode(populatedSeries)
    )
    #expect(decodedSeries == populatedSeries)
    #expect(decodedSeries.addedOrder == 105)
    #expect(decodedSeries.finishedCount == 7)

    let defaultMembership = TaiyakuLibrarySeriesMembership(
        libraryID: "src:library:1",
        seriesID: "s1",
        sourceID: "src"
    )
    #expect(defaultMembership.addedOrder == nil)
    #expect(defaultMembership.finishedCount == nil)

    let populatedMembership = TaiyakuLibrarySeriesMembership(
        libraryID: "src:library:1",
        seriesID: "s2",
        sourceID: "src",
        volumeCount: 12,
        editionCount: 12,
        unreadCount: 4,
        sortOrder: 3,
        addedOrder: 105,
        finishedCount: 7
    )
    let decodedMembership = try JSONDecoder().decode(
        TaiyakuLibrarySeriesMembership.self,
        from: try JSONEncoder().encode(populatedMembership)
    )
    #expect(decodedMembership == populatedMembership)
    #expect(decodedMembership.addedOrder == 105)
    #expect(decodedMembership.finishedCount == 7)
}

@Test func localLibraryDirectionTargetPropertiesAndCodableRoundTrip() throws {
    let target = DirectionTarget.localLibrary("comics")
    #expect(target.isItemTarget == false)
    #expect(target.isRemote == false)
    #expect(target.isValidRemoteTarget == false)

    let encoded = try JSONEncoder().encode(target)
    let decoded = try JSONDecoder().decode(DirectionTarget.self, from: encoded)
    #expect(decoded == target)
}

@Test func directionContextFourLevelOPDSResolutionMatrix() {
    let singleLibContext = DirectionContext(
        target: .localSeries("s1"),
        libraries: [.localLibrary("comics"), .localSource]
    )

    // Library choice overrides source default and global.
    let libraryWins = singleLibContext.resolve(
        global: .rtl,
        choices: [.localLibrary("comics"): .ltr, .localSource: .rtl]
    )
    #expect(libraryWins.override == nil)
    #expect(libraryWins.inherited == .ltr)
    #expect(libraryWins.effective == .ltr)

    // Unconfigured library falls back to localSource when set, otherwise global.
    let fallsBackToSource = singleLibContext.resolve(
        global: .rtl,
        choices: [.localSource: .ltr]
    )
    #expect(fallsBackToSource.override == nil)
    #expect(fallsBackToSource.inherited == .ltr)
    #expect(fallsBackToSource.effective == .ltr)

    let fallsBackToGlobal = singleLibContext.resolve(
        global: .ltr,
        choices: [:]
    )
    #expect(fallsBackToGlobal.override == nil)
    #expect(fallsBackToGlobal.inherited == .ltr)
    #expect(fallsBackToGlobal.effective == .ltr)

    // Two OPDS libraries: agreement wins; conflict falls back to localSource, or global if unset.
    let multiLibContext = DirectionContext(
        target: .localSeries("s1"),
        libraries: [.localLibrary("comics"), .localLibrary("manga"), .localSource]
    )
    let librariesAgree = multiLibContext.resolve(
        global: .rtl,
        choices: [.localLibrary("comics"): .ltr, .localLibrary("manga"): .ltr, .localSource: .rtl]
    )
    #expect(librariesAgree.inherited == .ltr)

    let conflictFallsBackToSource = multiLibContext.resolve(
        global: .rtl,
        choices: [.localLibrary("comics"): .ltr, .localLibrary("manga"): .rtl, .localSource: .ltr]
    )
    #expect(conflictFallsBackToSource.inherited == .ltr)

    let conflictFallsBackToGlobal = multiLibContext.resolve(
        global: .rtl,
        choices: [.localLibrary("comics"): .ltr, .localLibrary("manga"): .rtl]
    )
    #expect(conflictFallsBackToGlobal.inherited == .rtl)

    // Explicit series override wins over localLibrary and localSource.
    let seriesOverrideWins = singleLibContext.resolve(
        global: .rtl,
        choices: [
            .localSeries("s1"): .rtl,
            .localLibrary("comics"): .ltr,
            .localSource: .ltr,
        ]
    )
    #expect(seriesOverrideWins.override == .rtl)
    #expect(seriesOverrideWins.inherited == .ltr)
    #expect(seriesOverrideWins.effective == .rtl)

    // Existing Taiyaku 3-level agreement/conflict behavior remains unchanged.
    let taiyakuContext = DirectionContext(
        target: .series(42),
        libraries: [.library(1), .library(2)]
    )
    let taiyakuAgreed = taiyakuContext.resolve(
        global: .rtl,
        choices: [.library(1): .ltr, .library(2): .ltr]
    )
    #expect(taiyakuAgreed.inherited == .ltr)
    let taiyakuConflict = taiyakuContext.resolve(
        global: .rtl,
        choices: [.library(1): .ltr, .library(2): .rtl]
    )
    #expect(taiyakuConflict.inherited == .rtl)
}

@Test func librarySortOrderAndStatusFilterRawValuesAndDisplayLabels() throws {
    #expect(LibrarySortOrder.allCases == [
        .default,
        .titleAscending,
        .titleDescending,
        .recentlyUpdated,
        .mostUnread,
    ])
    #expect(LibrarySortOrder.allCases.map(\.rawValue) == [
        "default",
        "titleAscending",
        "titleDescending",
        "recentlyUpdated",
        "mostUnread",
    ])
    for sortOrder in LibrarySortOrder.allCases {
        #expect(sortOrder.id == sortOrder.rawValue)
        #expect(!sortOrder.displayName.isEmpty)
        let decoded = try JSONDecoder().decode(
            LibrarySortOrder.self,
            from: try JSONEncoder().encode(sortOrder)
        )
        #expect(decoded == sortOrder)
    }
    #expect(LibrarySortOrder.titleAscending.displayName == "Title (A–Z)")
    #expect(LibrarySortOrder.titleDescending.displayName == "Title (Z–A)")
    #expect(LibrarySortOrder.recentlyUpdated.displayName == "Recently Added / Updated")
    #expect(LibrarySortOrder.mostUnread.displayName == "Most Unread")

    #expect(LibraryStatusFilter.allCases == [
        .all,
        .unread,
        .inProgress,
        .downloaded,
    ])
    #expect(LibraryStatusFilter.allCases.map(\.rawValue) == [
        "all",
        "unread",
        "inProgress",
        "downloaded",
    ])
    for filter in LibraryStatusFilter.allCases {
        #expect(filter.id == filter.rawValue)
        #expect(!filter.displayName.isEmpty)
        let decoded = try JSONDecoder().decode(
            LibraryStatusFilter.self,
            from: try JSONEncoder().encode(filter)
        )
        #expect(decoded == filter)
    }
    #expect(LibraryStatusFilter.all.displayName == "All")
    #expect(LibraryStatusFilter.unread.displayName == "Unread")
    #expect(LibraryStatusFilter.inProgress.displayName == "In Progress")
    #expect(LibraryStatusFilter.downloaded.displayName == "Downloaded")
}
