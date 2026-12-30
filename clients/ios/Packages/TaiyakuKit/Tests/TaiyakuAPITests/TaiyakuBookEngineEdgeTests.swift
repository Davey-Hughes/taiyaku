import Testing
@testable import TaiyakuAPI

@Suite(.timeLimit(.minutes(1)))
struct TaiyakuBookEngineEdgeTests {
    /// Two editions that nothing matches to each other. Each has a block of two sentences and one of one.
    private let unmatched: TaiyakuBookDocument = {
        let edition = TaiyakuBookEdition(
            label: "",
            blocks: [
                TaiyakuBookBlock(text: "One. Two.", heading: false, sentences: [[0, 4], [5, 9]]),
                TaiyakuBookBlock(text: "Three.", heading: false, sentences: [[0, 6]]),
            ],
            documentStarts: [0]
        )
        return TaiyakuBookDocument(title: "Book", hub: nil, editions: ["ja": edition, "en": edition], alignments: [])
    }()

    private func search(_ query: String, in text: String) -> [TaiyakuBookSearchHit] {
        TaiyakuBookEngine.search(
            editionKey: "en", blocks: [TaiyakuBookBlock(text: text, heading: false)], query: query
        )
    }

    /// The part of the text that each hit marks.
    private func matches(_ query: String, in text: String) -> [String] {
        let units = Array(text.utf16)
        return search(query, in: text).map { String(decoding: units[$0.utf16Start..<$0.utf16End], as: UTF16.self) }
    }

    @Test func theEditionsOfABookWithoutAHubComeInTheOrderOfTheirKeys() {
        #expect(TaiyakuBookEngine.editionOrder(in: unmatched) == ["en", "ja"])
    }

    @Test func editionsThatNothingMatchesShareNoRow() {
        #expect(TaiyakuBookEngine.alignedRows(in: unmatched, primary: "ja", companion: "en").isEmpty)
        #expect(TaiyakuBookEngine.alignedRows(in: unmatched, primary: "en", companion: "en") == [
            AlignedBookRow(primary: 0..<1, companion: 0..<1),
            AlignedBookRow(primary: 1..<2, companion: 1..<2),
        ])
    }

    @Test func aSentenceIsItsOwnMatchAndHasNoneInAnUnmatchedEdition() {
        #expect(TaiyakuBookEngine.sentenceMap(in: unmatched, from: "en", to: "en") == [0..<1, 1..<2, 2..<3])
        let elsewhere = TaiyakuBookEngine.sentenceMap(in: unmatched, from: "ja", to: "en")
        #expect(elsewhere.map(\.isEmpty) == [true, true, true])
    }

    @Test(arguments: [
        ("ΟΔΟΣ", "μια οδος", "οδος"),
        ("οδοσ", "μια οδος", "οδος"),
        ("kapi", "Bir kapı", "kapı"),
        ("istanbul", "Eski İstanbul", "İstanbul"),
        ("葛城", "大和葛\u{E0100}城市", "葛\u{E0100}城"),
        ("ぱん", "は゜んや", "は゜ん"),
    ])
    func aWordIsFoundHoweverItsLettersAreWritten(query: String, text: String, match: String) {
        #expect(matches(query, in: text) == [match])
    }

    /// One character of the text stands for the two letters.
    @Test func aMatchInsideALigatureMarksAllOfItOnce() {
        #expect(matches("of", in: "pro\u{FB01}le") == ["o\u{FB01}"])
        #expect(matches("f", in: "o\u{FB00}er") == ["\u{FB00}"])
    }

    /// The excerpt takes 30 units on each side, and the mark stands where it would be cut.
    @Test func anExcerptKeepsACharacterOfSeveralPartsWhole() throws {
        let character = "\u{2000B}\u{3099}"
        let after = try #require(search("needle", in: "needle" + String(repeating: "x", count: 28) + character + "end").first)
        #expect(after.excerpt == "needle" + String(repeating: "x", count: 28))

        let before = try #require(search("needle", in: "start" + character + String(repeating: "x", count: 29) + "needle").first)
        #expect(before.excerpt == String(repeating: "x", count: 29) + "needle")
    }
}
