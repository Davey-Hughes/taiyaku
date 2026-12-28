import CoreModels
import Foundation
import GRDB
import Testing
@testable import Storage

struct AddressedVolumesTests {
    private func book(
        _ address: String, firstAt firstAddress: String? = nil, title: String = "Title", author: String? = nil,
        series: String? = nil, number: Double? = nil, pages: Int? = 10, file: String? = nil
    ) -> MovedVolumes.Book {
        MovedVolumes.Book(
            listing: "src:vol:\(address)", id: "src:vol:\(firstAddress ?? address)", title: title, mediaKind: .comic,
            author: author, seriesTitle: series, number: number, pageCount: pages, file: URL(string: file ?? address)
        )
    }

    /// The addresses of the stored volumes by those at which the crawl found them.
    private func moved(
        from stored: [MovedVolumes.Book], to crawled: [MovedVolumes.Book],
        formerCatalogs: [String] = ["http://a/opds"], catalog: String = "http://b/opds"
    ) -> [String: String] {
        let moved = MovedVolumes(
            crawled: crawled, listedIDs: [:], unlisted: stored, sourceID: "src", catalog: URL(string: catalog),
            formerCatalogs: formerCatalogs.compactMap(URL.init(string:))
        )
        #expect(moved.duplicates.isEmpty)
        return Dictionary(uniqueKeysWithValues: moved.storedIDs.map { listing, id in
            (String(listing.dropFirst("src:vol:".count)), String(id.dropFirst("src:vol:".count)))
        })
    }

    @Test("Two addresses lead to the same when only the server differs, or the path it is under", arguments: [
        ("http://a.local/books/1", "https://b.local:8443/books/1", true),
        ("http://a.local/books/1", "https://a.local/books/1", true),
        ("http://a.local/books/1", "http://a.local:8080/books/1", true),
        ("http://a.local/opds/books/1?lib=2#x", "http://b.local/komga/opds/books/1?lib=2#x", true),
        ("http://a.local/one/opds/books/1", "http://b.local/two/three/opds/books/1", false),
        ("http://a.local/books/1", "http://b.local/books/2", false),
        ("http://a.local/books/1?lib=2", "http://b.local/books/1?lib=3", false),
        ("http://a.local/opds#pub-1", "http://b.local/opds#pub-2", false),
        ("http://a.local/opds#pub-1", "http://b.local/opds#pub-1", true),
        // One part of a path is too little to go by.
        ("http://a.local/1", "http://b.local/books/1", false),
        ("http://a.local/comics/books/1", "http://b.local/novels/books/1", false),
        ("http://a.local", "http://b.local", true),
        ("urn:isbn:1", "urn:isbn:1", false),
        // What has another address on one server is another book.
        ("http://a.local/manga/1", "http://a.local/ja/manga/1", false),
        ("http://a.local/books/ja/manga/1", "HTTP://A.local:80/ja/manga/1", false),
    ])
    func addresses(one: String, other: String, areSame: Bool) {
        for (stored, crawled) in [(one, other), (other, one)] {
            let found = moved(from: [book(stored)], to: [book(crawled)], formerCatalogs: [stored], catalog: crawled)
            #expect(found == (areSame ? [crawled: stored] : [:]))
        }
    }

    @Test("The address of a series can have changed when only its server differs, or the path that is under", arguments: [
        ("http://a.local/series/1", "https://b.local:8443/series/1", true),
        ("http://a.local/opds/series/1?lib=2", "http://a.local/komga/opds/series/1?lib=2", true),
        ("http://a.local/opds?series=1", "http://b.local/opds?series=1", true),
        ("/opds/series/1", "/komga/opds/series/1", true),
        ("http://a.local/series/1", "http://b.local/series/2", false),
        ("http://a.local/opds?series=1", "http://b.local/opds?series=2", false),
        ("http://a.local/one/series/1", "http://b.local/two/series/1", false),
        ("/series/1", "http://b.local/series/1", false),
        ("http://a.local", "http://b.local", false),
        ("series-1", "series-1", false),
        ("urn:isbn:1", "urn:isbn:1", false),
    ])
    func seriesAddresses(one: String, other: String, canHaveMoved: Bool) {
        for (old, new) in [(one, other), (other, one)] {
            let address = SeriesAddress(ofSeries: "src:series:\(new)", sourceID: "src")
            let former = SeriesAddress(ofSeries: "src:series:\(old)", sourceID: "src")
            #expect((address.flatMap { former?.canHaveMoved(to: $0) } ?? false) == canHaveMoved)
        }
    }

    @Test("One address that changed tells how the others did", arguments: [
        ("http://a.local/books/1", "https://b.local:8443/books/1", "http://a.local/series/2", "https://b.local:8443/series/2"),
        ("http://a.local/books/1", "https://b.local/komga/books/1", "http://a.local/series/2", "https://b.local/komga/series/2"),
        ("http://a.local/komga/books/1", "http://b.local/books/1", "http://a.local/komga/series/2", "http://b.local/series/2"),
        ("/books/1", "/komga/books/1", "/series/2", "/komga/series/2"),
        ("/books/1", "/komga/books/1", "/komga/series/2", nil),
        ("http://a.local/opds?book=1", "http://b.local/opds?book=1", "http://a.local?series=2", "http://b.local?series=2"),
        ("http://a.local/komga/books/1", "http://b.local/books/1", "http://a.local/komga2/series/2", nil),
        ("http://a.local/books/1", "http://b.local/books/1", "http://a.local:8080/series/2", nil),
        ("http://a.local/books/1", "http://b.local/books/1", "http://a.locale/series/2", nil),
        ("http://a.local/books/1", "http://b.local/books/2", "http://a.local/series/2", nil),
        ("http://a.local/one/books/1", "http://b.local/two/books/1", "http://a.local/one/series/2", nil),
        ("urn:1", "urn:2", "urn:1/series/2", nil),
    ])
    func addressChange(old: String, new: String, other: String, expected: String?) {
        #expect(AddressChange(from: old[...], to: new[...])?.applied(to: other[...]) == expected)
    }

    @Test("The change of an address with its server tells that of one without", arguments: [
        ("http://a.local/books/1", "http://b.local/komga/books/1", "/komga/series/2"),
        ("http://a.local/books/1", "http://b.local/books/1", nil), ("/books/1", "/komga/books/1", nil),
    ])
    func addressChangeWithoutServer(old: String, new: String, expected: String?) {
        #expect(AddressChange(from: old[...], to: new[...])?.withoutServer?.applied(to: "/series/2") == expected)
    }

    @Test("While lists fail, a series has left its address only if the source moved the same way", arguments: [
        ("http://a.local/series/1", "http://b.local/series/1", "http://a.local/opds", "http://b.local/opds", true),
        // The other server is one that the catalog links to.
        ("http://b.local/series/1", "http://a.local/series/1", "http://c.local/opds", "http://b.local/opds", false),
        ("http://b.local/series/1", "http://b.local/komga/series/1", "http://b.local/opds", "http://b.local/komga/opds", true),
        ("/series/1", "/komga/series/1", "http://a.local/opds", "http://b.local/komga/opds", true),
        ("/komga/series/1", "/series/1", "http://a.local/komga/opds", "http://b.local/opds", true),
        ("/series/1", "/komga/series/1", "http://a.local/opds", "http://b.local/opds", false),
        ("/komga/series/1", "/series/1", "http://a.local/opds", "http://b.local/opds", false),
        ("/series/1", "/komga/series/1", "http://a.local/komga/opds", "http://b.local/komga/opds", false),
    ])
    func seriesLeft(old: String, new: String, formerCatalog: String, catalog: String, isLeft: Bool) throws {
        let former = try #require(SeriesAddress(ofSeries: "src:series:\(old)", sourceID: "src"))
        let address = try #require(SeriesAddress(ofSeries: "src:series:\(new)", sourceID: "src"))
        #expect(former.canHaveMoved(to: address))
        let catalogs = try [catalog, formerCatalog].map { try #require(URL(string: $0)) }
        #expect(former.isLeft(for: address, catalog: catalogs[0], formerCatalogs: [catalogs[1]]) == isLeft)
    }

    @Test("What both entries say has to agree, and to be more than a title")
    func sameBook() {
        func areSame(_ one: MovedVolumes.Book, _ other: MovedVolumes.Book) -> Bool {
            #expect(one.isSameBook(as: other) == other.isSameBook(as: one))
            return one.isSameBook(as: other)
        }
        let address = "http://a.local/books/1"
        let titled = book(address, pages: nil)
        #expect(!areSame(titled, titled))
        #expect(!areSame(titled, book(address, author: "Aoki", series: "Alpha", number: 1)))
        #expect(!areSame(book(address, number: 1, pages: nil), book(address, number: 1, pages: nil)))
        #expect(areSame(book(address), book(address, author: "Aoki", number: 1)))
        #expect(areSame(book(address, author: "Aoki", pages: nil), book(address, author: "Aoki")))
        #expect(areSame(book(address, series: "Alpha", pages: nil), book(address, author: "Aoki", series: "Alpha")))
        // Only one of them says which series the book is in.
        #expect(areSame(book(address, series: "Alpha"), book(address)))
        #expect(!areSame(
            book(address, author: "Aoki", series: "Alpha", pages: nil), book(address, author: "Aoki", pages: nil)
        ))
        let full = book(address, author: "Aoki", series: "Alpha", number: 1)
        #expect(areSame(full, full))
        for other in [
            book(address, title: "Other", author: "Aoki", series: "Alpha", number: 1),
            book(address, author: "Baba", series: "Alpha", number: 1),
            book(address, author: "Aoki", series: "Beta", number: 1),
            book(address, author: "Aoki", series: "Alpha", number: 2),
            book(address, author: "Aoki", series: "Alpha", number: 1, pages: 11),
        ] {
            #expect(!areSame(full, other))
        }
        #expect(!areSame(book(address, title: Volume.untitled), book(address, title: Volume.untitled)))
    }

    @Test("A book and its translation, whose paths end alike, are told apart by how the catalog moved")
    func translations() {
        let below = "/new/opds"
        func find(
            _ stored: [String], _ crawled: [String], from formerCatalog: String = "/opds", to catalog: String = "/opds"
        ) -> [String: String] {
            let found = [false, true].map { isReversed in
                moved(
                    from: (isReversed ? stored.reversed() : stored).map { book("http://a\($0)") },
                    to: (isReversed ? crawled.reversed() : crawled).map { book("http://b\($0)") },
                    formerCatalogs: ["http://a\(formerCatalog)"], catalog: "http://b\(catalog)"
                )
            }
            #expect(found[0] == found[1])
            return Dictionary(uniqueKeysWithValues: found[0].map { (String($0.dropFirst(8)), String($1.dropFirst(8))) })
        }
        let both = ["/b/1", "/ja/b/1"]
        #expect(find(both, both) == ["/b/1": "/b/1", "/ja/b/1": "/ja/b/1"])
        #expect(find(both, ["/new/b/1", "/new/ja/b/1"], to: below) == ["/new/b/1": "/b/1", "/new/ja/b/1": "/ja/b/1"])
        #expect(find(["/new/b/1", "/new/ja/b/1"], both, from: below) == ["/b/1": "/new/b/1", "/ja/b/1": "/new/ja/b/1"])
        // Only one of them is there.
        #expect(find(both, ["/b/1"]) == ["/b/1": "/b/1"])
        #expect(find(both, ["/ja/b/1", "/ja/b/2"]) == ["/ja/b/1": "/ja/b/1"])
        #expect(find(["/b/1"], ["/ja/b/1"]).isEmpty)
        #expect(find(["/ja/b/1"], ["/b/1"]).isEmpty)
        #expect(find(["/b/1"], ["/new/ja/b/1"], to: below).isEmpty)
        #expect(find(["/new/ja/b/1"], ["/b/1"], from: below).isEmpty)
        // The catalog is below the path of one of them, now or before.
        #expect(find(["/b/1"], both, to: "/ja/opds") == ["/b/1": "/b/1"])
        #expect(find(["/b/1"], ["/ja/b/1"], from: "/ja/opds", to: "/ja/opds").isEmpty)
        #expect(find(["/ja/b/1"], both, from: "/ja/opds") == ["/ja/b/1": "/ja/b/1"])
        #expect(find(["/ja/b/1"], ["/b/1"], from: "/ja/opds", to: "/ja/opds").isEmpty)
    }

    @Test("Where a server can have been under two paths, there is no telling the books apart")
    func twoPaths() {
        let crawled = [book("http://b/b/1"), book("http://b/y/b/1")]
        for crawled in [crawled, crawled.reversed()] {
            #expect(moved(from: [book("http://a/x/y/b/1")], to: crawled, formerCatalogs: ["http://a/x/y/opds"]).isEmpty)
        }
        #expect(moved(from: [book("http://a/x/y/b/1")], to: crawled, formerCatalogs: ["http://a/x/opds"]) == [
            "http://b/y/b/1": "http://a/x/y/b/1",
        ])
    }

    @Test("Each server that books were on moved in its own way, and a linked one does not take the source's books")
    func severalServers() {
        #expect(moved(
            from: [book("http://a/b/1"), book("http://c/old/b/2"), book("http://c/old/ja/b/1")],
            to: [book("http://b/b/1"), book("http://b/b/2"), book("http://b/ja/b/1")],
            formerCatalogs: ["http://a/opds", "http://c/old/opds"]
        ) == [
            "http://b/b/1": "http://a/b/1", "http://b/b/2": "http://c/old/b/2",
            "http://b/ja/b/1": "http://c/old/ja/b/1",
        ])
        #expect(moved(
            from: [book("http://c/old/b/2")], to: [book("http://b/b/2")], formerCatalogs: ["http://a/old/opds"]
        ).isEmpty)
        let stored = [book("http://a/b/1"), book("http://a/b/2")]
        let linked = [book("http://m/b/1"), book("http://m/b/2")]
        #expect(moved(from: stored, to: linked + [book("http://b/b/1")]) == ["http://b/b/1": "http://a/b/1"])
        #expect(moved(from: stored, to: linked + [book("http://b/new/b/1")], catalog: "http://b/new/opds") == [
            "http://b/new/b/1": "http://a/b/1",
        ])
        #expect(moved(from: stored, to: linked + [book("http://n/b/1"), book("http://n/b/2")]).isEmpty)
    }

    @Test("An identifier that looks like an address counts as one only on the server that has the file")
    func identifiers() {
        let (old, new) = ("http://a.local/id/1", "http://b.local/id/1")
        #expect(moved(from: [book(old)], to: [book(new)]) == [new: old])
        #expect(moved(from: [book(old, file: "http://c.local/1.cbz")], to: [book(new)]).isEmpty)
        #expect(moved(from: [book(old)], to: [book(new, file: "http://c.local/1.cbz")]).isEmpty)
        #expect(moved(from: [book(old)], to: [book(new, file: "http://b.local:80/1.cbz")]) == [new: old])
    }

    @Test("One stored volume goes to one book only, and of several that are the same book one is left")
    func several() {
        // The two addresses differ in how they are written only.
        #expect(moved(from: [book("http://a/b/1")], to: [book("http://b/b/1"), book("http://b/b/1/")]) == [
            "http://b/b/1": "http://a/b/1",
        ])

        let older = [book("http://older/b/1"), book("http://old/b/1")]
        let new = "src:vol:http://new/b/1"
        let (catalog, former) = (URL(string: "http://new/opds"), ["http://older/opds", "http://old/opds"].compactMap(URL.init(string:)))
        let moved = MovedVolumes(
            crawled: [book("http://new/b/1")], listedIDs: [:], unlisted: older, sourceID: "src", catalog: catalog,
            formerCatalogs: former
        )
        #expect(moved.storedIDs == [new: older[0].id])
        #expect(moved.duplicates == [DuplicateVolume(listedID: older[0].id, otherID: older[1].id)])

        let listed = MovedVolumes(
            crawled: [book("http://new/b/1")], listedIDs: [new: new], unlisted: older, sourceID: "src", catalog: catalog,
            formerCatalogs: former
        )
        #expect(listed.storedIDs.isEmpty)
        #expect(listed.duplicates == older.map { DuplicateVolume(listedID: new, otherID: $0.id) })
    }

    @Test("Two volumes that were on one server are two books, wherever it is now")
    func neverJoined() {
        /// What becomes of `stored` when the catalog lists the book at http://c/b/1, where the library has it as
        /// `listed` or not at all.
        func find(_ stored: [MovedVolumes.Book], listed: String? = nil) -> MovedVolumes {
            let listing = "src:vol:http://c/b/1"
            return MovedVolumes(
                crawled: [book("http://c/b/1")], listedIDs: listed.map { [listing: "src:vol:\($0)"] } ?? [:],
                unlisted: stored, sourceID: "src", catalog: URL(string: "http://c/opds"),
                formerCatalogs: ["http://a/en/opds", "http://b/en/opds"].compactMap(URL.init(string:))
            )
        }
        let translation = book("http://b/en/b/1", firstAt: "http://a/en/b/1")
        #expect(find([translation], listed: "http://c/b/1").duplicates.map(\.otherID) == [translation.id])
        // The other one was found on the first server, on the second, or on this one before.
        for first in ["http://a/b/1", "http://b/b/1"] {
            #expect(find([translation], listed: first).duplicates.isEmpty)
            #expect(find([book("http://b/en/b/1")], listed: first).duplicates.isEmpty)
        }
        #expect(find([book("http://b/en/b/1", firstAt: "http://c/en/b/1")], listed: "http://c/b/1").duplicates.isEmpty)

        // The book itself was not there for a while, and takes its place again.
        let original = book("http://a/b/1")
        for stored in [[translation, original], [original, translation]] {
            let found = find(stored)
            #expect(found.storedIDs == ["src:vol:http://c/b/1": original.id])
            #expect(found.duplicates.isEmpty)
        }
    }

    @Test("Where the links of a catalog have another port than its own, its path counts for them")
    func linksToAnotherPort() {
        let (stored, crawled) = ([book("http://a:8080/old/b/1")], [book("http://b:8080/b/1")])
        let former = ["https://a:25600/old/opds"]
        #expect(moved(from: stored, to: crawled, formerCatalogs: former) == [
            "http://b:8080/b/1": "http://a:8080/old/b/1",
        ])
        #expect(moved(from: crawled, to: stored, formerCatalogs: ["http://b:1/opds"], catalog: "http://a:2/old/opds") == [
            "http://a:8080/old/b/1": "http://b:8080/b/1",
        ])
        #expect(moved(from: stored, to: crawled, formerCatalogs: ["https://other:25600/old/opds"]).isEmpty)
        // The catalog was at that port itself, and under no path there: it is another service.
        #expect(moved(from: stored, to: crawled, formerCatalogs: former + ["http://a:8080/opds"]).isEmpty)
        #expect(moved(
            from: [book("http://a:8080/b/1")], to: [book("http://b/old/b/1")],
            formerCatalogs: former + ["http://a:8080/opds"], catalog: "http://b/old/opds"
        ) == ["http://b/old/b/1": "http://a:8080/b/1"])
    }

    @Test("A service at another port of the host does not go by the path of the source's own")
    func twoServicesOnOneHost() {
        let former = ["http://a:1/ja/opds"]
        let (own, other) = (book("http://a:1/ja/b/1"), book("http://a:2/ja/b/1"))
        for stored in [[own, other], [other, own]] {
            #expect(moved(from: stored, to: [book("http://b:1/b/1")], formerCatalogs: former, catalog: "http://b:1/opds") == [
                "http://b:1/b/1": "http://a:1/ja/b/1",
            ])
        }
        // The path of the source changed after a move, and its books are known by their first address.
        let pathChanged = MovedVolumes(
            crawled: [book("http://b:1/b/1"), book("http://b:1/b/2")], listedIDs: ["src:vol:http://b:1/b/1": "src:vol:http://a:1/b/1"],
            unlisted: [book("http://b:2/b/2")], sourceID: "src", catalog: URL(string: "http://b:1/opds"),
            formerCatalogs: ["http://a:1/opds", "http://b:1/old/opds"].compactMap(URL.init(string:))
        )
        #expect(pathChanged.storedIDs.isEmpty)
        // Once the source's own have moved, their IDs still say where they were.
        let later = MovedVolumes(
            crawled: [book("http://b:1/b/1"), book("http://b:1/b/2")], listedIDs: ["src:vol:http://b:1/b/1": own.id],
            unlisted: [other, book("http://a:2/ja/b/2")], sourceID: "src", catalog: URL(string: "http://b:1/opds"),
            formerCatalogs: former.compactMap(URL.init(string:))
        )
        #expect(later.storedIDs.isEmpty)
        #expect(later.duplicates.isEmpty)
    }

    @Test("A book goes along with a server that is gone, and only to the source's own or to an address that is new")
    func linkedServers() throws {
        /// The stored books by where the crawl found them, and the ones that were there twice. The source was at
        /// http://a:1 and is at http://b:1. A stored book is listed where the crawl finds it too.
        func find(
            _ stored: [String], to crawled: [String], servers: [String] = [], former: [String] = ["http://a:1/opds"],
            isComplete: Bool = true
        ) throws -> [String: Set<String>] {
            let moved = MovedVolumes(
                crawled: crawled.map { book("http://\($0)/b/1") },
                listedIDs: Dictionary(uniqueKeysWithValues: stored.filter(crawled.contains).map {
                    ("src:vol:http://\($0)/b/1", "src:vol:http://\($0)/b/1")
                }),
                unlisted: stored.filter { !crawled.contains($0) }.map { book("http://\($0)/b/1") },
                sourceID: "src", catalog: URL(string: "http://b:1/opds"), formerCatalogs: former.compactMap(URL.init(string:)),
                servers: Set(servers.compactMap { URL(string: "http://\($0)/").flatMap(WebOrigin.init) }), isComplete: isComplete
            )
            func server(_ id: String) -> String { String(id.dropFirst("src:vol:http://".count).dropLast("/b/1".count)) }
            var found = moved.storedIDs.reduce(into: [String: Set<String>]()) { $0[server($1.key), default: []].insert(server($1.value)) }
            for duplicate in moved.duplicates {
                found[server(duplicate.listedID), default: []].insert(server(duplicate.otherID))
            }
            return found
        }
        for isComplete in [false, true] {
            // The source's own moved, or a linked one, to where the library has nothing yet.
            #expect(try find(["a:1"], to: ["b:1", "m:1"], isComplete: isComplete) == ["b:1": ["a:1"]])
            #expect(try find(["a:1", "b:1"], to: ["b:1"], isComplete: isComplete) == ["b:1": ["a:1"]])
            #expect(try find(["m:1"], to: ["n:1"], isComplete: isComplete) == ["n:1": ["m:1"]])
            // Both are in the library already, so they are two servers.
            #expect(try find(["b:1", "m:1"], to: ["b:1"], isComplete: isComplete).isEmpty)
            #expect(try find(["n:1", "m:1"], to: ["n:1"], isComplete: isComplete).isEmpty)
            #expect(try find(["b:1", "m:1"], to: ["m:1"], isComplete: isComplete).isEmpty)
            // The catalog still leads there.
            #expect(try find(["m:1"], to: ["n:1"], servers: ["b:1", "m:1"], isComplete: isComplete).isEmpty)
            #expect(try find(["a:1"], to: ["b:1"], servers: ["b:1", "a:1"], isComplete: isComplete).isEmpty)
            // Of two that can be the book, the source's own is it, and of two others there is no telling.
            #expect(try find(["a:1", "m:1"], to: ["b:1"], isComplete: isComplete) == ["b:1": ["a:1"]])
            #expect(try find(["m:1", "n:1"], to: ["b:1"], isComplete: isComplete).isEmpty)
            // Another service on the host of the source, where it has been under another path.
            #expect(try find(
                ["b:1", "b:2"], to: ["b:1"], former: ["http://b:1/old/opds"], isComplete: isComplete
            ).isEmpty)
            #expect(try find(["a:1", "b:1", "b:2"], to: ["b:2"], isComplete: isComplete).isEmpty)
            // The links have another port than the catalog.
            #expect(try find(["a:2", "b:2"], to: ["b:2"], isComplete: isComplete) == ["b:2": ["a:2"]])
            // The source's own server writes its links with another name. An incomplete crawl can have missed the books.
            let renamed: (String) -> [String: Set<String>] = { isComplete ? ["n:1": [$0]] : [:] }
            for servers in [[], ["b:1"], ["n:1"]] {
                #expect(try find(["b:1"], to: ["n:1"], servers: servers, isComplete: isComplete) == renamed("b:1"))
                #expect(try find(["a:1"], to: ["n:1"], servers: servers, isComplete: isComplete) == renamed("a:1"))
            }
            #expect(try find(["b:1"], to: ["b:2"], servers: ["b:1", "b:2"], isComplete: isComplete) == (isComplete ? ["b:2": ["b:1"]] : [:]))
            // With lists on both hosts it links to another one.
            #expect(try find(["b:1"], to: ["n:1"], servers: ["b:1", "n:1"], isComplete: isComplete).isEmpty)
            #expect(try find(["a:1"], to: ["n:1"], servers: ["b:1", "n:1"], isComplete: isComplete).isEmpty)
            #expect(try find(["a:1"], to: ["n:1"], servers: ["b:2", "n:1"], isComplete: isComplete).isEmpty)
            #expect(try find(["a:1"], to: ["b:2"], servers: ["b:1", "b:2"], isComplete: isComplete) == ["b:2": ["a:1"]])
            #expect(try find(["a:1", "n:1"], to: ["n:1"], isComplete: isComplete).isEmpty)
        }
    }

    @Test("A book goes to no server that has others already, unless those came from where it was")
    func serversWithOtherBooks() {
        // The source's own list lacks the book, and has others.
        #expect(moved(from: [book("http://a/b/1")], to: [book("http://m/b/1"), book("http://b/b/2", title: "Other")]).isEmpty)
        // At another port of the source's host, where it has books itself, is another service.
        #expect(moved(from: [book("http://a/b/1")], to: [book("http://b:2/b/1"), book("http://b/b/2", title: "Other")]).isEmpty)
        // So has the one it was on, which is there still.
        #expect(moved(from: [book("http://m/b/1")], to: [book("http://n/b/1"), book("http://m/b/2", title: "Other")]).isEmpty)
        /// Where the book that was at http://m/b/1 goes, when the catalog has it at http://n/b/1, and has another one
        /// there that was first found at `first`.
        func find(first: String, firstOfTheBook: String? = nil, isThereTwice: Bool = false) -> [String: String] {
            let new = "src:vol:http://n/b/1"
            let moved = MovedVolumes(
                crawled: [book("http://n/b/1"), book("http://n/b/2", title: "Other")],
                listedIDs: ["src:vol:http://n/b/2": "src:vol:\(first)"].merging(isThereTwice ? [new: new] : [:]) { $1 },
                unlisted: [book("http://m/b/1", firstAt: firstOfTheBook)], sourceID: "src",
                catalog: URL(string: "http://b/opds"), formerCatalogs: []
            )
            #expect(moved.duplicates.isEmpty)
            return moved.storedIDs
        }
        #expect(find(first: "http://n/b/2").isEmpty)
        #expect(find(first: "http://m/b/2") == ["src:vol:http://n/b/1": "src:vol:http://m/b/1"])
        // A book that it has there too was on both.
        #expect(find(first: "http://m/b/2", isThereTwice: true).isEmpty)
        // Both came from a third one before.
        #expect(find(first: "http://l/b/2", firstOfTheBook: "http://l/b/1") == ["src:vol:http://n/b/1": "src:vol:http://l/b/1"])
    }

    @Test("A download whose address is only signed anew has not moved")
    func signedAddresses() async throws {
        let database = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: database)
        let downloads = DownloadStore(database: database)
        try catalog.upsertSources([Source(id: "src", kind: .opds, name: "Server")])
        func list(_ urls: [String: String]) throws {
            let volumes = urls.map { id, url in
                Volume(id: id, sourceID: "src", seriesID: "series", title: id, editions: [Edition(
                    id: "\(id):default", key: "default", label: "CBZ", pageCount: 1, isDefault: true,
                    remoteURL: URL(string: url)
                )])
            }
            try catalog.upsertCatalog(
                sourceID: "src", series: [Series(id: "series", sourceID: "src", title: "Series")], volumes: volumes
            )
        }
        try list(["signed": "http://a/1?sig=1", "moved": "http://a/2?sig=1", "other": "http://a/3"])
        for (id, url) in ["signed": "http://a/1?sig=1", "moved": "http://a/2?sig=1", "other": "http://a/3"] {
            try downloads.enqueue(sourceID: "src", volumeID: id, editionKey: "default", remoteURL: URL(string: url))
        }
        try list(["signed": "http://a/1?sig=2", "moved": "http://b/2?sig=2", "other": "http://b/3"])
        let moved = try await downloads.movedRemoteURLs(sourceID: "src", volumeIDs: ["signed", "moved"])
        #expect(moved == ["src:moved:default": URL(string: "http://b/2?sig=2")!])
    }

    @Test("Moving many series queries downloads without a volume once per transaction")
    func moveSeriesQueriesDownloadsOnce() async throws {
        let database = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: database)
        let sourceID = "src"
        try catalog.upsertSources([Source(id: sourceID, kind: .opds, name: "Catalog", baseURL: URL(string: "http://old/opds"))])
        func crawl(_ base: String) -> (series: [Series], volumes: [Volume]) {
            var seriesList: [Series] = []
            var volumeList: [Volume] = []
            for index in 0..<10 {
                let seriesID = "\(sourceID):series:\(base)/series/\(index)"
                let volumeID = "\(sourceID):vol:\(base)/books/\(index)/manifest"
                seriesList.append(Series(id: seriesID, sourceID: sourceID, title: "Series \(index)", volumeCount: 1, itemKind: .series))
                volumeList.append(Volume(
                    id: volumeID, sourceID: sourceID, seriesID: seriesID, title: "Volume 1",
                    editions: [Edition(
                        id: "\(volumeID):default", key: "default", label: "CBZ", pageCount: 10, isDefault: true,
                        volumeID: volumeID, remoteURL: URL(string: "\(base)/files/\(index).cbz")
                    )]
                ))
            }
            return (seriesList, volumeList)
        }
        let first = crawl("http://old")
        try await catalog.addCrawled(series: first.series, volumes: first.volumes, sourceID: sourceID, isComplete: true)
        try catalog.upsertSources([Source(id: sourceID, kind: .opds, name: "Catalog", baseURL: URL(string: "http://new/opds"))])

        let second = crawl("http://new")
        final class Counter: @unchecked Sendable { var downloadQueries = 0 }
        let counter = Counter()
        try await database.dbQueue.write { db in
            db.trace { event in
                if case .statement(let statement) = event, statement.sql.contains("FROM downloads") {
                    counter.downloadQueries += 1
                }
            }
        }
        try await catalog.addCrawled(
            series: second.series, volumes: second.volumes, sourceID: sourceID, isComplete: true,
            formerAddresses: [URL(string: "http://old/opds")!]
        )
        #expect(counter.downloadQueries <= 1)
    }

    /// What a series had in a crawl: its address, and those of its books. All series and all books have one title.
    private typealias Listed = (series: String, books: [String])

    /// Stores a crawl as a refresh does, and returns the IDs of its volumes by those of the crawl, without what all have
    /// in common.
    private func store(
        _ listed: [Listed], leftOut: [String] = [], cutShort: [String] = [], namesAllSeries: Bool = true,
        isPartial: Bool = true, in catalog: CatalogStore
    ) async throws -> [String: String] {
        func entry(_ address: String) -> OPDSSeriesEntry {
            OPDSSeriesEntry(libraryID: "", address: address, title: "Alpha", updated: nil, count: nil)
        }
        let volumes = listed.flatMap { item in
            item.books.map { book in
                Volume(
                    id: "src:vol:\(book)", sourceID: "src", seriesID: "src:series:\(item.series)", title: "One",
                    editions: [Edition(
                        id: "src:vol:\(book):default", key: "default", label: "CBZ", pageCount: 10, isDefault: true,
                        remoteURL: URL(string: book)
                    )]
                )
            }
        }
        let readings = listed.map { item in
            OPDSSeriesReading(
                entry: entry(item.series), volumeIDs: Set(item.books.map { "src:vol:\($0)" }), isWhole: true
            )
        } + cutShort.map { OPDSSeriesReading(entry: entry($0), volumeIDs: [], isWhole: false) }
        let unchanged = Set(leftOut.map(entry))
        let stored = try await catalog.addCrawled(
            series: listed.map { Series(id: "src:series:\($0.series)", sourceID: "src", title: "Alpha") },
            volumes: volumes, sourceID: "src", isComplete: !isPartial,
            partial: isPartial
                ? OPDSPartialCrawl(readings: readings, unchanged: unchanged, namesAllSeries: namesAllSeries) : nil
        )
        try await catalog.storeOPDSReadings(
            readings, unchanged: unchanged, otherVolumeIDs: [], ids: stored.idsByListing, sourceID: "src",
            isFull: !isPartial, at: Date(timeIntervalSince1970: isPartial ? 2_000 : 1_000)
        )
        return Dictionary(uniqueKeysWithValues: stored.idsByListing.map {
            (String($0.dropFirst("src:vol:".count)), String($1.dropFirst("src:vol:".count)))
        })
    }

    private func makeCatalog() throws -> (catalog: CatalogStore, progress: ProgressStore) {
        let database = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: database)
        try catalog.upsertSources([
            Source(id: "src", kind: .opds, name: "Server", baseURL: URL(string: "http://a/opds")),
        ])
        return (catalog, ProgressStore(database: database))
    }

    /// Why a crawl of what changed did not come across a book.
    enum Unseen: CaseIterable, Sendable {
        case seriesLeftOut, listOfTheSeriesFailed, listOfAllSeriesFailed, foundByNoRefresh, bookIsGone, seriesIsGone
        /// The book is gone, and its server has another in a series that was left out.
        case serverIsThere
    }

    @Test("A book keeps its server unless the crawl of what changed shows that it is there no more", arguments: Unseen.allCases)
    func booksThatACrawlLeftOut(unseen: Unseen) async throws {
        let (catalog, _) = try makeCatalog()
        let (book, copy) = ("http://files/b/1", "http://mirror/b/1")
        let other = unseen == .serverIsThere ? "http://files/b/2" : "http://a/b/2"
        _ = try await store(
            [("http://a/series/1", unseen == .foundByNoRefresh ? [] : [book]), ("http://a/series/2", [other])],
            isPartial: false, in: catalog
        )
        if unseen == .foundByNoRefresh {
            let id = "src:vol:\(book)"
            try catalog.upsertCatalog(
                sourceID: "src", series: [Series(id: "src:series:http://a/series/1", sourceID: "src", title: "Alpha")],
                volumes: [Volume(
                    id: id, sourceID: "src", seriesID: "src:series:http://a/series/1", title: "One",
                    editions: [Edition(
                        id: "\(id):default", key: "default", label: "CBZ", pageCount: 10, isDefault: true,
                        remoteURL: URL(string: book)
                    )]
                )],
                pruneMissing: false
            )
        }
        let ids = try await store(
            [("http://a/series/3", [copy])] + ([.bookIsGone, .serverIsThere].contains(unseen) ? [("http://a/series/1", [])] : []),
            leftOut: ["http://a/series/2"] + ([.seriesLeftOut, .foundByNoRefresh].contains(unseen) ? ["http://a/series/1"] : []),
            cutShort: unseen == .listOfTheSeriesFailed ? ["http://a/series/1"] : [],
            namesAllSeries: unseen != .listOfAllSeriesFailed, in: catalog
        )
        let hasMoved = [.bookIsGone, .seriesIsGone].contains(unseen)
        #expect(ids == [copy: hasMoved ? book : copy])
        let stored = try await catalog.opdsVolumeIDs(listedAs: ["src:vol:\(book)"])
        #expect(stored == (hasMoved ? [:] : ["src:vol:\(book)": "src:vol:\(book)"]))
    }

    @Test("A place in a book of a series that was left out stays with it")
    func placeInABookLeftOut() async throws {
        let (catalog, progress) = try makeCatalog()
        let (book, copy) = ("http://files/b/1", "http://mirror/b/1")
        _ = try await store([("http://a/series/1", [book])], isPartial: false, in: catalog)
        try progress.saveProgress(ReadingProgress(
            volumeID: "src:vol:\(book)", editionKey: "default", pageIndex: 7, totalPages: 10, isCompleted: false,
            updatedAt: Date(timeIntervalSince1970: 1_500)
        ))
        _ = try await store([("http://a/series/2", [copy])], leftOut: ["http://a/series/1"], in: catalog)
        #expect(try progress.fetchProgress(volumeID: "src:vol:\(book)", editionKey: "default")?.pageIndex == 7)
        #expect(try progress.fetchProgress(volumeID: "src:vol:\(copy)", editionKey: "default") == nil)
        #expect(try await catalog.opdsVolumeIDs(listedAs: ["src:vol:\(book)", "src:vol:\(copy)"]).count == 2)
    }

    @Test("A linked server that moved takes its books along, and its series unless they were left out", arguments: [false, true])
    func seriesThatACrawlLeftOut(isLeftOut: Bool) async throws {
        let (catalog, _) = try makeCatalog()
        _ = try await store(
            [("http://old/series/1", ["http://old/b/1"]), ("http://old/series/2", ["http://old/b/2"])],
            isPartial: false, in: catalog
        )
        // The book is where it was, but in a series on another server.
        let ids = try await store(
            [("http://new/series/1", [isLeftOut ? "http://old/b/1" : "http://new/b/1"])],
            leftOut: isLeftOut ? ["http://old/series/2"] : [], in: catalog
        )
        #expect(Array(ids.values) == ["http://old/b/1"])
        let series = try catalog.fetchVolume(id: "src:vol:http://old/b/2")?.seriesID
        #expect(series == "src:series:http://\(isLeftOut ? "old" : "new")/series/2")
    }

    @Test("A series that was left out keeps its address, though a series on another server has all of its books")
    func twinThatACrawlLeftOut() async throws {
        let (catalog, _) = try makeCatalog()
        let (book, twin) = ("http://files/b/1", "http://mirror/series/1")
        _ = try await store([(twin, [book])], isPartial: false, in: catalog)
        let ids = try await store([("http://a/series/1", [book])], leftOut: [twin], in: catalog)
        #expect(ids == [book: book])
        #expect(try catalog.fetchVolume(id: "src:vol:\(book)")?.seriesID == "src:series:\(twin)")
    }

    @Test("Only an address of a book on a server that the library has none on tells of a new server", arguments: [
        ("http://files/b/9", nil, false), ("http://mirror/b/1", nil, true), ("http://files:81/b/1", nil, true),
        ("urn:isbn:1", nil, false), ("http://ids/1", "http://files/b/9", false),
    ])
    func newServer(address: String, file: String?, isNew: Bool) async throws {
        let (catalog, _) = try makeCatalog()
        _ = try await store([("http://a/series/1", ["http://files/b/1"])], isPartial: false, in: catalog)
        let id = "src:vol:\(address)"
        let volume = Volume(id: id, sourceID: "src", seriesID: "s", title: "One", editions: [Edition(
            id: "\(id):default", key: "default", label: "CBZ", pageCount: 10, isDefault: true,
            remoteURL: URL(string: file ?? address)
        )])
        #expect(try await catalog.findsNewServer(among: [volume], sourceID: "src") == isNew)
        #expect(try await !catalog.findsNewServer(among: [], sourceID: "src"))
    }

    @Test("The longest matching series address change applies first")
    func longestSeriesAddressChangeFirst() throws {
        let sourceID = "src"
        let catalog = try #require(URL(string: "http://new/sub/opds"))
        let former = [try #require(URL(string: "http://old/opds")), try #require(URL(string: "http://old/sub/opds"))]
        let known: [String: (listing: String, seriesID: String)] = [
            "v1": ("\(sourceID):vol:http://old/books/1/manifest", "\(sourceID):series:http://old/series/1"),
            "v2": ("\(sourceID):vol:http://old/sub/books/2/manifest", "\(sourceID):series:http://old/sub/series/2"),
            "v3": ("\(sourceID):vol:http://old/sub/books/3/manifest", "\(sourceID):series:http://old/sub/series/3"),
        ]
        let crawled = [
            Volume(id: "\(sourceID):vol:http://new/other/books/1/manifest", sourceID: sourceID, seriesID: "\(sourceID):series:http://new/other/series/1", title: "1"),
            Volume(id: "\(sourceID):vol:http://new/books/2/manifest", sourceID: sourceID, seriesID: "\(sourceID):series:http://new/series/2", title: "2"),
        ]
        let listedIDs = [
            "\(sourceID):vol:http://new/other/books/1/manifest": "v1",
            "\(sourceID):vol:http://new/books/2/manifest": "v2",
        ]
        // Run several times so hash-randomized dictionary order cannot mask a missing sort.
        for _ in 0..<20 {
            var moved = MovedVolumes()
            moved.findSeries(
                of: crawled, listedIDs: listedIDs, known: known, sourceID: sourceID, catalog: catalog,
                formerCatalogs: former
            )
            #expect(moved.seriesIDs["\(sourceID):series:http://old/sub/series/3"] == "\(sourceID):series:http://new/series/3")
        }
    }

    @Test("moveReadingState transfers landscape_pages and keeps the newer row on conflict")
    func moveReadingStateTransfersLandscapePages() throws {
        let database = try DatabaseManager.inMemory()
        let layoutStore = ReaderLayoutStore(database: database)

        // Edition "only-old" exists only on oldID; "old-newer" is newer on oldID; "new-newer" is newer on newID.
        try layoutStore.saveLandscapePages(
            [2, 5],
            volumeID: "old-vol",
            editionKey: "only-old",
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        try layoutStore.saveLandscapePages(
            [3, 9],
            volumeID: "old-vol",
            editionKey: "old-newer",
            updatedAt: Date(timeIntervalSince1970: 3_000)
        )
        try layoutStore.saveLandscapePages(
            [1],
            volumeID: "new-vol",
            editionKey: "old-newer",
            updatedAt: Date(timeIntervalSince1970: 2_000)
        )
        try layoutStore.saveLandscapePages(
            [4],
            volumeID: "old-vol",
            editionKey: "new-newer",
            updatedAt: Date(timeIntervalSince1970: 1_500)
        )
        try layoutStore.saveLandscapePages(
            [6, 10],
            volumeID: "new-vol",
            editionKey: "new-newer",
            updatedAt: Date(timeIntervalSince1970: 4_000)
        )

        try database.dbQueue.write { db in
            try db.moveReadingState(from: "old-vol", to: "new-vol")
        }

        #expect(try layoutStore.fetchAllLandscapePages(volumeID: "old-vol").isEmpty)
        #expect(try layoutStore.fetchAllLandscapePages(volumeID: "new-vol") == [
            "only-old": [2, 5],
            "old-newer": [3, 9],
            "new-newer": [6, 10],
        ])
    }
}
