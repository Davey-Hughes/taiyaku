import CoreModels
import Foundation
import GRDB

/// Saving books from a list of an OPDS server when a person opens one of them.
extension CatalogStore {
    /// Saves volumes of one series under the IDs that the library has for them. `volumes` have the IDs of their listings.
    /// Returns the IDs of the volumes that are new or changed.
    ///
    /// A volume that the library lacks goes into `series`. The others stay as they are for a source with a copy, because
    /// its refresh knows more of a book than one list does. Nothing but such a list ever corrects a live source, so there a
    /// saved volume takes over what the list has of it, and one that is saved by itself moves into `series`. Of two such
    /// volumes, the first gives the series its direction. A volume that is in another series stays there.
    ///
    /// `isListOfSeries` is false for a mixed list, such as the answer to a search. Its titles can be unlike those of the
    /// series' own list, with the series before them or a number that is not the volume's. The volumes of a series go by
    /// number and title, so one that is in a series keeps both there.
    public func saveSeriesList(
        _ volumes: [Volume], in series: Series, ofLiveSource: Bool, isListOfSeries: Bool = true
    ) throws -> Set<String> {
        try database.dbQueue.write { db in
            var added: [Volume] = []
            var saved: [(present: PresentVolume, listed: Volume)] = []
            var seriesToEmpty: [String] = []
            for volume in volumes {
                let id = try db.listedVolumeID(volume.id) ?? db.freeVolumeID(for: volume.id, orVolumeTitled: volume.title)
                guard let present = try PresentVolume.fetch(id: id, db: db) else {
                    var volume = volume.named(id)
                    volume.seriesID = series.id
                    added.append(volume)
                    continue
                }
                guard ofLiveSource else { continue }
                saved.append((present, volume))
                if series.itemKind == .series, present.isAlone, present.seriesID != series.id {
                    seriesToEmpty.append(present.seriesID)
                }
            }
            var changed = Set(added.map(\.id))

            if !added.isEmpty || !seriesToEmpty.isEmpty {
                // Before the moves, because a volume's own entry would otherwise be renamed and stay a single book. A series
                // that is there keeps its date, because that of one book would give it another place in a sorted library.
                try upsertSeriesRow(series, sourceID: series.sourceID, preserveUpdatedAtOnConflict: true, db: db)
                try upsertCatalog(
                    sourceID: series.sourceID, series: [], volumes: added, editions: [], pruneMissing: false,
                    pruneVolumesOnlyForSeriesIDs: nil, volumeAuthorUpdate: .replace,
                    volumeServerReadStateUpdate: .preserveExisting, db: db
                )
            } else if ofLiveSource, let coverURL = series.coverURL {
                try db.execute(
                    sql: "UPDATE series SET coverURL = :cover WHERE id = :id AND coverURL IS NOT :cover",
                    arguments: ["cover": files.storedURLString(coverURL), "id": series.id]
                )
            }
            if !seriesToEmpty.isEmpty {
                let protectedTargets = try db.directionTargetsOfDownloadsWithoutVolume(sourceID: series.sourceID)
                for id in seriesToEmpty {
                    try db.moveSeries(
                        from: id, to: series.id, sourceID: series.sourceID, protectedTargets: protectedTargets
                    )
                }
            }
            for (present, listed) in saved {
                let moves = seriesToEmpty.contains(present.seriesID)
                let isTakenOver = try takeOver(
                    listed, for: present, moves: moves,
                    isFromItsList: isListOfSeries && present.seriesID == series.id, db: db
                )
                if isTakenOver || moves { changed.insert(present.id) }
            }
            if !added.isEmpty || !seriesToEmpty.isEmpty {
                try Self.recalculateSeriesCounts(seriesID: series.id, db: db)
            }
            return changed
        }
    }

    /// Gives a saved volume the cover and addresses that a list has for it, and the title and number as far as the list
    /// decides them. What the list does not say stays, but for the number of a volume that `moves` into the series of the
    /// list, where all the others have theirs from there. Returns whether that changed anything.
    private func takeOver(
        _ listed: Volume, for present: PresentVolume, moves: Bool, isFromItsList: Bool, db: Database
    ) throws -> Bool {
        let title = isFromItsList || present.isAlone ? listed.title : present.title
        let number: Double? = if moves {
            listed.volumeNumber
        } else if isFromItsList {
            // With a new title the number goes by the list even when that gives none. The one that is saved can be from the
            // title before, in a mixed list.
            listed.volumeNumber ?? (title == present.title ? present.number : nil)
        } else {
            present.number
        }
        let cover = listed.coverURL.map(files.storedURLString) ?? present.cover
        let isRenamed = title != present.title || number != present.number || cover != present.cover
        if isRenamed {
            try db.execute(
                sql: "UPDATE volumes SET title = ?, volumeNumber = ?, coverURL = ? WHERE id = ?",
                arguments: [title, number, cover, present.id]
            )
            // The entry of a single book shows the book, and a series can have the cover of one of its volumes.
            try db.execute(
                sql: "UPDATE series SET title = ? WHERE standaloneVolumeID = ?", arguments: [title, present.id]
            )
            try db.execute(
                sql: """
                UPDATE series SET coverURL = ?
                WHERE id = (SELECT seriesID FROM volumes WHERE id = ?) AND coverURL IS ?
                """,
                arguments: [cover, present.id, present.cover]
            )
        }
        let isAtAnotherAddress = try listed.editions.first.map {
            try takeOverAddresses(of: $0, for: present, db: db)
        } ?? false
        return isRenamed || isAtAnotherAddress
    }

    private func takeOverAddresses(of listed: Edition, for present: PresentVolume, db: Database) throws -> Bool {
        guard let edition = present.edition else {
            var listed = listed
            listed.volumeID = present.id
            try upsertEditions([(present.id, listed)], encoder: JSONEncoder(), db: db)
            return true
        }
        let file = listed.remoteURL.map(files.storedURLString)
        let (stream, manifestURL) = (listed.streamMetadata, listed.streamMetadata?.manifestURL)
        let isAnother = if file == nil, manifestURL == nil {
            // The stream is all that such a list says of where the book is.
            stream != nil && stream != edition.stream
        } else {
            file != nil && file != edition.file || manifestURL != nil && manifestURL != edition.stream?.manifestURL
        }
        // Without another address the stored pages and their count stay. The app can have them from the book's manifest,
        // which says more than a list.
        guard isAnother || listed.id != edition.id else { return false }
        try db.execute(
            sql: """
            UPDATE editions SET id = :new, remoteURL = :file, streamMetadata = :stream,
                pageCount = CASE WHEN :pages > 0 THEN :pages ELSE pageCount END
            WHERE id = :old
            """,
            arguments: [
                "new": listed.id, "file": file, "stream": try stream.map { try JSONEncoder().encode($0) },
                "pages": listed.pageCount, "old": edition.id,
            ]
        )
        return true
    }
}

/// What the library has of a volume that a list names.
private struct PresentVolume {
    struct Address {
        let id: String
        let file: String?
        let stream: OPDSStreamMetadata?
    }

    let id: String
    let seriesID: String
    /// Whether its series is the entry of this single book.
    let isAlone: Bool
    let title: String
    let number: Double?
    let cover: String?
    let edition: Address?

    static func fetch(id: String, db: Database) throws -> PresentVolume? {
        let row = try Row.fetchOne(
            db.cachedStatement(sql: """
            SELECT volumes.seriesID, volumes.title, volumes.volumeNumber, volumes.coverURL,
                series.standaloneVolumeID IS volumes.id AS isAlone,
                editions.id AS editionID, editions.remoteURL, editions.streamMetadata
            FROM volumes
            LEFT JOIN series ON series.id = volumes.seriesID
            LEFT JOIN editions ON editions.volumeID = volumes.id AND editions.editionKey = 'default'
            WHERE volumes.id = ?
            """),
            arguments: [id]
        )
        return row.map { row in
            PresentVolume(
                id: id, seriesID: row["seriesID"], isAlone: row["isAlone"], title: row["title"],
                number: row["volumeNumber"], cover: row["coverURL"],
                edition: (row["editionID"] as String?).map { editionID in
                    let stream: Data? = row["streamMetadata"]
                    return Address(
                        id: editionID, file: row["remoteURL"],
                        stream: stream.flatMap { try? JSONDecoder().decode(OPDSStreamMetadata.self, from: $0) }
                    )
                }
            )
        }
    }
}
