import CoreModels
import Foundation
import GRDB

// A feed can name a book by nothing but its address, or give such an address as its identifier. It changes when
// the server moves.
//
// A volume keeps its ID for good, because its progress, its downloads with their files and running transfers,
// and an open reader all hold on to it. For such a book the ID is only a name: the address it was first found
// under. The ID of its edition is the one the crawl gives it, so it says under which address the catalog lists
// the volume now.

/// Two volumes of a library that are the same book under two addresses.
public struct DuplicateVolume: Sendable, Equatable {
    /// The volume that the catalog lists now.
    public let listedID: String
    public let otherID: String

    public init(listedID: String, otherID: String) {
        self.listedID = listedID
        self.otherID = otherID
    }
}

/// What a crawl found, as it is in the library.
public struct StoredCrawl: Sendable {
    public internal(set) var volumeIDs: Set<String> = []
    /// The IDs in the library of the volumes that were stored, by those that the crawl gave them.
    public internal(set) var idsByListing: [String: String] = [:]
    public let duplicates: [DuplicateVolume]
    /// Whether the crawl recognised at least one volume that the library already held before an unconfirmed server move.
    public let recognisedExistingBook: Bool

    public init(duplicates: [DuplicateVolume], recognisedExistingBook: Bool = false) {
        self.duplicates = duplicates
        self.recognisedExistingBook = recognisedExistingBook
    }

    /// Takes in that one volume was made of two, for each join in the order given. All at once, because it goes through
    /// the IDs of the whole crawl.
    public mutating func note(_ joins: [VolumeJoin]) {
        guard !joins.isEmpty else { return }
        for join in joins {
            volumeIDs.remove(join.droppedID)
            volumeIDs.insert(join.keptID)
        }
        // From the last one back, because a later join can drop the volume that an earlier one kept.
        let keptIDs = joins.reversed().reduce(into: [String: String]()) { $0[$1.droppedID] = $0[$1.keptID] ?? $1.keptID }
        idsByListing = idsByListing.mapValues { keptIDs[$0] ?? $0 }
    }
}

/// Which series a crawl read that asked only for what changed. The books of the others are not in it, and that does not make
/// them gone.
public struct OPDSPartialCrawl: Sendable {
    /// The addresses of the series that were read to the end.
    let read: Set<String>
    /// Those of the other series that are listed.
    let others: Set<String>
    let namesAllSeries: Bool

    /// `namesAllSeries` tells whether a series that no list named is not in the catalog any more.
    public init(readings: [OPDSSeriesReading], unchanged: Set<OPDSSeriesEntry>, namesAllSeries: Bool) {
        let read = Set(readings.filter(\.isWhole).map(\.entry.address))
        self.read = read
        others = Set(readings.map(\.entry.address)).union(unchanged.map(\.address)).subtracting(read)
        self.namesAllSeries = namesAllSeries
    }

    /// The IDs of the series that are listed and were not read, where the ID of a series is its address.
    func idsOfOthers(sourceID: String) -> Set<String> {
        Set(others.map { "\(sourceID):series:\($0)" })
    }

    /// Whether the crawl went where it would have found a book, for one that it did not find.
    ///
    /// `address` is that of the series whose list last had the book, or `nil` if it was in a list of no series. Those are
    /// all read each time.
    public func shows(missingFrom address: String?) -> Bool {
        guard let address else { return namesAllSeries }
        return read.contains(address) || namesAllSeries && !others.contains(address)
    }

    /// Whether a series is listed that the crawl did not read.
    public func leftOutSeries(at address: String) -> Bool {
        others.contains(address)
    }
}

/// How to make one volume of two.
public struct VolumeJoin: Sendable {
    public let keptID: String
    public let droppedID: String
    public let listedID: String

    /// Keeps the volume that has more of a download, so that no file has to move, or else the one the catalog
    /// lists. `nil` while the other one is open: its reader goes on saving to it.
    public init?(
        _ duplicate: DuplicateVolume,
        listedDownload: DownloadState,
        otherDownload: DownloadState,
        openVolumeIDs: Set<String>
    ) {
        let (listed, other) = (Self.rank(listedDownload), Self.rank(otherDownload))
        let keepsOther = other > listed || other == listed && openVolumeIDs.contains(duplicate.otherID)
        keptID = keepsOther ? duplicate.otherID : duplicate.listedID
        droppedID = keepsOther ? duplicate.listedID : duplicate.otherID
        listedID = duplicate.listedID
        guard !openVolumeIDs.contains(droppedID) else { return nil }
    }

    private static func rank(_ state: DownloadState) -> Int {
        switch state {
        case .completed: 2
        case .queued, .downloading, .paused, .failed: 1
        case .remote: 0
        }
    }
}

/// The volumes that a crawl found under another address than before.
struct MovedVolumes: Sendable {
    struct Book: Sendable {
        /// The ID that a crawl gives the book, with its address.
        let listing: String
        let id: String
        let title: String
        let mediaKind: MediaKind
        let author: String?
        let seriesTitle: String?
        let number: Double?
        let pageCount: Int?
        let file: URL?

        /// A person can point a source at another server that has another book under the same path, so all that
        /// both entries say has to agree, and it has to be more than a title: many series have a "Volume 1".
        func isSameBook(as other: Book) -> Bool {
            func agree<Value: Equatable>(_ path: KeyPath<Book, Value?>) -> Bool {
                let (mine, others) = (self[keyPath: path], other[keyPath: path])
                return mine == nil || others == nil || mine == others
            }
            guard title == other.title, !title.isEmpty, title != Volume.untitled, mediaKind == other.mediaKind,
                  agree(\.author), agree(\.seriesTitle), agree(\.number), agree(\.pageCount)
            else {
                return false
            }
            let bothHavePages = pageCount != nil && other.pageCount != nil
            let bothHaveSeries = seriesTitle != nil && other.seriesTitle != nil
            let bothHaveAuthor = author != nil && other.author != nil
            // Not every list says which series a book is in, and an author can have several.
            let onlyOneHasSeries = (seriesTitle == nil) != (other.seriesTitle == nil)
            return bothHavePages || bothHaveSeries || bothHaveAuthor && !onlyOneHasSeries
        }
    }

    /// The stored volumes by the IDs that the crawl gives their books.
    private(set) var storedIDs: [String: String] = [:]
    private(set) var duplicates: [DuplicateVolume] = []
    /// Series whose stored direction choice should be cleared because a complete refresh at a new server recognised
    /// none of the library's existing books.
    var seriesToDropDirections: Set<String> = []
    /// Whether the crawl recognised at least one volume that the library already held before an unconfirmed server move.
    var recognisedExistingBook = false
    /// Whether a complete crawl after such a move recognised none of the books from before it.
    /// A source that was browsed live can have no book from before the move. Then nothing tells whether the server is
    /// another, and this stays false.
    var isOnAnotherServer = false
    /// The new IDs of the stored series that are named by an address, by those they have.
    private(set) var seriesIDs: [String: String] = [:]

    init() {}

    /// `listedIDs` has the stored volumes that the crawl found under the address they had, `leftOut` those that it did not
    /// look for, and `unlisted` the others. `catalog` is the address of the source, and `formerCatalogs` those it had
    /// before. `servers` are those that the catalog has lists on, the one at its own address aside.
    init(
        crawled: [Book],
        listedIDs: [String: String],
        unlisted: [Book],
        leftOut: [Book] = [],
        sourceID: String,
        catalog: URL?,
        formerCatalogs: [URL],
        servers: Set<WebOrigin> = [],
        isComplete: Bool = true,
        serversBeforeMove: Set<WebOrigin>? = nil
    ) {
        func firstServer(of id: String) -> WebOrigin? {
            URL(string: String(id.dropFirst("\(sourceID):vol:".count))).flatMap(WebOrigin.init)
        }
        let found = crawled.compactMap { book in Address(of: book, sourceID: sourceID).map { (book: book, address: $0) } }
        var stored: [WebOrigin: Set<WebOrigin>] = [:]
        for (listing, id) in (unlisted + leftOut).map({ ($0.listing, $0.id) }) + listedIDs.map({ ($0.key, $0.value) }) {
            guard let server = firstServer(of: listing) else { continue }
            stored[server, default: []].insert(listing == id ? server : firstServer(of: id) ?? server)
        }
        // They count as found where they were. Their server would look gone otherwise, and another one with the same books
        // would get what belongs to it.
        let serversLeftOut = leftOut.compactMap { Address(of: $0, sourceID: sourceID)?.server }
        let servers = Servers(
            own: catalog.flatMap(WebOrigin.init), withLists: servers,
            withBooks: Set(found.map(\.address.server) + serversLeftOut),
            stored: stored, isComplete: isComplete, beforeMove: serversBeforeMove
        )

        var candidates: [String: [(address: Address, book: Book)]] = [:]
        for book in unlisted {
            if let address = Address(of: book, sourceID: sourceID), servers.isGone(address.server) {
                candidates[address.ending, default: []].append((address, book))
            }
        }
        let oldServers = Set(candidates.values.joined().map(\.address.server))
        let allServers = stored.values.reduce(into: Set(stored.keys)) { $0.formUnion($1) }
        let formerCatalogs = Dictionary(uniqueKeysWithValues: oldServers.map { server in
            (server, Self.catalogs(formerCatalogs, thatTellThePathOf: server, inALibraryFrom: allServers))
        })
        var pairs: [(listing: String, matches: [Match])] = []
        for (book, address) in found {
            let listedID = listedIDs[book.listing]
            // Two volumes that were on one server are two books, such as a translation and the original. So a volume
            // that came here from another server, with its own entry from there, is none of the others.
            if let listedID, firstServer(of: listedID) != address.server { continue }
            let matches = (candidates[address.ending] ?? []).compactMap { candidate -> Match? in
                guard candidate.book.isSameBook(as: book), let move = Move(from: candidate.address, to: address),
                      move.isPossible(from: formerCatalogs[move.oldServer] ?? [], to: catalog)
                else {
                    return nil
                }
                let oldServers = Set([candidate.address.server] + [firstServer(of: candidate.book.id)].compactMap { $0 })
                if listedID != nil, oldServers.contains(address.server) { return nil }
                let wasOwn = move.oldServer == servers.own || formerCatalogs[move.oldServer]?.isEmpty == false
                let isWithSource = wasOwn && (servers.isOwn(move.newServer) || servers.isNewOwnHost(move.newServer))
                guard isWithSource || listedID == nil
                    && servers.canHaveMoved(from: oldServers, to: move.newServer, wasOwn: wasOwn)
                else {
                    return nil
                }
                return Match(id: candidate.book.id, move: move, servers: oldServers, isWithSource: isWithSource)
            }
            if !matches.isEmpty {
                pairs.append((book.listing, matches))
            }
        }

        let moves = Self.likelyMoves(
            among: pairs.flatMap { $0.matches.map(\.move) }, to: catalog.flatMap(WebOrigin.init)
        )
        var taken: Set<String> = []
        for (listing, matches) in pairs {
            var likely = matches.filter { moves.contains($0.move) && !taken.contains($0.id) }
            // Each of the others was on a server of its own, and there is no telling which one this is.
            if likely.count > 1 {
                likely.removeAll { !$0.isWithSource }
            }
            // The one whose path stays as it was comes first, as in `likelyMoves`.
            var ids: [String] = []
            var servers: Set<WebOrigin> = []
            for match in likely.filter(\.move.keepsPaths) + likely.filter({ !$0.move.keepsPaths })
            where servers.isDisjoint(with: match.servers) {
                ids.append(match.id)
                servers.formUnion(match.servers)
            }
            guard let first = ids.first else { continue }
            taken.formUnion(ids)

            let listedID = listedIDs[listing] ?? first
            if listedID == first {
                storedIDs[listing] = first
            }
            duplicates += ids.filter { $0 != listedID }.map { DuplicateVolume(listedID: listedID, otherID: $0) }
        }
    }

    /// Finds out from the books that are in the library how the addresses of a catalog changed, and what those of all its
    /// series are then. The catalog need not list a series any more, or give it a book that the library knows.
    ///
    /// `known` has the stored volumes by their IDs, with the IDs under which the catalog listed them last. The series in
    /// `leftOut` are still listed, or have books that the crawl did not look for, so they are still where they were.
    mutating func findSeries(
        of crawled: [Volume],
        listedIDs: [String: String],
        known: [String: (listing: String, seriesID: String)],
        leftOut: Set<String> = [],
        sourceID: String,
        catalog: URL,
        formerCatalogs: [URL]
    ) {
        let listedSeriesIDs = Set(crawled.map(\.seriesID))
        let former = Set(known.values.map(\.seriesID)).subtracting(listedSeriesIDs).subtracting(leftOut).filter {
            SeriesAddress(ofSeries: $0, sourceID: sourceID) != nil
        }
        guard !former.isEmpty else { return }

        var changes: Set<AddressChange> = []
        func note(_ oldListing: String, _ newListing: String) {
            let prefix = "\(sourceID):vol:".count
            guard let change = AddressChange(from: oldListing.dropFirst(prefix), to: newListing.dropFirst(prefix)) else { return }
            changes.formUnion([change, change.withoutServer].compactMap { $0 })
        }
        for (listing, id) in storedIDs {
            note(known[id]?.listing ?? "", listing)
        }
        for duplicate in duplicates {
            note(known[duplicate.otherID]?.listing ?? "", known[duplicate.listedID]?.listing ?? "")
        }
        for volume in crawled {
            guard let oldID = (listedIDs[volume.id] ?? storedIDs[volume.id]).flatMap({ known[$0]?.seriesID }),
                  former.contains(oldID), let old = SeriesAddress(ofSeries: oldID, sourceID: sourceID),
                  let new = SeriesAddress(ofSeries: volume.seriesID, sourceID: sourceID), old.canHaveMoved(to: new),
                  old.isLeft(for: new, catalog: catalog, formerCatalogs: formerCatalogs),
                  let change = AddressChange(from: old.text, to: new.text)
            else {
                continue
            }
            changes.insert(change)
        }

        // As in `likelyMoves`, the source's own server comes first, and where several are left there is no telling.
        let likely = Dictionary(grouping: changes, by: \.old).values.compactMap { changes -> AddressChange? in
            let own = changes.filter { $0.server == WebOrigin(catalog) }
            return own.count == 1 ? own.first : changes.count == 1 ? changes.first : nil
        }.sorted { $0.old.count > $1.old.count }
        for id in former {
            guard let address = SeriesAddress(ofSeries: id, sourceID: sourceID)?.text,
                  let new = likely.lazy.compactMap({ $0.applied(to: address) }).first
            else {
                continue
            }
            seriesIDs[id] = "\(sourceID):series:\(new)"
        }
    }

    /// Those of the former addresses of a source that tell which path `server` was under.
    ///
    /// Behind a proxy a catalog can write its links with another port or scheme than its own address has. But where
    /// the catalog was at that port itself, or had books at that of its own address, the two are two services.
    private static func catalogs(
        _ formerCatalogs: [URL], thatTellThePathOf server: WebOrigin, inALibraryFrom servers: Set<WebOrigin>
    ) -> [URL] {
        let sameServer = formerCatalogs.filter { WebOrigin($0) == server }
        guard sameServer.isEmpty else { return sameServer }
        return formerCatalogs.filter { address in
            WebOrigin(address).map { $0.host == server.host && !servers.contains($0) } ?? false
        }
    }

    /// What the library and a crawl tell about the servers that books were on.
    ///
    /// A source can link to a server that has the same books as its own, and the person can have a place in each. While
    /// such a server does not answer, or lists a book no longer, the other one must not get what belongs to it.
    private struct Servers {
        /// The one in the address of the source.
        let own: WebOrigin?
        /// Those that the catalog has lists on, the one at its own address aside.
        let withLists: Set<WebOrigin>
        /// Those that the crawl found books on, or did not look at all of whose books.
        let withBooks: Set<WebOrigin>
        /// Those that the library has books on, each with the servers where these were first found.
        let stored: [WebOrigin: Set<WebOrigin>]
        let isComplete: Bool
        /// The servers that the library had books on before an edit changed the source's server, or `nil` when none
        /// is pending.
        let beforeMove: Set<WebOrigin>?

        /// Whether the catalog no longer leads to a server. That the source's own answers does not tell, because it can
        /// have begun to write its links with another name.
        func isGone(_ server: WebOrigin) -> Bool {
            server == own || !withLists.contains(server) && !withBooks.contains(server)
        }

        /// Behind a proxy the links of a catalog can have another port or scheme than its own address. But where that
        /// one has books, the other port is another service.
        func isOwn(_ server: WebOrigin) -> Bool {
            guard let own, server != own else { return own != nil }
            return server.host == own.host && stored[own] == nil && !withBooks.contains(own)
        }

        /// After an edit moved the source, a third host that had no books before the edit can be the new name of the
        /// source's own server on the first complete refresh, even if a partial refresh already stored books there.
        func isNewOwnHost(_ server: WebOrigin) -> Bool {
            guard let own, let beforeMove, isComplete, !withBooks.contains(own), !isLinked(server) else {
                return false
            }
            return !beforeMove.contains(server)
        }

        /// Whether books can have come to `new` from a server that the source did not leave for it.
        func canHaveMoved(from old: Set<WebOrigin>, to new: WebOrigin, wasOwn: Bool) -> Bool {
            // A server that the library has other books on was there beside the old one.
            if let first = stored[new], first.isDisjoint(with: old) { return false }
            guard wasOwn, let own else { return true }
            // An incomplete crawl can have missed what the source's own server lists.
            return isComplete && !withBooks.contains(own) && !isLinked(new)
        }

        /// When the catalog has lists on its own host too, another one is no second name of that.
        private func isLinked(_ server: WebOrigin) -> Bool {
            server.host != own?.host && withLists.contains(server) && withLists.contains { $0.host == own?.host }
        }
    }

    /// A stored volume that can be a book that the crawl found.
    private struct Match {
        let id: String
        let move: Move
        /// Where the catalog listed it last, and where it was first found, which its ID still says.
        let servers: Set<WebOrigin>
        /// Whether it was on the source's own server, and the book is on the one that the source has now.
        let isWithSource: Bool
    }

    /// The one move of each server that books were on, since a server moves as a whole.
    ///
    /// A server that the catalog links to can have the same books as the source's own, `server`, which comes
    /// first. Next comes the move that leaves the paths as they were, since a translation has a path of its own.
    /// Where several are left, there is no telling the books apart.
    private static func likelyMoves(among moves: [Move], to server: WebOrigin?) -> Set<Move> {
        Set(Dictionary(grouping: Set(moves), by: \.oldServer).values.compactMap { moves in
            func rank(_ move: Move) -> Int { (move.newServer == server ? 2 : 0) + (move.keepsPaths ? 1 : 0) }
            let highest = moves.map(rank).max()
            let likely = moves.filter { rank($0) == highest }
            return likely.count == 1 ? likely.first : nil
        })
    }

    /// What changes in the addresses of books when their server moves.
    private struct Move: Hashable {
        let oldServer: WebOrigin
        let newServer: WebOrigin
        /// The path that the server was under, or the one that it is under now. One of them is empty.
        let lost: [Substring]
        let gained: [Substring]

        var keepsPaths: Bool { lost.isEmpty && gained.isEmpty }

        /// `nil` when the two are on one server, or differ in more than the server and the path it is under.
        init?(from old: Address, to new: Address) {
            guard old.server != new.server, old.rest == new.rest else { return nil }
            let shared = min(old.path.count, new.path.count)
            guard old.path.suffix(shared) == new.path.suffix(shared) else { return nil }
            oldServer = old.server
            newServer = new.server
            lost = Array(old.path.dropLast(shared))
            gained = Array(new.path.dropLast(shared))
        }

        /// Whether the address of the source shows the same change, which was one of `formerCatalogs` while the
        /// books were on the old server. Without it, two paths can also end alike because one is that of a book
        /// and the other that of its translation.
        func isPossible(from formerCatalogs: [URL], to catalog: URL?) -> Bool {
            func isUnder(_ path: [Substring], _ address: URL) -> Bool {
                address.path(percentEncoded: true).split(separator: "/").starts(with: path)
            }
            guard !keepsPaths else { return true }
            guard let catalog else { return false }
            if lost.isEmpty {
                return isUnder(gained, catalog) && !formerCatalogs.contains { isUnder(gained, $0) }
            }
            return formerCatalogs.contains { isUnder(lost, $0) } && !isUnder(lost, catalog)
        }
    }

    private struct Address {
        let server: WebOrigin
        let path: [Substring]
        /// The query and the fragment.
        let rest: Substring

        /// `nil` when the feed names the book by an identifier.
        init?(of book: Book, sourceID: String) {
            let prefix = "\(sourceID):vol:"
            guard book.listing.hasPrefix(prefix) else { return nil }
            let address = book.listing.dropFirst(prefix.count)
            guard let server = URL(string: String(address)).flatMap(WebOrigin.init) else { return nil }
            // An identifier can look like an address too, but one elsewhere does not change when the server moves.
            if let file = book.file, WebOrigin(file) != server { return nil }
            self.server = server
            (path, rest) = address.pathAndRest
        }

        /// What two addresses that lead to the same have in common at least. One part of a path is too little to
        /// go by.
        var ending: String {
            path.suffix(2).joined(separator: "/") + rest
        }
    }
}

private extension Substring {
    /// What an address has after its server, if it has one.
    var afterServer: Substring {
        range(of: "://").map { self[$0.upperBound...].drop { !"/?#".contains($0) } } ?? self
    }

    /// The path of an address, and its query and fragment.
    var pathAndRest: (path: [Substring], rest: Substring) {
        let local = afterServer
        let end = local.firstIndex { "?#".contains($0) } ?? local.endIndex
        return (local[..<end].split(separator: "/"), local[end...])
    }
}

/// What the addresses in a catalog began with, and what they begin with now: a server, a path or both.
struct AddressChange: Hashable {
    let old: String
    let new: String

    private init(old: String, new: String) {
        self.old = old
        self.new = new
    }

    /// `nil` when the two addresses differ in more than that, or not at all.
    init?(from oldAddress: Substring, to newAddress: Substring) {
        let (oldLocal, newLocal) = (oldAddress.afterServer, newAddress.afterServer)
        guard oldAddress != newAddress, let shared = [oldLocal, newLocal].min(by: { $0.count < $1.count }),
              !shared.isEmpty, oldLocal.hasSuffix(shared), newLocal.hasSuffix(shared)
        else {
            return nil
        }
        self.init(old: String(oldAddress.dropLast(shared.count)), new: String(newAddress.dropLast(shared.count)))
    }

    /// `nil` when it has none.
    var server: WebOrigin? { URL(string: new).flatMap(WebOrigin.init) }

    /// The same change in addresses that are written from the root of their server.
    var withoutServer: AddressChange? {
        let (oldPath, newPath) = (Substring(old).afterServer, Substring(new).afterServer)
        return oldPath == newPath || !old.contains("://") ? nil : AddressChange(old: String(oldPath), new: String(newPath))
    }

    /// `nil` when the address did not begin so, or shows the change already.
    func applied(to address: Substring) -> String? {
        func isUnder(_ beginning: String) -> Bool {
            address.hasPrefix(beginning) && address.dropFirst(beginning.count).first.map { "/?#".contains($0) } == true
        }
        guard isUnder(old), !new.hasPrefix(old) || !isUnder(new) else { return nil }
        return new + address.dropFirst(old.count)
    }
}

/// The address by which a feed tells a series from others, whole or from the root of its server. The ID of the series
/// is made from it, and changes with it.
struct SeriesAddress {
    /// `nil` when the address does not say it.
    let server: WebOrigin?
    let text: Substring
    private let path: [Substring]
    private let rest: Substring

    /// `nil` when the series has another identifier, or only its title.
    init?(ofSeries id: String, sourceID: String) {
        let prefix = "\(sourceID):series:"
        guard id.hasPrefix(prefix) else { return nil }
        text = id.dropFirst(prefix.count)
        server = URL(string: String(text)).flatMap(WebOrigin.init)
        guard server != nil || text.hasPrefix("/") else { return nil }
        (path, rest) = text.pathAndRest
    }

    /// Whether the two differ in nothing but the server and the path it is under. That alone does not make them the
    /// same series: they need a book in common too.
    func canHaveMoved(to other: SeriesAddress) -> Bool {
        let shared = min(path.count, other.path.count)
        return shared > 0 && path.suffix(shared) == other.path.suffix(shared) && rest == other.rest
            && (server == nil) == (other.server == nil)
    }

    /// Whether the source has moved too since the series had this address, so that the series is not here any more.
    func isLeft(for other: SeriesAddress, catalog: URL, formerCatalogs: [URL]) -> Bool {
        if let server, server != WebOrigin(catalog) { return true }
        let shared = min(path.count, other.path.count)
        let (lost, gained) = (path.dropLast(shared), other.path.dropLast(shared))
        guard !lost.isEmpty || !gained.isEmpty else { return false }
        func isUnder(_ path: ArraySlice<Substring>, _ address: URL) -> Bool {
            address.path(percentEncoded: true).split(separator: "/").starts(with: path)
        }
        return isUnder(gained, catalog) && (lost.isEmpty || !isUnder(lost, catalog))
            && formerCatalogs.contains { isUnder(lost, $0) && (gained.isEmpty || !isUnder(gained, $0)) }
    }
}

extension Volume {
    func named(_ id: String) -> Volume {
        Volume(
            id: id, sourceID: sourceID, seriesID: seriesID, title: title, volumeNumber: volumeNumber,
            volumeEnd: volumeEnd, coverURL: coverURL, mediaKind: mediaKind,
            editions: editions.map { edition in
                var edition = edition
                edition.volumeID = id
                return edition
            },
            progress: progress, author: author, remoteWorkID: remoteWorkID, serverReadState: serverReadState,
            serverPlace: serverPlace
        )
    }
}

extension Series {
    func standalone(id: String, volumeID: String) -> Series {
        Series(
            id: id, sourceID: sourceID, title: title, coverURL: coverURL, volumeCount: volumeCount,
            unreadCount: unreadCount, updatedAt: updatedAt, itemKind: itemKind, editionCount: editionCount,
            standaloneVolumeID: volumeID, author: author
        )
    }
}

extension Database {
    func seriesID(ofVolume id: String) throws -> String? {
        try String.fetchOne(cachedStatement(sql: "SELECT seriesID FROM volumes WHERE id = ?"), arguments: [id])
    }

    /// The ID of the volume that a reader means which opened it as `id`.
    ///
    /// The catalog browser opens a book by the ID its feed gives it. The library may have the book under
    /// another one, or get it while the reader is open.
    func volumeID(openedAs id: String, editionKey: String) throws -> String {
        try String.fetchOne(
            self,
            sql: """
            SELECT COALESCE(
                (SELECT id FROM volumes WHERE id = :id),
                (SELECT volumeID FROM editions WHERE id = :id || ':' || :key),
                :id
            )
            """,
            arguments: ["id": id, "key": editionKey]
        ) ?? id
    }

    /// The ID of the volume that the catalog lists as `listing`.
    func listedVolumeID(_ listing: String) throws -> String? {
        try String.fetchOne(
            cachedStatement(sql: "SELECT volumeID FROM editions WHERE id = ? || ':default'"), arguments: [listing]
        )
    }

    /// Gives a series another ID, or makes it one with the series that has that ID. When a series already has
    /// `newID`, its direction choice stays; otherwise the moved series replaces whatever was stored under `newID`.
    func moveSeries(
        from oldID: String,
        to newID: String,
        sourceID: String,
        protectedTargets: Set<DirectionTarget> = []
    ) throws {
        guard oldID != newID else { return }
        try execute(sql: "PRAGMA defer_foreign_keys = ON")
        try execute(
            sql: "UPDATE OR IGNORE series SET id = :new WHERE id = :old",
            arguments: ["old": oldID, "new": newID]
        )
        let renamedRow = changesCount > 0
        try execute(
            sql: "UPDATE volumes SET seriesID = :new WHERE seriesID = :old",
            arguments: ["old": oldID, "new": newID]
        )
        // Copy memberships before deleting `oldID` so ON DELETE CASCADE cannot drop them on merge.
        try execute(
            sql: """
            INSERT OR IGNORE INTO opds_library_series (libraryID, seriesID, sourceID)
            SELECT libraryID, :new, sourceID
            FROM opds_library_series
            WHERE seriesID = :old
            """,
            arguments: ["old": oldID, "new": newID]
        )
        try execute(
            sql: "DELETE FROM opds_library_series WHERE seriesID = :old",
            arguments: ["old": oldID]
        )
        try execute(
            sql: "DELETE FROM series WHERE id = :old",
            arguments: ["old": oldID]
        )
        if renamedRow {
            try deleteDirection(ofSeries: newID, sourceID: sourceID)
        }
        try copyDirection(ofSeries: oldID, to: newID, sourceID: sourceID)
        if DirectionTarget(opdsSeriesID: oldID, sourceID: sourceID).map({ !protectedTargets.contains($0) }) ?? true {
            try deleteDirection(ofSeries: oldID, sourceID: sourceID)
        }
    }

    /// The ID for a new volume that the catalog lists as `listing`. A book that moved away from that address
    /// still has it for its ID. If it has the `title` given, it is the one that is there again, and the ID is its.
    func freeVolumeID(for listing: String, orVolumeTitled title: String? = nil) throws -> String {
        var id = listing
        while let taken = try String.fetchOne(
            cachedStatement(sql: """
            SELECT title FROM volumes WHERE id = ? AND EXISTS (SELECT 1 FROM editions WHERE volumeID = volumes.id)
            """),
            arguments: [id]
        ), taken != title {
            id += "#"
        }
        return id
    }

    /// The ID of the series that holds nothing but this volume.
    func standaloneSeriesID(volumeID: String, sourceID: String) throws -> String {
        if let id = try String.fetchOne(
            cachedStatement(sql: """
            SELECT series.id FROM volumes INNER JOIN series ON series.id = volumes.seriesID
            WHERE volumes.id = ? AND series.standaloneVolumeID = volumes.id
            """),
            arguments: [volumeID]
        ) {
            return id
        }
        var id = "\(sourceID):standalone:\(volumeID.dropFirst("\(sourceID):vol:".count))"
        while try Bool.fetchOne(
            cachedStatement(sql: "SELECT EXISTS (SELECT 1 FROM series WHERE id = ? AND standaloneVolumeID != ?)"),
            arguments: [id, volumeID]
        ) == true {
            id += "#"
        }
        return id
    }

    /// Gives `newID` what the person has left in `oldID`. Where both have something, the later stays, or what `newID`
    /// has if `keepsExisting`. Nothing is left under `oldID`. The two have to differ.
    func moveReadingState(from oldID: String, to newID: String, keepsExisting: Bool = false) throws {
        for table in ["reading_progress", "regroup_breakpoints", "landscape_pages"] {
            let arguments: StatementArguments = ["old": oldID, "new": newID]
            if !keepsExisting {
                try execute(
                    sql: """
                    DELETE FROM \(table)
                    WHERE volumeID = :new AND EXISTS (
                        SELECT 1 FROM \(table) other
                        WHERE other.volumeID = :old AND other.editionKey = \(table).editionKey
                            AND other.updatedAt > \(table).updatedAt
                    )
                    """,
                    arguments: arguments
                )
            }
            try execute(sql: "UPDATE OR IGNORE \(table) SET volumeID = :new WHERE volumeID = :old", arguments: arguments)
            try execute(sql: "DELETE FROM \(table) WHERE volumeID = ?", arguments: [oldID])
        }
    }
}
