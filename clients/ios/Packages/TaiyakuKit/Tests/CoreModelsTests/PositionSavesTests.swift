import Foundation
import Testing
@testable import CoreModels

@Suite("PositionSavesTests")
struct PositionSavesTests {
    @Test func testRandomSaveIDFormatAndUniqueness() {
        var seen: Set<String> = []
        for _ in 0..<100 {
            let id = PositionSaveID.generate()
            #expect(id.count == 22)
            #expect(PositionSaveID.isValid(id))
            #expect(seen.insert(id).inserted)
        }

        #expect(!PositionSaveID.isValid(""))
        #expect(PositionSaveID.isValid(String(repeating: "a", count: 64)))
        #expect(!PositionSaveID.isValid(String(repeating: "a", count: 65)))
        #expect(!PositionSaveID.isValid("abc+def"))
        #expect(!PositionSaveID.isValid("abc/def"))
        #expect(!PositionSaveID.isValid("abc=def"))
        #expect(!PositionSaveID.isValid("abc def"))
        #expect(!PositionSaveID.isValid("あいう"))
        #expect(PositionSaveID.isValid("AZaz09_-"))
    }

    @Test func testBuildKnewEvictsOldestUnconfirmedOwnFirst() {
        var confirmed: [String: String] = [:]
        for index in 0..<60 {
            let key = String(format: "ed-%02d", index)
            confirmed[key] = "c-\(index)"
        }
        var unconfirmed: [UnconfirmedOwnSave] = []
        for seq in Int64(1)...Int64(10) {
            unconfirmed.append(
                UnconfirmedOwnSave(edition: "ed-00", saveID: "u-\(seq)", seq: seq)
            )
        }
        // Duplicate of a confirmed id and an excluded id must not consume cap slots.
        unconfirmed.append(UnconfirmedOwnSave(edition: "ed-00", saveID: "c-0", seq: 11))
        unconfirmed.append(UnconfirmedOwnSave(edition: "ed-00", saveID: "exclude-me", seq: 12))

        let knew = PositionSaveCheck.buildKnew(
            confirmed: confirmed,
            unconfirmed: unconfirmed,
            excluding: "exclude-me"
        )

        let totalIDs = knew.values.reduce(0) { $0 + $1.count }
        #expect(totalIDs == PositionSaveCheck.maxKnewIDs)
        for index in 0..<60 {
            let key = String(format: "ed-%02d", index)
            #expect(knew[key]?.contains("c-\(index)") == true)
        }

        let ed00 = knew["ed-00"] ?? []
        #expect(ed00 == ["c-0", "u-7", "u-8", "u-9", "u-10"])
        #expect(!ed00.contains("exclude-me"))
        #expect(!ed00.contains("u-1"))
        #expect(!ed00.contains("u-6"))
    }

    @Test func testPersistedEditionLayoutAnchorRoundTrip() throws {
        // Multi-member comic with a repeated member digest (`nth = 1`) and a joined spread
        // in both RTL and LTR reading orders.
        for isRTL in [true, false] {
            let original = PersistedEditionLayout(
                isRTL: isRTL,
                members: [
                    PersistedEditionMember(sha256: "dup", pages: 4),
                    PersistedEditionMember(sha256: "dup", pages: 5),
                    PersistedEditionMember(sha256: "ch3", pages: 6),
                ],
                spreads: [6], // page 2 of the second `dup` member
                isBook: false
            )

            // Non-spread page in second `dup` member (global page 5, local page 1).
            let slotPlain = try #require(original.slotIndex(forPage: 5, isCompleted: false))
            #expect(slotPlain == 5)
            let anchorPlain = try #require(original.memberPage(forSlot: slotPlain))
            #expect(anchorPlain == MemberPageAnchor(sha256: "dup", nth: 1, page: 1, half: nil))
            #expect(original.slotIndex(forAnchor: anchorPlain) == slotPlain)

            // Spread page in second `dup` member (global page 6 -> slots 6 and 7).
            let firstSpreadSlot = try #require(original.slotIndex(forPage: 6, isCompleted: false))
            #expect(firstSpreadSlot == 6)
            let firstHalfAnchor = try #require(original.memberPage(forSlot: firstSpreadSlot))
            let secondHalfAnchor = try #require(original.memberPage(forSlot: firstSpreadSlot + 1))
            #expect(firstHalfAnchor == MemberPageAnchor(sha256: "dup", nth: 1, page: 2, half: isRTL ? "right" : "left"))
            #expect(secondHalfAnchor == MemberPageAnchor(sha256: "dup", nth: 1, page: 2, half: isRTL ? "left" : "right"))
            #expect(original.slotIndex(forAnchor: firstHalfAnchor) == 6)
            #expect(original.slotIndex(forAnchor: secondHalfAnchor) == 7)

            // Completion lands on the final slot of `ch3`.
            let endSlot = try #require(original.slotIndex(forPage: 0, isCompleted: true))
            let endAnchor = try #require(original.memberPage(forSlot: endSlot))
            #expect(endAnchor == MemberPageAnchor(sha256: "ch3", nth: 0, page: 5, half: nil))

            // Insert a 10-page prelude chapter ahead of the existing members.
            let shifted = PersistedEditionLayout(
                isRTL: isRTL,
                members: [
                    PersistedEditionMember(sha256: "prelude", pages: 10),
                    PersistedEditionMember(sha256: "dup", pages: 4),
                    PersistedEditionMember(sha256: "dup", pages: 5),
                    PersistedEditionMember(sha256: "ch3", pages: 6),
                ],
                spreads: [16],
                isBook: false
            )
            #expect(shifted.slotIndex(forAnchor: anchorPlain) == 15)
            #expect(shifted.slotIndex(forAnchor: firstHalfAnchor) == 16)
            #expect(shifted.slotIndex(forAnchor: secondHalfAnchor) == 17)
            #expect(shifted.slotIndex(forAnchor: endAnchor) == 25)
        }
    }

    @Test func testClearFieldsDefaultToNilAndDecodeFromOlderPayloads() throws {
        let save = PositionSaveRefusalSave(edition: "en", id: "p1", knew: [:])
        #expect(save.knewClear == nil)
        let refusal = PositionSaveRefusalCase(
            answer: [],
            save: save,
            laterOwn: [],
            unconfirmedOwn: [:],
            openReader: false,
            isNewest: true
        )
        #expect(refusal.cleared == nil)
        let meta = PendingProgressSaveMetadata(saveID: "p1", turnKnew: [:])
        #expect(meta.knewClear == nil)

        let legacyOfferJSON = Data(
            """
            {
              "volumeID": "src:work:v1",
              "sourceID": "src",
              "refusedEditionKey": "raw",
              "offeredPosition": {
                "volumeID": "src:work:v1",
                "editionKey": "en",
                "pageIndex": 3,
                "totalPages": 10,
                "isCompleted": false,
                "updatedAt": 0
              },
              "offeredSaveID": "w1",
              "answerPositions": [],
              "seqFloor": 7
            }
            """.utf8
        )
        let decodedOffer = try JSONDecoder().decode(PendingPositionOffer.self, from: legacyOfferJSON)
        #expect(decodedOffer.offeredClearedID == nil)
        #expect(decodedOffer.seqFloor == 7)
    }
}
