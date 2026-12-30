import Testing
@testable import TaiyakuAPI

@Suite(.timeLimit(.minutes(1)))
struct EditionMapperEdgeTests {
    private func edition(pages: Int) -> TaiyakuSidecarEdition {
        TaiyakuSidecarEdition(label: "", members: [TaiyakuMember(path: "a.cbz", sha256: "a", pages: pages)])
    }

    /// "raw" has 10 pages, "en" 20, "empty" none.
    private func detail(runs: [TaiyakuRunEntry] = []) -> TaiyakuWorkDetail {
        TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Work", reading: .rtl),
            editions: ["raw": edition(pages: 10), "en": edition(pages: 20), "empty": edition(pages: 0)],
            hub: "raw",
            alignments: runs.isEmpty ? [] : [TaiyakuAlignment(from: "raw", to: "en", runs: runs)]
        )
    }

    @Test func anEditionThatTheWorkDoesNotHaveKeepsThePage() {
        #expect(EditionMapper.correspondence(fromEdition: "raw", pageIndex: 4, toEdition: "fr", detail: detail()) == .unaligned)
        #expect(EditionMapper.targetPage(fromEdition: "raw", pageIndex: 4, toEdition: "fr", detail: detail()) == 4)
        #expect(EditionMapper.targetPage(fromEdition: "raw", pageIndex: -1, toEdition: "fr", detail: detail()) == 0)
    }

    @Test func anEditionWithoutPagesOpensAtItsStart() {
        #expect(EditionMapper.correspondence(fromEdition: "raw", pageIndex: 4, toEdition: "empty", detail: detail()) == .unaligned)
        #expect(EditionMapper.targetPage(fromEdition: "raw", pageIndex: 4, toEdition: "empty", detail: detail()) == 0)
    }

    @Test func aPageOfTheSameEditionStaysWithinIt() {
        func page(_ index: Int) -> EditionPageCorrespondence {
            EditionMapper.correspondence(fromEdition: "raw", pageIndex: index, toEdition: "raw", detail: detail())
        }
        #expect(page(4) == .aligned(pageIndex: 4))
        #expect(page(12) == .aligned(pageIndex: 9))
    }

    @Test(arguments: ["fr", "empty"])
    func aPageInAnEditionOfUnknownLengthKeepsItsNumber(from: String) {
        #expect(EditionMapper.targetPage(fromEdition: from, pageIndex: 7, toEdition: "raw", detail: detail()) == 7)
        #expect(EditionMapper.targetPage(fromEdition: from, pageIndex: 70, toEdition: "raw", detail: detail()) == 9)
    }

    /// Going by the runs that can be read would show pages as unmatched that the others may match.
    @Test(arguments: [
        ("x", "3"), ("", "3"), ("3-x", "3"), ("3-4-5", "3"), ("5-2", "3-6"), ("99", "3"), ("3", "99"), ("3-4", "3-5"),
    ])
    func anAlignmentWithARunThatCannotBeReadIsNotUsed(a: String, b: String) {
        let good = TaiyakuRunEntry(a: "0-1", b: "4-5")
        let whole = detail(runs: [good])
        #expect(EditionMapper.correspondence(fromEdition: "raw", pageIndex: 1, toEdition: "en", detail: whole) == .aligned(pageIndex: 5))
        #expect(EditionMapper.correspondence(fromEdition: "en", pageIndex: 5, toEdition: "raw", detail: whole) == .aligned(pageIndex: 1))

        let damaged = detail(runs: [good, TaiyakuRunEntry(a: a, b: b)])
        #expect(EditionMapper.correspondence(fromEdition: "raw", pageIndex: 1, toEdition: "en", detail: damaged) == .unaligned)
        #expect(EditionMapper.correspondence(fromEdition: "en", pageIndex: 5, toEdition: "raw", detail: damaged) == .unaligned)
        // As far into the other edition as in this one.
        #expect(EditionMapper.targetPage(fromEdition: "raw", pageIndex: 1, toEdition: "en", detail: damaged) == 2)
    }
}
