import Testing
@testable import CoreModels
@testable import ReaderEngine
@testable import TaiyakuAPI

struct TaiyakuBookPolicyTests {
    private static func edition(
        _ key: String,
        label: String? = nil,
        mediaKind: MediaKind = .epub,
        downloadState: DownloadState = .remote
    ) -> Edition {
        Edition(
            id: key,
            key: key,
            label: label ?? key,
            pageCount: 0,
            isDefault: false,
            mediaKind: mediaKind,
            downloadState: downloadState
        )
    }

    private static func bookEdition(
        label: String,
        language: String? = nil,
        direction: String? = nil,
        sampleText: String = "Hello world."
    ) -> TaiyakuBookEdition {
        TaiyakuBookEdition(
            label: label,
            language: language,
            pageProgressionDirection: direction,
            blocks: [TaiyakuBookBlock(text: sampleText, heading: false)],
            documentStarts: [0]
        )
    }

    private static func makeBook(editions: [String: TaiyakuBookEdition]) -> TaiyakuBookDocument {
        TaiyakuBookDocument(
            title: "Sample Book",
            hub: editions.keys.sorted().first,
            editions: editions,
            alignments: []
        )
    }

    @Test func testOfflinePerEditionGatingFallsBackWithoutClobberingPreference() {
        let editions = [
            Self.edition("ja", label: "Japanese", downloadState: .completed(localPath: "/tmp/ja.epub", byteSize: 100)),
            Self.edition("en", label: "English", downloadState: .remote),
            Self.edition("fr", label: "French", downloadState: .queued),
            Self.edition("cbz", label: "Manga", mediaKind: .comic, downloadState: .completed(localPath: "/tmp/m.cbz", byteSize: 50)),
            Self.edition("extra", label: "NotInBook", mediaKind: .epub, downloadState: .completed(localPath: "/tmp/x.epub", byteSize: 50)),
        ]
        let book = Self.makeBook(editions: [
            "ja": Self.bookEdition(label: "Japanese", language: "ja", direction: "rtl", sampleText: "こんにちは。"),
            "en": Self.bookEdition(label: "English", language: "en"),
            "fr": Self.bookEdition(label: "French", language: "fr"),
        ])

        let prefs = BookReaderPreferences(editionViewMode: .compare)
        let eligible = TaiyakuBookPolicy.eligibleEditions(from: editions, in: book)
        let selectableOffline = TaiyakuBookPolicy.selectableEditions(from: editions, in: book, isOffline: true)
        let effectiveOffline = TaiyakuBookPolicy.effectiveViewMode(
            preferred: prefs.editionViewMode,
            selectableEditions: selectableOffline,
            hasBookDocument: true
        )
        let offlineMessage = TaiyakuBookPolicy.unavailableModeMessage(
            isOffline: true,
            eligibleCount: eligible.count,
            selectableCount: selectableOffline.count,
            fallbackReason: nil
        )

        #expect(eligible.map(\.key) == ["ja", "en", "fr"])
        #expect(selectableOffline.map(\.key) == ["ja"])
        #expect(effectiveOffline == .oneEdition)
        #expect(prefs.editionViewMode == .compare)
        #expect(offlineMessage?.localizedCaseInsensitiveContains("download") == true)
        #expect(offlineMessage?.localizedCaseInsensitiveContains("offline") == true)
        #expect(offlineMessage?.localizedCaseInsensitiveContains("compare") == true)

        let selectableOnline = TaiyakuBookPolicy.selectableEditions(from: editions, in: book, isOffline: false)
        #expect(selectableOnline.map(\.key) == ["ja", "en", "fr"])
        #expect(TaiyakuBookPolicy.effectiveViewMode(
            preferred: prefs.editionViewMode,
            selectableEditions: selectableOnline,
            hasBookDocument: true
        ) == .compare)
        #expect(TaiyakuBookPolicy.effectiveViewMode(
            preferred: .interlinear,
            selectableEditions: selectableOnline,
            hasBookDocument: false
        ) == .oneEdition)
        #expect(TaiyakuBookPolicy.unavailableModeMessage(
            isOffline: false,
            eligibleCount: eligible.count,
            selectableCount: selectableOnline.count,
            fallbackReason: nil
        ) == nil)
    }

    @Test func testWideViewportThresholdMatches760pt() {
        #expect(TaiyakuBookPolicy.wideViewportMinWidth == BookThemeCSSGenerator.twoColumnMinWidth)
        #expect(TaiyakuBookPolicy.wideViewportMinWidth == 760.0)
        #expect(TaiyakuBookPolicy.usesSideBySideColumns(mode: .compare, viewportWidth: 760.0) == true)
        #expect(TaiyakuBookPolicy.usesSideBySideColumns(mode: .compare, viewportWidth: 759.9) == false)
        #expect(TaiyakuBookPolicy.usesSideBySideColumns(mode: .compare, viewportWidth: .nan) == false)
        #expect(TaiyakuBookPolicy.usesSideBySideColumns(mode: .interlinear, viewportWidth: 1024.0) == false)
        #expect(TaiyakuBookPolicy.usesSideBySideColumns(mode: .oneEdition, viewportWidth: 1024.0) == false)
    }

    @Test func testVerticalForcedHorizontalInCompareAndInterlinear() {
        let japaneseRTL = Self.bookEdition(
            label: "Japanese",
            language: "ja",
            direction: "rtl",
            sampleText: "これは日本語の文章です。"
        )
        let japaneseLTR = Self.bookEdition(
            label: "Japanese LTR",
            language: "ja",
            direction: "ltr",
            sampleText: "これは日本語の文章です。"
        )
        let english = Self.bookEdition(label: "English", language: "en", direction: "ltr")

        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .oneEdition, writingDirection: .auto, activeEdition: japaneseRTL) == true)
        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .oneEdition, writingDirection: .vertical, activeEdition: japaneseRTL) == true)
        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .oneEdition, writingDirection: .horizontal, activeEdition: japaneseRTL) == false)
        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .oneEdition, writingDirection: .auto, activeEdition: japaneseLTR) == false)
        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .oneEdition, writingDirection: .vertical, activeEdition: japaneseLTR) == true)
        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .oneEdition, writingDirection: .vertical, activeEdition: english) == false)

        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .compare, writingDirection: .auto, activeEdition: japaneseRTL) == false)
        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .compare, writingDirection: .vertical, activeEdition: japaneseRTL) == false)
        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .interlinear, writingDirection: .auto, activeEdition: japaneseRTL) == false)
        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .interlinear, writingDirection: .vertical, activeEdition: japaneseRTL) == false)
    }

    @Test func testVerticalTakesTheClassificationACallerKeeps() {
        let untaggedJapanese = Self.bookEdition(label: "Japanese", direction: "rtl", sampleText: "これは日本語の文章です。")
        let untaggedEnglish = Self.bookEdition(label: "English", direction: "rtl")

        // Without one, an edition with no language tag is classified by its text.
        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .oneEdition, writingDirection: .auto, activeEdition: untaggedJapanese) == true)
        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .oneEdition, writingDirection: .auto, activeEdition: untaggedEnglish) == false)

        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .oneEdition, writingDirection: .auto, activeEdition: untaggedJapanese, knownIsJapanese: false) == false)
        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .oneEdition, writingDirection: .auto, activeEdition: untaggedEnglish, knownIsJapanese: true) == true)
        #expect(TaiyakuBookPolicy.resolvesToVertical(mode: .compare, writingDirection: .vertical, activeEdition: untaggedEnglish, knownIsJapanese: true) == false)
    }

    @Test func testFuriganaToggleTakesTheClassificationsACallerKeeps() {
        let japanese = Self.bookEdition(label: "Japanese", sampleText: "これは日本語の文章です。")
        let english = Self.bookEdition(label: "English")
        func shows(_ mode: BookEditionViewMode, active: Bool?, companion: Bool?) -> Bool {
            TaiyakuBookPolicy.showsFuriganaToggle(
                mode: mode,
                activeEdition: japanese,
                companionEdition: english,
                knownActiveIsJapanese: active,
                knownCompanionIsJapanese: companion
            )
        }

        #expect(shows(.oneEdition, active: nil, companion: nil))
        #expect(!shows(.oneEdition, active: false, companion: true))
        #expect(!shows(.compare, active: false, companion: nil))
        #expect(shows(.compare, active: false, companion: true))
        #expect(shows(.interlinear, active: true, companion: false))
    }

    @Test func testFuriganaToggleVisibleWhenEitherShownEditionIsJapanese() {
        let japanese = Self.bookEdition(label: "Japanese", language: "ja", sampleText: "漢字を読む。")
        let english = Self.bookEdition(label: "English", language: "en")
        let french = Self.bookEdition(label: "French", language: "fr", sampleText: "Bonjour.")

        #expect(TaiyakuBookPolicy.showsFuriganaToggle(mode: .oneEdition, activeEdition: english, companionEdition: japanese) == false)
        #expect(TaiyakuBookPolicy.showsFuriganaToggle(mode: .oneEdition, activeEdition: japanese, companionEdition: nil) == true)
        #expect(TaiyakuBookPolicy.showsFuriganaToggle(mode: .compare, activeEdition: english, companionEdition: japanese) == true)
        #expect(TaiyakuBookPolicy.showsFuriganaToggle(mode: .interlinear, activeEdition: english, companionEdition: japanese) == true)
        #expect(TaiyakuBookPolicy.showsFuriganaToggle(mode: .compare, activeEdition: english, companionEdition: french) == false)
    }

    @Test func testTwoColumnGatingAndReasons() {
        #expect(TaiyakuBookPolicy.allowsTwoColumnOnWideScreens(mode: .oneEdition, layoutMode: .paged) == true)
        #expect(TaiyakuBookPolicy.allowsTwoColumnOnWideScreens(mode: .oneEdition, layoutMode: .scroll) == false)
        #expect(TaiyakuBookPolicy.allowsTwoColumnOnWideScreens(mode: .compare, layoutMode: .paged) == false)
        #expect(TaiyakuBookPolicy.allowsTwoColumnOnWideScreens(mode: .interlinear, layoutMode: .paged) == false)

        #expect(TaiyakuBookPolicy.twoColumnDisabledReason(mode: .oneEdition) == nil)
        #expect(TaiyakuBookPolicy.twoColumnDisabledReason(mode: .compare) == "Not available while comparing editions")
        #expect(TaiyakuBookPolicy.twoColumnDisabledReason(mode: .interlinear) == "Not available in interlinear mode")
    }

    @Test func testResolvedCompanionEditionRespectsPreferenceAndWraps() {
        let editions = [
            Self.edition("ja"),
            Self.edition("en"),
            Self.edition("fr"),
        ]
        #expect(TaiyakuBookPolicy.resolvedCompanionEdition(activeEditionKey: "ja", preferredCompanionKey: "fr", selectableEditions: editions)?.key == "fr")
        #expect(TaiyakuBookPolicy.resolvedCompanionEdition(activeEditionKey: "ja", preferredCompanionKey: "ja", selectableEditions: editions)?.key == "en")
        #expect(TaiyakuBookPolicy.resolvedCompanionEdition(activeEditionKey: "fr", preferredCompanionKey: nil, selectableEditions: editions)?.key == "ja")
        #expect(TaiyakuBookPolicy.resolvedCompanionEdition(activeEditionKey: "ja", preferredCompanionKey: "en", selectableEditions: [Self.edition("ja")]) == nil)
    }

    @Test func testResetPreservesEditionViewModeAndHideInterlinearTranslation() {
        let customized = BookReaderPreferences(
            theme: .oledBlack,
            fontFamily: .sfMono,
            fontSize: 28.0,
            lineSpacing: 2.0,
            marginSize: .extraWide,
            textAlignment: .justified,
            pageTransition: .fade,
            layoutMode: .scroll,
            twoColumnOnWideScreens: false,
            overridePublisherColors: false,
            writingDirection: .vertical,
            showFurigana: false,
            editionViewMode: .interlinear,
            hideInterlinearTranslation: true
        )

        let reset = TaiyakuBookPolicy.preferencesAfterReset(customized)
        #expect(reset.theme == BookReaderPreferences.default.theme)
        #expect(reset.fontFamily == BookReaderPreferences.default.fontFamily)
        #expect(reset.fontSize == BookReaderPreferences.default.fontSize)
        #expect(reset.lineSpacing == BookReaderPreferences.default.lineSpacing)
        #expect(reset.marginSize == BookReaderPreferences.default.marginSize)
        #expect(reset.textAlignment == BookReaderPreferences.default.textAlignment)
        #expect(reset.pageTransition == BookReaderPreferences.default.pageTransition)
        #expect(reset.layoutMode == BookReaderPreferences.default.layoutMode)
        #expect(reset.twoColumnOnWideScreens == BookReaderPreferences.default.twoColumnOnWideScreens)
        #expect(reset.overridePublisherColors == BookReaderPreferences.default.overridePublisherColors)
        #expect(reset.writingDirection == BookReaderPreferences.default.writingDirection)
        #expect(reset.showFurigana == BookReaderPreferences.default.showFurigana)
        #expect(reset.editionViewMode == .interlinear)
        #expect(reset.hideInterlinearTranslation == true)
        #expect(reset.pairedViewMode == .interlinear)
        #expect(reset.showsReadingLine)

        // The view used last has to survive a reset made from a single edition.
        var single = customized
        single.editionViewMode = .oneEdition
        single.showsReadingLine = false
        let resetFromSingle = TaiyakuBookPolicy.preferencesAfterReset(single)
        #expect(resetFromSingle.pairedViewMode == .interlinear)
        #expect(resetFromSingle.showsReadingLine)
    }

    @Test func testPickingACompanionOpensThePairedViewFromOneEdition() {
        let pick = TaiyakuBookPolicy.viewModeAfterPickingCompanion
        #expect(pick(.oneEdition, .interlinear) == .interlinear)
        #expect(pick(.oneEdition, .compare) == .compare)
        #expect(pick(.compare, .interlinear) == .compare)
    }

    @Test func testReadingLineShowsInTheMenuAndOnAnUncoveredPage() {
        for isEnabled in [true, false] {
            for bottomPill in [nil, .highlightMatch, .searchStepper] as [BookBottomPill?] {
                for showsEndOfVolume in [true, false] {
                    func shows(menu: Bool) -> Bool {
                        TaiyakuBookPolicy.showsReadingLine(
                            isEnabled: isEnabled,
                            isMenuOpen: menu,
                            bottomPill: bottomPill,
                            showsEndOfVolume: showsEndOfVolume
                        )
                    }
                    let inputs = "enabled=\(isEnabled) pill=\(String(describing: bottomPill)) banner=\(showsEndOfVolume)"
                    #expect(shows(menu: true), "\(inputs)")
                    // The line stands beside the highlight match mode's pill, and gives way to the stepper.
                    let isUncovered = isEnabled && bottomPill != .searchStepper && !showsEndOfVolume
                    #expect(shows(menu: false) == isUncovered, "\(inputs)")
                }
            }
        }
    }

    @Test func testOnePillStandsAtTheBottom() {
        for inputs in 0..<32 {
            func isOn(_ bit: Int) -> Bool { inputs & (1 << bit) != 0 }
            let (menu, panel, banner, mode, match) = (isOn(0), isOn(1), isOn(2), isOn(3), isOn(4))
            let expected: BookBottomPill? = if menu || panel || banner {
                nil
            } else if mode {
                .highlightMatch
            } else {
                match ? .searchStepper : nil
            }
            let pill = TaiyakuBookPolicy.bottomPill(
                isMenuOpen: menu,
                isPanelOpen: panel,
                showsEndOfVolume: banner,
                isHighlightMatchModeOn: mode,
                hasSearchMatch: match
            )
            #expect(pill == expected, "menu=\(menu) panel=\(panel) banner=\(banner) mode=\(mode) match=\(match)")
        }
    }

    @Test func testASearchOfSpacesIsEmpty() {
        for query in ["", " ", "\u{3000}", " \n "] { #expect(TaiyakuBookPolicy.isSearchEmpty(query)) }
        for query in ["a", " a", "猫"] { #expect(!TaiyakuBookPolicy.isSearchEmpty(query)) }
    }

    @Test func testFallbackReasonMessages() {
        let streaming = TaiyakuBookPolicy.unavailableModeMessage(
            isOffline: false,
            eligibleCount: 2,
            selectableCount: 2,
            fallbackReason: .streamingNotAllowed
        )
        #expect(streaming?.localizedCaseInsensitiveContains("account") == true)
        #expect(streaming?.localizedCaseInsensitiveContains("streaming") == true)

        let unsupported = TaiyakuBookPolicy.unavailableModeMessage(
            isOffline: false,
            eligibleCount: 2,
            selectableCount: 2,
            fallbackReason: .endpointUnsupported
        )
        #expect(unsupported?.localizedCaseInsensitiveContains("server") == true)
        #expect(unsupported?.localizedCaseInsensitiveContains("book alignment") == true)
    }
}
