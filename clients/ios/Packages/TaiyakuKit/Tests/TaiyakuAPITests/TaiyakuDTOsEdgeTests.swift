import Testing
@testable import TaiyakuAPI

@Suite(.timeLimit(.minutes(1)))
struct TaiyakuDTOsEdgeTests {
    private func detail(files: [String], pages: Int) -> TaiyakuWorkDetail {
        let members = files.map { TaiyakuMember(path: $0, sha256: "sha-\($0)", pages: pages) }
        return TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Work", reading: .ltr),
            editions: ["en": TaiyakuSidecarEdition(label: "English", members: members)],
            hub: "en"
        )
    }

    /// The server compares the end by the revision of one file. One made up from several would never match.
    @Test func theEndOfABookOfTwoFilesIsSentWithoutARevision() throws {
        let one = try #require(detail(files: ["a.epub"], pages: 5)
            .progressPayload(editionKey: "en", pageIndex: 0, isCompleted: true))
        #expect(one.slot == 4)
        #expect(one.end == TaiyakuEndObservationDTO(kind: "epub", revision: "epub-v1:sha-a.epub:5"))

        let two = try #require(detail(files: ["a.epub", "b.epub"], pages: 5)
            .progressPayload(editionKey: "en", pageIndex: 0, isCompleted: true))
        #expect(two.slot == 9)
        #expect(two.at == TaiyakuMemberPageDTO(sha256: "sha-b.epub", nth: 0, page: 4))
        #expect(two.end == nil)
    }

    @Test(arguments: [nil, TaiyakuMemberPageDTO(sha256: "gone", nth: 0, page: 2)])
    func aPlaceThatTheServerHasNoPageForIsNotSent(anchor: TaiyakuMemberPageDTO?) {
        func canSend(_ edition: String, pages: Int) -> Bool {
            detail(files: ["a.cbz"], pages: pages)
                .progressPayload(editionKey: edition, pageIndex: 1, isCompleted: false, anchorOverride: anchor) != nil
        }
        #expect(canSend("en", pages: 5))
        #expect(!canSend("fr", pages: 5))
        #expect(!canSend("en", pages: 0))
    }
}
