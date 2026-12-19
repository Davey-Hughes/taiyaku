import Testing
@testable import CoreModels
@testable import ReaderEngine

struct MangaComparePolicyTests {
    private static func edition(
        _ key: String,
        label: String? = nil,
        mediaKind: MediaKind = .comic
    ) -> Edition {
        Edition(
            id: key,
            key: key,
            label: label ?? key,
            pageCount: 100,
            isDefault: false,
            mediaKind: mediaKind
        )
    }

    @Test func minViewportWidthMatchesBookTwoColumnThreshold() {
        #expect(MangaComparePolicy.minViewportWidth == BookThemeCSSGenerator.twoColumnMinWidth)
        #expect(MangaComparePolicy.minViewportWidth == 760.0)
    }

    @Test func isAvailableRequiresAtLeastTwoComicEditions() {
        #expect(MangaComparePolicy.isAvailable(editions: []) == false)
        #expect(MangaComparePolicy.isAvailable(editions: [Self.edition("raw")]) == false)
        #expect(MangaComparePolicy.isAvailable(editions: [
            Self.edition("raw", mediaKind: .comic),
            Self.edition("novel", mediaKind: .epub),
        ]) == false)
        #expect(MangaComparePolicy.isAvailable(editions: [
            Self.edition("raw", mediaKind: .comic),
            Self.edition("en", mediaKind: .comic),
        ]) == true)
    }

    @Test func effectiveLayoutModeGatesCompareByWidthAndComicCount() {
        let twoComics = [Self.edition("raw"), Self.edition("en")]
        let oneComic = [Self.edition("raw"), Self.edition("novel", mediaKind: .epub)]

        #expect(MangaComparePolicy.effectiveLayoutMode(preferred: .compare, editions: twoComics, viewportWidth: 760.0) == .compare)
        #expect(MangaComparePolicy.effectiveLayoutMode(preferred: .compare, editions: twoComics, viewportWidth: 759.9) == .single)
        #expect(MangaComparePolicy.effectiveLayoutMode(preferred: .compare, editions: twoComics, viewportWidth: .nan) == .single)
        #expect(MangaComparePolicy.effectiveLayoutMode(preferred: .compare, editions: oneComic, viewportWidth: 1024.0) == .single)

        for mode in [PageLayoutMode.single, .doubleSpread, .vertical] {
            #expect(MangaComparePolicy.effectiveLayoutMode(preferred: mode, editions: oneComic, viewportWidth: 390.0) == mode)
            #expect(MangaComparePolicy.effectiveLayoutMode(preferred: mode, editions: twoComics, viewportWidth: 1024.0) == mode)
        }
    }

    @Test func resolvedCompanionEditionRespectsPreferenceAndWrapsAcrossComics() {
        let editions = [
            Self.edition("raw", label: "Raw"),
            Self.edition("novel", label: "Novel", mediaKind: .epub),
            Self.edition("en", label: "English"),
            Self.edition("fr", label: "French"),
        ]

        // Valid preferred comic distinct from active.
        #expect(MangaComparePolicy.resolvedCompanionEdition(
            activeEditionKey: "raw",
            preferredCompanionKey: "fr",
            editions: editions
        )?.key == "fr")

        // Fallback wraps to next comic when preference is nil, missing, non-comic, or equal to active.
        #expect(MangaComparePolicy.resolvedCompanionEdition(
            activeEditionKey: "raw",
            preferredCompanionKey: nil,
            editions: editions
        )?.key == "en")
        #expect(MangaComparePolicy.resolvedCompanionEdition(
            activeEditionKey: "fr",
            preferredCompanionKey: "missing",
            editions: editions
        )?.key == "raw")
        #expect(MangaComparePolicy.resolvedCompanionEdition(
            activeEditionKey: "en",
            preferredCompanionKey: "novel",
            editions: editions
        )?.key == "fr")
        #expect(MangaComparePolicy.resolvedCompanionEdition(
            activeEditionKey: "en",
            preferredCompanionKey: "en",
            editions: editions
        )?.key == "fr")

        // Fewer than two comic editions returns nil.
        #expect(MangaComparePolicy.resolvedCompanionEdition(
            activeEditionKey: "raw",
            preferredCompanionKey: "novel",
            editions: [Self.edition("raw"), Self.edition("novel", mediaKind: .epub)]
        ) == nil)
    }

    @Test func sideOrderFollowsReadingDirection() {
        let rtl = MangaComparePolicy.sideOrder(readingDirection: .rtl)
        #expect(rtl.leftIsCompanion == true)
        #expect(rtl.rightIsCompanion == false)

        let ltr = MangaComparePolicy.sideOrder(readingDirection: .ltr)
        #expect(ltr.leftIsCompanion == false)
        #expect(ltr.rightIsCompanion == true)
    }

    @Test func placeholderMessagesMatchExactCopy() {
        #expect(MangaComparePolicy.gapMessage(companionLabel: "Raw") == "Raw has no page here.")
        #expect(
            MangaComparePolicy.unalignedMessage(companionLabel: "Raw", activeLabel: "English")
                == "Raw is not aligned with English."
        )
    }
}
