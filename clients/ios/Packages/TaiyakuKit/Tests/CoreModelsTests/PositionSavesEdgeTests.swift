import Foundation
import Testing
@testable import CoreModels

@Suite(.timeLimit(.minutes(1)))
struct PositionSavesEdgeTests {
    @Test(arguments: [
        PositionSaveRefusalAction.ignore,
        .acceptOnScreen(edition: "en", save: "s1"),
        .offer(edition: "en", save: "s1"),
        .resend(dropEditions: ["en", "ja"]),
        .drop,
    ])
    func anActionReadsBackAsItWasWritten(action: PositionSaveRefusalAction) throws {
        let data = try JSONEncoder().encode(action)
        #expect(try JSONDecoder().decode(PositionSaveRefusalAction.self, from: data) == action)
    }

    @Test func anActionOfAnUnknownKindIsRefused() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(PositionSaveRefusalAction.self, from: Data(#"{"kind":"merge"}"#.utf8))
        }
    }

    @Test(arguments: [[1, 9], [9, 1]] as [[Int64]])
    func aSaveSentTwiceCountsByItsLaterTime(times: [Int64]) {
        let twice = times.map { UnconfirmedOwnSave(edition: "en", saveID: "twice", seq: $0) }
        let once = UnconfirmedOwnSave(edition: "en", saveID: "once", seq: 5)
        let knew = PositionSaveCheck.buildKnew(confirmed: [:], unconfirmed: twice + [once], limit: 1)
        #expect(knew == ["en": ["twice"]])
    }

    @Test func theOrderOfSavesOfOneMomentDoesNotChangeWhichAreKept() {
        let saves = (0..<40).map { index in
            UnconfirmedOwnSave(edition: String(format: "e%02d", index / 2), saveID: "s\(index % 2)", seq: 1)
        }
        for limit in 1..<40 {
            var expected: PositionSaveKnewMap = [:]
            for save in saves.suffix(limit) {
                expected[save.edition, default: []].append(save.saveID)
            }
            for order in [saves, saves.reversed()] {
                let kept = PositionSaveCheck.buildKnew(confirmed: [:], unconfirmed: order, limit: limit)
                #expect(kept == expected, "limit \(limit)")
            }
        }
    }

    @Test func onlyABookOfOneFileHasARevision() {
        func revision(_ pages: [Int], spreads: [Int] = [], isBook: Bool = true) -> String? {
            let members = pages.enumerated().map { index, count in
                PersistedEditionMember(sha256: "sha\(index)", pages: count)
            }
            return PersistedEditionLayout(isRTL: false, members: members, spreads: spreads, isBook: isBook).epubRevision
        }
        #expect(revision([12]) == "epub-v1:sha0:12")
        #expect(revision([12], isBook: false) == nil)
        #expect(revision([12, 3]) == nil)
        #expect(revision([0]) == nil)
        #expect(revision([12], spreads: [4]) == nil)
    }

    /// The server's page joining can change between the save and the next look at the volume.
    @Test func aPlaceIsFoundAgainAfterItsPageBecameASpreadOrStoppedBeingOne() {
        let member = PersistedEditionMember(sha256: "a", pages: 10)
        let spread = PersistedEditionLayout(isRTL: true, members: [member], spreads: [2, 5])
        let whole = MemberPageAnchor(sha256: "a", nth: 0, page: 5)
        #expect(spread.slotIndex(forAnchor: whole) == 6)

        let single = PersistedEditionLayout(isRTL: true, members: [member], spreads: [2])
        let half = MemberPageAnchor(sha256: "a", nth: 0, page: 5, half: "left")
        #expect(single.slotIndex(forAnchor: half) == 6)
    }
}
