import Foundation
import Testing
@testable import CoreModels
@testable import OPDSClient

@Suite(.timeLimit(.minutes(1)))
struct OPDS1ParserEdgeTests {
    private func parse(_ content: String) throws -> OPDSFeed {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:dc="http://purl.org/dc/terms/"
              xmlns:stream="http://vaemendis.net/opds-pse/ns/">
          <title>Catalog</title>
          \(content)
        </feed>
        """
        return try OPDS1Parser().parse(data: Data(xml.utf8), baseURL: URL(string: "https://server.example/opds")!)
    }

    private let file = #"<link rel="http://opds-spec.org/acquisition" type="application/zip" href="/b.cbz"/>"#

    @Test func aLinkOfTheFeedWithoutAnAddressIsCounted() throws {
        #expect(try parse(#"<link rel="next" href="/opds?page=2"/>"#).unreadableItemCount == 0)
        #expect(try parse(#"<link rel="next" href=""/>"#).unreadableItemCount == 1)
        // The feed is whole without its picture.
        #expect(try parse(#"<link rel="http://opds-spec.org/image" href=""/>"#).unreadableItemCount == 0)
    }

    @Test(arguments: [("48", 48), ("unknown", nil), ("0", nil)] as [(String, Int?)])
    func theExtentOfABookIsItsNumberOfPages(extent: String, pages: Int?) throws {
        let feed = try parse("<entry><id>b</id><title>B</title><dc:extent>\(extent)</dc:extent>\(file)</entry>")
        #expect(feed.publications.map(\.pageCount) == [pages])
    }

    /// The feed gives the namespace of page streaming in a form that is not the usual one.
    @Test func thePagesOfAStreamAreCountedWhateverTheirPrefix() throws {
        let feed = try parse("""
        <entry><id>b</id><title>B</title>
          <link rel="http://vaemendis.net/opds-pse/stream" type="image/jpeg" href="/b/{pageNumber}" stream:count="12"/>
        </entry>
        """)
        #expect(feed.publications.map(\.pageCount) == [12])
    }

    @Test func aBookBelongsToTheCollectionThatItsLinkNames() throws {
        func series(_ attributes: String) throws -> [OPDSSeriesInfo?] {
            try parse(#"<entry><id>b</id><title>B</title>\#(file)<link rel="collection" href="/series/1" \#(attributes)/></entry>"#)
                .publications.map(\.series)
        }
        let address = try #require(URL(string: "https://server.example/series/1"))
        #expect(try series(#"title="Dogs""#) == [OPDSSeriesInfo(name: "Dogs", href: address)])
        #expect(try series("") == [nil])
    }

    /// With one ID for both, the second would take the place of the first in the library.
    @Test func booksWithoutAnIDAreToldApart() throws {
        let stream = #"<link rel="http://vaemendis.net/opds-pse/stream" type="image/jpeg" href="/b/{pageNumber}"/>"#
        let content = "<entry><title>A</title>\(stream)</entry><entry><title>B</title>\(stream)</entry>"
        let ids = try parse(content).publications.map(\.id)
        #expect(ids.count == 2)
        #expect(Set(ids).count == 2)
        #expect(try parse(content).publications.map(\.id) == ids)
    }

    @Test func anEntryWithAPictureAloneLeadsNowhere() throws {
        func lists(type: String) throws -> [String] {
            try parse(#"<entry><id>a</id><title>A</title><link type="\#(type)" href="/a"/></entry>"#)
                .navigation.map(\.href.path)
        }
        #expect(try lists(type: "application/atom+xml") == ["/a"])
        #expect(try lists(type: "image/png") == [])
    }
}
