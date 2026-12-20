import Foundation
import Testing
@testable import TaiyakuAPI

private func contractURL(_ name: String, filePath: StaticString = #filePath) -> URL {
    var url = URL(fileURLWithPath: "\(filePath)")
    for _ in 0..<7 {
        url.deleteLastPathComponent()
    }
    return url
        .appendingPathComponent("docs", isDirectory: true)
        .appendingPathComponent("contracts", isDirectory: true)
        .appendingPathComponent("\(name).json")
}

private struct BookAlignmentLayoutContractFixture: Decodable {
    struct BlockSpanVector: Decodable {
        let from: String
        let to: String
        let block: Int
        let expected: [Int]
    }

    struct CounterpartVector: Decodable {
        let from: String
        let to: String
        let block: Int
        let expected: Int
    }

    struct AlignedRowsVector: Decodable {
        let primary: String
        let companion: String
        let expected: [[Int]]
    }

    struct SentenceMapVector: Decodable {
        let from: String
        let to: String
        let expected: [[Int]]
    }

    struct SentenceSpanVector: Decodable {
        let from: String
        let to: String
        let sentence: Int
        let expected: [Int]
    }

    struct InterlinearGroupVector: Decodable {
        let from: String
        let to: String
        let expected: [[Int]?]
    }

    let book: TaiyakuBookDocument
    let blockSpans: [BlockSpanVector]
    let counterparts: [CounterpartVector]
    let alignedRows: [AlignedRowsVector]
    let sentenceMaps: [SentenceMapVector]
    let sentenceSpans: [SentenceSpanVector]
    let interlinearGroups: [InterlinearGroupVector]
}

private struct BookJapaneseContractFixture: Decodable {
    struct LanguageTagVector: Decodable {
        let tag: String?
        let expected: Bool?
    }

    struct TextSampleVector: Decodable {
        let name: String
        let sample: String
        let expected: Bool
    }

    let languageTags: [LanguageTagVector]
    let textSamples: [TextSampleVector]
}

@Suite("BookAlignmentContractTests")
struct BookAlignmentContractTests {
    @Test func testBookAlignmentLayoutContractVectors() throws {
        let data = try Data(contentsOf: contractURL("book-alignment-layout"))
        let fixture = try JSONDecoder().decode(BookAlignmentLayoutContractFixture.self, from: data)

        #expect(TaiyakuBookEngine.editionOrder(in: fixture.book) == ["ja", "en", "fr"])
        #expect(TaiyakuBookEngine.nextEdition(in: fixture.book, after: "ja") == "en")
        #expect(TaiyakuBookEngine.nextEdition(in: fixture.book, after: "en") == "fr")
        #expect(TaiyakuBookEngine.nextEdition(in: fixture.book, after: "fr") == "ja")

        for vector in fixture.blockSpans {
            let actual = TaiyakuBookEngine.blockSpan(
                in: fixture.book,
                from: vector.from,
                to: vector.to,
                blockIndex: vector.block
            )
            #expect(
                actual == vector.expected[0]..<vector.expected[1],
                "blockSpan \(vector.from)->\(vector.to) block \(vector.block)"
            )
        }

        for vector in fixture.counterparts {
            let actual = TaiyakuBookEngine.counterpart(
                in: fixture.book,
                from: vector.from,
                to: vector.to,
                blockIndex: vector.block
            )
            #expect(
                actual == vector.expected,
                "counterpart \(vector.from)->\(vector.to) block \(vector.block)"
            )
        }

        for vector in fixture.alignedRows {
            let actual = TaiyakuBookEngine.alignedRows(
                in: fixture.book,
                primary: vector.primary,
                companion: vector.companion
            )
            let expected = vector.expected.map { row in
                AlignedBookRow(primary: row[0]..<row[1], companion: row[2]..<row[3])
            }
            #expect(actual == expected, "alignedRows \(vector.primary)/\(vector.companion)")
        }

        for vector in fixture.sentenceMaps {
            let actual = TaiyakuBookEngine.sentenceMap(
                in: fixture.book,
                from: vector.from,
                to: vector.to
            )
            let expected = vector.expected.map { $0[0]..<$0[1] }
            #expect(actual == expected, "sentenceMap \(vector.from)->\(vector.to)")
        }

        for vector in fixture.sentenceSpans {
            let actual = TaiyakuBookEngine.sentenceSpan(
                in: fixture.book,
                from: vector.from,
                to: vector.to,
                sentenceIndex: vector.sentence
            )
            #expect(
                actual == vector.expected[0]..<vector.expected[1],
                "sentenceSpan \(vector.from)->\(vector.to) sentence \(vector.sentence)"
            )
        }

        for vector in fixture.interlinearGroups {
            let map = TaiyakuBookEngine.sentenceMap(
                in: fixture.book,
                from: vector.from,
                to: vector.to
            )
            let actual = map.indices.map { index in
                TaiyakuBookEngine.interlinearTranslationRange(map: map, sentenceIndex: index)
            }
            let expected = vector.expected.map { entry in
                entry.map { $0[0]..<$0[1] }
            }
            #expect(actual == expected, "interlinearGroups \(vector.from)->\(vector.to)")
        }

        let jaBlocks = try #require(fixture.book.editions["ja"]?.blocks)
        #expect(TaiyakuBookEngine.sentenceStarts(in: jaBlocks) == [0, 1, 3, 4, 6, 7, 8, 9, 10, 11])
    }

    @Test func testTOCGroupingAndEntryAt() {
        let blocks = [
            TaiyakuBookBlock(text: "Prologue line", heading: false),
            TaiyakuBookBlock(text: "Chapter 1", heading: true),
            TaiyakuBookBlock(text: "The Storm", heading: true),
            TaiyakuBookBlock(text: "Rain fell.", heading: false),
            TaiyakuBookBlock(text: "Wind howled.", heading: false),
            TaiyakuBookBlock(text: "Chapter 2", heading: true),
            TaiyakuBookBlock(text: "Quiet morning.", heading: false),
        ]

        let entries = TaiyakuBookEngine.contents(of: blocks)
        #expect(entries.count == 2)
        #expect(entries[0].blockIndex == 1)
        #expect(entries[0].id == 1)
        #expect(entries[0].lines == ["Chapter 1", "The Storm"])
        #expect(entries[0].title == "Chapter 1 The Storm")
        #expect(entries[1].blockIndex == 5)
        #expect(entries[1].id == 5)
        #expect(entries[1].lines == ["Chapter 2"])
        #expect(entries[1].title == "Chapter 2")

        #expect(TaiyakuBookEngine.entryIndex(in: entries, at: 0) == nil)
        #expect(TaiyakuBookEngine.entryIndex(in: entries, at: 1) == 0)
        #expect(TaiyakuBookEngine.entryIndex(in: entries, at: 4) == 0)
        #expect(TaiyakuBookEngine.entryIndex(in: entries, at: 5) == 1)
        #expect(TaiyakuBookEngine.entryIndex(in: entries, at: 99) == 1)
        #expect(TaiyakuBookEngine.entryIndex(in: [], at: 0) == nil)
    }

    @Test func testSearchFoldingUTF16AndCJKMinimumLength() throws {
        #expect(TaiyakuBookEngine.isSearchQueryReady("雨"))
        #expect(TaiyakuBookEngine.isSearchQueryReady(" 漢 "))
        #expect(!TaiyakuBookEngine.isSearchQueryReady("。"))
        #expect(!TaiyakuBookEngine.isSearchQueryReady("a"))
        #expect(!TaiyakuBookEngine.isSearchQueryReady(" a "))
        #expect(!TaiyakuBookEngine.isSearchQueryReady("ß"))
        #expect(!TaiyakuBookEngine.isSearchQueryReady("e\u{0301}"))
        #expect(TaiyakuBookEngine.isSearchQueryReady("ab"))

        let blocks = [
            TaiyakuBookBlock(text: "Prefix ＡＢＣ and Straße and ｶﾞｲﾄﾞ.", heading: false),
            TaiyakuBookBlock(text: "e\u{0301}lan and か゛さ and 𠀋ＡＢＣ", heading: false),
            TaiyakuBookBlock(text: "aaa", heading: false),
        ]

        let abcHits = TaiyakuBookEngine.search(editionKey: "en", blocks: blocks, query: "abc")
        #expect(abcHits.count == 2)
        let firstABC = try #require(abcHits.first)
        #expect(firstABC.blockIndex == 0)
        #expect(firstABC.utf16Start == 7)
        #expect(firstABC.utf16End == 10)
        #expect(sliceUTF16(blocks[0].text, start: firstABC.utf16Start, end: firstABC.utf16End) == "ＡＢＣ")
        #expect(sliceUTF16(firstABC.excerpt, range: firstABC.matchRangeInExcerpt) == "ＡＢＣ")
        // Block 1 contains combining acute, spacing voicing mark, and a surrogate-pair kanji before ＡＢＣ.
        let secondABC = try #require(abcHits.dropFirst().first)
        #expect(secondABC.blockIndex == 1)
        #expect(secondABC.utf16Start == 20)
        #expect(secondABC.utf16End == 23)
        #expect(sliceUTF16(blocks[1].text, start: secondABC.utf16Start, end: secondABC.utf16End) == "ＡＢＣ")
        #expect(sliceUTF16(secondABC.excerpt, range: secondABC.matchRangeInExcerpt) == "ＡＢＣ")

        let ssHits = TaiyakuBookEngine.search(editionKey: "en", blocks: blocks, query: "ss")
        let ssHit = try #require(ssHits.first)
        #expect(ssHits.count == 1)
        #expect(sliceUTF16(blocks[0].text, start: ssHit.utf16Start, end: ssHit.utf16End) == "ß")
        #expect(sliceUTF16(ssHit.excerpt, range: ssHit.matchRangeInExcerpt) == "ß")

        // Exact parity with web/src/bookSearch.ts: NFKC folds half-width ｶﾞ to katakana ガ (not hiragana が),
        // and spacing voicing か゛ folds to hiragana が.
        let gaKataHits = TaiyakuBookEngine.search(editionKey: "en", blocks: blocks, query: "ガ")
        let gaKataHit = try #require(gaKataHits.first)
        #expect(gaKataHits.count == 1)
        #expect(sliceUTF16(blocks[0].text, start: gaKataHit.utf16Start, end: gaKataHit.utf16End) == "ｶﾞ")

        let gaHiraHits = TaiyakuBookEngine.search(editionKey: "en", blocks: blocks, query: "が")
        let gaHiraHit = try #require(gaHiraHits.first)
        #expect(gaHiraHits.count == 1)
        #expect(sliceUTF16(blocks[1].text, start: gaHiraHit.utf16Start, end: gaHiraHit.utf16End) == "か゛")

        let accentHits = TaiyakuBookEngine.search(editionKey: "en", blocks: blocks, query: "élan")
        let accentHit = try #require(accentHits.first)
        #expect(accentHits.count == 1)
        #expect(sliceUTF16(blocks[1].text, start: accentHit.utf16Start, end: accentHit.utf16End) == "e\u{0301}lan")

        let overlapHits = TaiyakuBookEngine.search(editionKey: "en", blocks: blocks, query: "aa")
        #expect(overlapHits.count == 2)
        #expect(overlapHits.first?.utf16Start == 0)
        #expect(overlapHits.dropFirst().first?.utf16Start == 1)

        let cappedHits = TaiyakuBookEngine.search(editionKey: "en", blocks: blocks, query: "a", maxHits: 2)
        #expect(cappedHits.count == 2)
    }

    @Test func testCharacterStartsProgressAndBlockAtRoundTrip() {
        let emptyStarts = TaiyakuBookEngine.characterStarts(of: [])
        #expect(emptyStarts == [0])
        #expect(TaiyakuBookEngine.bookProgress(starts: emptyStarts, blockIndex: 0) == 0)
        #expect(TaiyakuBookEngine.blockIndex(starts: emptyStarts, progress: 0.5) == 0)

        let blocks = [
            TaiyakuBookBlock(text: "𠀋a", heading: false), // 3 UTF-16 units
            TaiyakuBookBlock(text: "bcdef", heading: false), // 5 UTF-16 units
            TaiyakuBookBlock(text: "", heading: false), // 0 UTF-16 units
            TaiyakuBookBlock(text: "gh", heading: false), // 2 UTF-16 units
        ]
        let starts = TaiyakuBookEngine.characterStarts(of: blocks)
        #expect(starts == [0, 3, 8, 8, 10])

        #expect(TaiyakuBookEngine.bookProgress(starts: starts, blockIndex: 0) == 0.0)
        #expect(TaiyakuBookEngine.bookProgress(starts: starts, blockIndex: 1) == 0.3)
        #expect(TaiyakuBookEngine.bookProgress(starts: starts, blockIndex: 2) == 0.8)
        #expect(TaiyakuBookEngine.bookProgress(starts: starts, blockIndex: 4) == 1.0)

        #expect(TaiyakuBookEngine.blockIndex(starts: starts, progress: 0.0) == 0)
        #expect(TaiyakuBookEngine.blockIndex(starts: starts, progress: 0.29) == 0)
        #expect(TaiyakuBookEngine.blockIndex(starts: starts, progress: 0.3) == 1)
        #expect(TaiyakuBookEngine.blockIndex(starts: starts, progress: 0.79) == 1)
        // Empty block 2 shares offset 8 with block 3, so progress 0.8 lands on the last block starting at <= 8.
        #expect(TaiyakuBookEngine.blockIndex(starts: starts, progress: 0.8) == 3)
        #expect(TaiyakuBookEngine.blockIndex(starts: starts, progress: 1.0) == 3)
    }

    @Test func testIsJapaneseLanguageTagAndFallbackHeuristic() throws {
        let data = try Data(contentsOf: contractURL("book-japanese"))
        let fixture = try JSONDecoder().decode(BookJapaneseContractFixture.self, from: data)

        let japaneseBlock = TaiyakuBookBlock(text: "吾輩は猫である。", heading: false)
        let englishBlock = TaiyakuBookBlock(text: "It was the best of times.", heading: false)

        for vector in fixture.languageTags {
            let expected = vector.expected
            if expected == true {
                let edition = TaiyakuBookEdition(
                    label: "t",
                    language: vector.tag,
                    blocks: [englishBlock],
                    documentStarts: [0]
                )
                #expect(TaiyakuBookEngine.isJapanese(edition: edition), "tag \(String(describing: vector.tag))")
            } else if expected == false {
                let edition = TaiyakuBookEdition(
                    label: "t",
                    language: vector.tag,
                    blocks: [japaneseBlock],
                    documentStarts: [0]
                )
                #expect(!TaiyakuBookEngine.isJapanese(edition: edition), "tag \(String(describing: vector.tag))")
            } else {
                let jaEdition = TaiyakuBookEdition(
                    label: "t",
                    language: vector.tag,
                    blocks: [japaneseBlock],
                    documentStarts: [0]
                )
                let enEdition = TaiyakuBookEdition(
                    label: "t",
                    language: vector.tag,
                    blocks: [englishBlock],
                    documentStarts: [0]
                )
                #expect(TaiyakuBookEngine.isJapanese(edition: jaEdition), "ja fallback \(String(describing: vector.tag))")
                #expect(!TaiyakuBookEngine.isJapanese(edition: enEdition), "en fallback \(String(describing: vector.tag))")
            }
        }

        for vector in fixture.textSamples {
            let edition = TaiyakuBookEdition(
                label: "t",
                language: nil,
                blocks: [TaiyakuBookBlock(text: vector.sample, heading: false)],
                documentStarts: [0]
            )
            #expect(TaiyakuBookEngine.isJapanese(edition: edition) == vector.expected, "\(vector.name)")
        }

        // Only the first 50 blocks are inspected when language is absent or "und".
        let fiftyEnglishBlocks = Array(repeating: englishBlock, count: 50)
        let japaneseAfterFifty = fiftyEnglishBlocks + [
            TaiyakuBookBlock(text: String(repeating: "吾輩は猫である。", count: 50), heading: false)
        ]
        let edition = TaiyakuBookEdition(
            label: "t",
            language: "und",
            blocks: japaneseAfterFifty,
            documentStarts: [0]
        )
        #expect(!TaiyakuBookEngine.isJapanese(edition: edition))
    }
}

private func sliceUTF16(_ text: String, start: Int, end: Int) -> String {
    let units = Array(text.utf16)
    return String(decoding: units[start..<end], as: UTF16.self)
}

private func sliceUTF16(_ text: String, range: Range<Int>) -> String {
    sliceUTF16(text, start: range.lowerBound, end: range.upperBound)
}
