import CoreModels
import Foundation
import OPDSClient
import Storage
import os

/// The books of an OPDS source that a refresh of what changed did not find where it should have, or that their server has
/// said to be gone before. Their server is asked for the file of each. Nothing is asked of a series that no list has any more:
/// its address can go on answering, without books, long after their files are gone.
///
/// What comes of this can take a book out of the library, so a book stays wherever anything is unclear.
struct OPDSGoneBooks: Sendable {
    /// More than that, or than one in `leastBooksToAGoneOne`, are rather the work of a server that lost sight of them.
    static let mostAtOnce = 50
    static let leastBooksToAGoneOne = 10

    private struct Book {
        let id: String
        let file: URL
        let server: WebOrigin
    }

    static let log = Logger(subsystem: "dev.taiyaku", category: "OPDSGoneBooks")
    /// The file of one listed book can be missing for itself. Each more costs a request when none of a server's files is there.
    private static let mostListedFiles = 3

    private var books: [Book] = []
    /// Some books for each server that are still listed. A server can say of all its books that they are gone.
    private var listedFiles: [WebOrigin: [URL]] = [:]
    /// Then they are not asked for, and everything has to be read.
    private(set) var areTooMany = false
    var isEmpty: Bool { books.isEmpty }
    /// How many books there are to ask for.
    var count: Int { books.count }

    /// Call it after the crawl is stored, and not if that missed a list, which can have such a book. `foundVolumeIDs` are the
    /// books that it found, by their IDs in the library.
    static func find(
        missingFrom crawl: OPDSPartialCrawl, foundVolumeIDs: Set<String>, sourceID: String, authHeader: SourceAuthorization?,
        catalogStore: CatalogStore
    ) async throws -> OPDSGoneBooks {
        let sightings = try await catalogStore.opdsSightings(sourceID: sourceID)
        // A book that was in no list of a series has no place where it is missing now.
        let missing = sightings.filter { sighting in
            !foundVolumeIDs.contains(sighting.volumeID)
                && (sighting.isNotedAsGone || sighting.seriesAddress.map(crawl.shows(missingFrom:)) == true)
        }
        guard !missing.isEmpty else { return OPDSGoneBooks() }
        let notInUse = try await catalogStore.opdsVolumesNotInUse(among: missing.map(\.volumeID), sourceID: sourceID)
        guard !notInUse.isEmpty else { return OPDSGoneBooks() }

        let files = try await catalogStore.opdsFiles(sourceID: sourceID)
        func server(of file: URL) -> WebOrigin? {
            WebOrigin(authHeader?.address(for: file) ?? file)
        }
        let books = missing.compactMap { sighting -> Book? in
            guard notInUse.contains(sighting.volumeID), let file = files[sighting.volumeID], let server = server(of: file)
            else { return nil }
            return Book(id: sighting.volumeID, file: file, server: server)
        }
        guard !books.isEmpty else { return OPDSGoneBooks() }

        // Those that this refresh found come first, because of the others only the entry of their series says that they are
        // still listed.
        let unread = sightings.filter { sighting in
            !foundVolumeIDs.contains(sighting.volumeID) && !sighting.isNotedAsGone
                && sighting.seriesAddress.map(crawl.leftOutSeries(at:)) == true
        }
        var listedFiles: [WebOrigin: [URL]] = [:]
        for id in foundVolumeIDs.sorted() + unread.map(\.volumeID) {
            guard let file = files[id], let server = server(of: file),
                  listedFiles[server, default: []].count < mostListedFiles
            else { continue }
            listedFiles[server, default: []].append(file)
        }
        return OPDSGoneBooks(
            books: books, listedFiles: listedFiles,
            areTooMany: books.count > mostAtOnce || books.count * leastBooksToAGoneOne > sightings.count
        )
    }

    /// Asks for the books and notes the answers. Returns the IDs of those of which the server has now said twice, an hour
    /// apart, that they are gone.
    ///
    /// Each answer is noted at once, so that it counts though the rest is cut off. `report` hears after each request how many
    /// are done and how many books are left.
    func ask(
        by check: OPDSPresenceCheck, sourceID: String, catalogStore: CatalogStore, now: @Sendable () -> Date,
        report: @Sendable (_ done: Int, _ left: Int) -> Void
    ) async throws -> [String] {
        var check = check
        var (done, left) = (0, books.count)
        func presence(of url: URL) async throws -> OPDSPresence {
            let answer = try await check.presence(of: url)
            done += 1
            report(done, left)
            return answer
        }
        func hasOne(of files: [URL]) async throws -> Bool {
            for file in files where try await presence(of: file) == .there { return true }
            return false
        }

        var hasListedFile: [WebOrigin: Bool] = [:]
        var goneTwice: [String] = []
        for book in books {
            left -= 1
            if hasListedFile[book.server] == nil {
                hasListedFile[book.server] = try await hasOne(of: listedFiles[book.server] ?? [])
            }
            guard hasListedFile[book.server] == true else { continue }

            switch try await presence(of: book.file) {
            case .there:
                try await catalogStore.forgetGone(book.id, sourceID: sourceID)
            case .gone:
                goneTwice += try await catalogStore.noteGone([book.id], sourceID: sourceID, at: now())
            case .unknown:
                break
            }
        }
        return goneTwice
    }
}
