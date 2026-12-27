import Testing
@testable import TaiyakuAPI

private func block(_ sentences: [[Int]]) -> TaiyakuBookBlock {
    TaiyakuBookBlock(text: "", heading: false, sentences: sentences)
}

private func edition(_ blocks: [TaiyakuBookBlock]) -> TaiyakuBookEdition {
    TaiyakuBookEdition(label: "", blocks: blocks, documentStarts: [0])
}

/// The hub is `ja`. Sentences, counted through each edition:
/// - `ja`: block 0 holds 0 and 1, block 1 none, block 2 holds 2 and 3.
/// - `en`: block 0 holds 0, block 1 none, block 2 holds 1 and 2, blocks 3 and 4 hold 3 and 4.
/// - `fr`: block 0 holds 0, 1 and 2, block 1 holds 3.
///
/// Hub sentence 1 is `en` 1 and 2, and hub sentence 3 has no `en` match.
private func makeBook(
    enSentences: [[Int]] = [[0, 1, 0, 1], [1, 2, 1, 3], [2, 3, 4, 5], [3, 4, 5, 5]],
    enBlock2: [[Int]] = [[0, 4], [5, 11]]
) -> TaiyakuBookDocument {
    TaiyakuBookDocument(
        title: "Places",
        hub: "ja",
        editions: [
            "ja": edition([block([[0, 2], [2, 4]]), block([]), block([[0, 2], [2, 4]])]),
            "en": edition([block([[0, 4]]), block([]), block(enBlock2), block([[0, 5]]), block([[0, 5]])]),
            "fr": edition([block([[0, 3], [4, 9], [10, 16]]), block([[0, 7]])]),
        ],
        alignments: [
            TaiyakuBookAlignment(
                to: "en",
                links: [[0, 1, 0, 3], [1, 2, 3, 3], [2, 2, 3, 4], [2, 3, 4, 5]],
                sentences: enSentences
            ),
            TaiyakuBookAlignment(
                to: "fr",
                links: [[0, 1, 0, 1], [1, 2, 1, 1], [2, 3, 1, 2]],
                sentences: [[0, 1, 0, 1], [1, 2, 1, 2], [2, 3, 3, 4], [3, 4, 3, 4]]
            ),
        ]
    )
}

private func place(
    _ from: String,
    _ to: String,
    _ blockIndex: Int,
    _ utf16Offset: Int,
    in book: TaiyakuBookDocument = makeBook()
) -> [Int] {
    let result = TaiyakuBookEngine.counterpartPlace(
        in: book,
        from: from,
        to: to,
        blockIndex: blockIndex,
        utf16Offset: utf16Offset
    )
    return [result.blockIndex, result.utf16Offset]
}

@Suite("BookCounterpartPlaceTests")
struct BookCounterpartPlaceTests {
    @Test func theSameEditionKeepsThePlace() {
        #expect(place("en", "en", 2, 7) == [2, 7])
    }

    @Test func theSentenceIsTheLastOneStartingAtOrBeforeTheOffset() {
        #expect(place("ja", "fr", 0, 1) == [0, 0])
        #expect(place("ja", "fr", 0, 2) == [0, 4])
        #expect(place("ja", "fr", 0, 3) == [0, 4])
    }

    @Test func theMatchIsTheFirstSentenceOfTheSpanInTheBlockHoldingIt() {
        #expect(place("ja", "en", 0, 2) == [2, 0])
    }

    @Test func twoEditionsBesideTheHubAreMatchedThroughIt() {
        #expect(place("en", "fr", 2, 5) == [0, 4])
        #expect(place("en", "fr", 4, 2) == [1, 0])
    }

    @Test func anotherEditionIsMatchedToTheHub() {
        #expect(place("en", "ja", 2, 5) == [0, 2])
    }

    @Test func anEmptySentencePairHoldsNoPlace() {
        #expect(place("en", "fr", 2, 3, in: makeBook(enBlock2: [[], [5, 11]])) == [0, 0])
    }

    @Test func aMatchedSentenceWithAnEmptyPairStartsItsBlock() {
        #expect(place("ja", "en", 0, 2, in: makeBook(enBlock2: [[], [5, 11]])) == [2, 0])
    }

    @Test func offsetZeroGoesToTheStartOfTheCounterpartBlock() {
        #expect(place("en", "fr", 2, 0) == [0, 0])
    }

    @Test func aBlockWithoutSentencesGoesToTheCounterpartBlock() {
        #expect(place("ja", "en", 1, 3) == [3, 0])
    }

    @Test func aSentenceWithoutAMatchGoesToTheCounterpartBlock() {
        #expect(place("ja", "en", 2, 2) == [4, 0])
    }

    @Test func aBlockOutOfRangeGoesWhereTheCounterpartDoes() {
        #expect(place("ja", "en", 3, 2) == [0, 0])
        #expect(place("ja", "en", -1, 2) == [0, 0])
    }

    @Test func aMatchPastTheEndOfTheEditionGoesToTheCounterpartBlock() {
        let book = makeBook(enSentences: [[1, 2, 5, 6]])
        #expect(place("ja", "en", 0, 2, in: book) == [0, 0])
    }
}
