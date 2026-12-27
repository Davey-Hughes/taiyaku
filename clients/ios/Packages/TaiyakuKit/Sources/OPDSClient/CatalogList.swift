import Foundation

/// What a list in a catalog holds.
enum CatalogList {
    case allSeries
    case allBooks
    /// Books by author, tag, language or the like, or some of them, such as the newest or the unread. The
    /// lists in it are no series, and it has no book that a list of all books lacks.
    case selection
    /// Works that the list of all series leads to as well.
    case shelf

    static let facetGroupTitles: Set<String> = [
        "publisher", "publishers", "author", "authors", "genre", "genres", "tag", "tags", "language", "languages",
    ]

    private static let facetQueryKeys: Set<String> = [
        "publisher", "author", "genre", "tag", "language", "rating", "format",
    ]

    private static let selections: Set<String> = [
        "author", "authors", "category", "categories", "format", "formats", "genre", "genres", "language", "languages",
        "publisher", "publishers", "rating", "ratings", "shelf", "shelves", "tag", "tags",
        // Of Calibre-Web.
        "discover", "hot", "new", "rated", "readbooks", "shelfindex", "unreadbooks",
        // Of BookLore.
        "magic-shelves",
        // Of COPS.
        "identifiers",
    ]

    /// Below one of these the last part of an address can be the name of a series or work.
    private static let listsOfSeries: Set<String> = ["series", "works"]

    /// What stands at series/{name} and is a list of several series, besides the `selections`.
    private static let listsBelowSeries: Set<String> = [
        "all", "browse", "latest", "letter", "on-deck", "recent", "recently-added", "recently-updated", "search",
        "updated",
    ]

    /// Reads the address, because servers translate the titles.
    init?(at address: URL) {
        let parts = Self.parts(of: address)
        // At /series/12/hot is the series "Hot".
        guard let name = parts.last?.lowercased(),
              !parts.dropLast().contains(where: { Self.listsOfSeries.contains($0.lowercased()) })
        else {
            return nil
        }
        let parent = parts.dropLast().last
        if parent == "navcatalog" {
            self.init(inCalibre: name)
        } else if parent == "custom" {
            // COPS has the columns that a person added to calibre at custom/{id}.
            self = .selection
        } else if name == "books" || name == "works" {
            self = .allBooks
        } else if Self.selections.contains(name) {
            self = .selection
        } else {
            return nil
        }
    }

    /// Whether each list in the one at this address is a series or a work, whatever its title and address say.
    static func holdsSeries(at address: URL) -> Bool {
        var parts = parts(of: address).map { $0.lowercased() }
        // Calibre-Web and COPS split a long list at series/letter/{letter}.
        if parts.dropLast().last == "letter" { parts.removeLast(2) }
        return listsOfSeries.contains(parts.last ?? "") || CatalogList(at: address) == .allSeries
    }

    /// Whether this is the address of one series, as Komga has it at series/{id}. A list such as series/latest is none.
    static func isOneSeries(at address: URL) -> Bool {
        let parts = parts(of: address).suffix(2).map { $0.lowercased() }
        return parts.count == 2 && parts[0] == "series" && !selections.contains(parts[1])
            && !listsBelowSeries.contains(parts[1])
    }

    /// Whether this is the list of the books of one library, as Stump has it at libraries/{id}/books.
    static func holdsBooksOfALibrary(at address: URL) -> Bool {
        let parts = parts(of: address).suffix(3).map { $0.lowercased() }
        return parts.count == 3 && parts[0] == "libraries" && parts[2] == "books"
    }

    /// Whether this is the list of the books that were added last, by its relation or else its address.
    static func isNewestBooks(_ link: OPDSLink) -> Bool {
        if link.hasRel("http://opds-spec.org/sort/new") { return true }
        let parts = parts(of: link.href)
        guard let name = parts.last?.lowercased(), let parent = parts.dropLast().last?.lowercased() else {
            return false
        }
        return switch parent {
        case "navcatalog": decoded(calibre: name) == "Onewest"
        // Of Calibre-Web. Below series, "new" or "latest" is a list of series.
        case "opds": name == "new"
        case "books": name == "latest" || name == "recently-added"
        default: false
        }
    }

    /// Whether the URL filters a feed by a facet query parameter such as `publisher=` or `genre=`.
    static func isFacetQueryURL(_ url: URL) -> Bool {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems else {
            return false
        }
        return items.contains { facetQueryKeys.contains($0.name.lowercased()) }
    }

    /// The parts of the path. A catalog of files has its lists at addresses like /authors.xml.
    private static func parts(of address: URL) -> [String] {
        address.deletingPathExtension().pathComponents.filter { $0 != "/" }
    }

    private init?(inCalibre hexadecimal: String) {
        let name = Self.decoded(calibre: hexadecimal)
        switch name {
        case "Nseries": self = .allSeries
        case "Otitle": self = .allBooks
        case _ where name.hasPrefix("N") || name.hasPrefix("O"): self = .selection
        default: return nil
        }
    }

    /// Calibre writes in hexadecimal what a list holds: "O" with an order for all books, or "N" with the
    /// field that the books are listed by.
    private static func decoded(calibre hexadecimal: String) -> String {
        let digits = Array(hexadecimal)
        let bytes = stride(from: 0, to: digits.count - 1, by: 2).compactMap { index in
            UInt8(String(digits[index...index + 1]), radix: 16)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
