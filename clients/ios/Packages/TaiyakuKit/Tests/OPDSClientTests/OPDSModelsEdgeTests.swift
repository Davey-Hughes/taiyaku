import Foundation
import Testing
@testable import OPDSClient

@Suite(.timeLimit(.minutes(1)))
struct OPDSModelsEdgeTests {
    private func link(_ rel: String, pageCount: Int? = nil) -> OPDSLink {
        OPDSLink(href: URL(string: "https://server.example/\(rel.split(separator: "/").last!)")!, rels: [rel], pageCount: pageCount)
    }

    @Test func theFullPictureAmongTheLinksGoesBeforeItsThumbnailAsTheCover() {
        let cover = link("cover")
        let thumbnail = link("http://opds-spec.org/image/thumbnail")
        let image = link("http://opds-spec.org/image")
        func shown(_ links: [OPDSLink]) -> URL? { OPDSPublication(id: "b", title: "B", links: links).coverURL }

        #expect(shown([cover, thumbnail, image]) == image.href)
        #expect(shown([cover, thumbnail]) == thumbnail.href)
        #expect(shown([cover]) == cover.href)
        #expect(shown([link("subsection")]) == nil)
    }

    @Test func aBookWithoutANumberOfPagesHasThatOfItsStream() {
        let page = link("page")
        func pages(_ streamCount: Int?) -> Int {
            OPDSPublication(
                id: "b", title: "B", links: [link("pse:stream", pageCount: streamCount)], readingOrder: [page, page]
            ).effectivePageCount
        }
        #expect(pages(48) == 48)
        #expect(pages(0) == 2)
        #expect(pages(nil) == 2)
    }
}
