import Foundation
import Testing
@testable import CoreModels
@testable import OPDSClient

@Suite(.timeLimit(.minutes(1)))
struct OPDS2ParserEdgeTests {
    private let address = URL(string: "https://server.example/opds")!

    private func parse(_ json: String) throws -> OPDSFeed {
        try OPDS2Parser().parse(data: Data(json.utf8), baseURL: address)
    }

    private func book(_ metadata: String) throws -> (book: OPDSPublication, feed: OPDSFeed) {
        let feed = try parse(#"""
        {"publications": [{
          "metadata": {"identifier": "b", \#(metadata)},
          "links": [{"rel": "http://opds-spec.org/acquisition", "href": "/b.cbz", "type": "application/vnd.comicbook+zip"}]
        }]}
        """#)
        return (try #require(feed.publications.first), feed)
    }

    private func isInvalidFeed(_ error: any Error) -> Bool {
        if case OPDSError.invalidFeed = error { true } else { false }
    }

    /// Read as an empty feed, the answer of any other service would pass for a catalog without books.
    @Test(arguments: ["{}", #"{"status":"ok"}"#])
    func anAnswerWithNothingOfAFeedIsNoFeed(json: String) {
        #expect { try parse(json) } throws: { isInvalidFeed($0) }
    }

    @Test func aFeedInUTF16IsRefused() throws {
        let json = #"{"metadata":{"title":"Catalog"}}"#
        #expect(try parse(json).title == "Catalog")
        let data = try #require(json.data(using: .utf16LittleEndian))
        #expect { try OPDS2Parser().parse(data: data, baseURL: address) } throws: { isInvalidFeed($0) }
    }

    @Test func aPageInPlaceOfAManifestIsAnInvalidFeed() {
        #expect {
            try OPDS2Parser().parsePublication(data: Data("<html></html>".utf8), baseURL: address)
        } throws: { isInvalidFeed($0) }
    }

    @Test(arguments: ["7", "[7]", "true"])
    func aBookWhoseSeriesCannotBeReadIsKeptAndCounted(series: String) throws {
        let (book, feed) = try book(#""title": "One", "belongsTo": {"series": \#(series)}"#)
        #expect(book.title == "One")
        #expect(book.series == nil)
        #expect(feed.unreadableItemCount == 1)
    }

    @Test(arguments: [
        (#"{"ja": "犬", "en": "Dog", "de": "Hund"}"#, "Dog"),
        (#"{"de": "Hund", "ja": "犬"}"#, "犬"),
        (#"{"en": "", "ja": "犬"}"#, "犬"),
        (#"{"fr": "Chien", "de": "Hund"}"#, "Hund"),
    ])
    func aTitleInSeveralLanguagesIsShownInOne(titles: String, shown: String) throws {
        #expect(try book(#""title": \#(titles)"#).book.title == shown)
    }

    @Test(arguments: [(#""Ann""#, ["Ann"]), (#"{"name": {"en": "Ann"}}"#, ["Ann"]), ("7", []), (#"{"name": ""}"#, [])])
    func anAuthorThatCannotBeReadIsLeftOut(author: String, authors: [String]) throws {
        let (book, _) = try book(#""title": "One", "author": \#(author)"#)
        #expect(book.title == "One")
        #expect(book.authors == authors)
    }
}
