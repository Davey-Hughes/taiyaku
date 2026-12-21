import CoreModels
import Foundation
import os
import Storage

/// What became of each file in one import.
public struct LocalImportReport: Sendable, Equatable {
    public struct Failure: Sendable, Equatable {
        public let fileName: String
        public let reason: String
    }

    public enum Outcome: Sendable {
        case complete, nothingNew, someFailed, nothingImported
    }

    private static let log = Logger(subsystem: "dev.taiyaku", category: "LocalImport")
    /// How many files a list names before it counts the rest.
    private static let namedFileLimit = 3

    public internal(set) var importedCount = 0
    public internal(set) var alreadyImported: [String] = []
    public internal(set) var failures: [Failure] = []
    /// The library's own copy of each file that the report says is in Local Imports.
    var copies: [URL] = []

    public var outcome: Outcome {
        if failures.isEmpty {
            return importedCount > 0 ? .complete : .nothingNew
        }
        return importedCount > 0 ? .someFailed : .nothingImported
    }

    /// The outcome as a heading.
    public var title: String {
        switch outcome {
        case .complete: return "Import Complete"
        case .nothingNew: return "Nothing New to Import"
        case .someFailed: return "Some Files Were Not Imported"
        case .nothingImported: return "No Files Were Imported"
        }
    }

    /// The outcome in words: how many files went in, and the name of each one that did not with its reason.
    public var summary: String {
        let total = importedCount + alreadyImported.count + failures.count
        var paragraphs: [String] = []
        if importedCount == total {
            paragraphs.append("Imported \(Self.files(total)) into Local Imports.")
        } else if importedCount > 0 {
            paragraphs.append("Imported \(importedCount) of \(Self.files(total)) into Local Imports.")
        }
        if !failures.isEmpty {
            paragraphs.append(Self.list("Not imported:", failures.map { failure in
                failure.reason.contains(failure.fileName) ? failure.reason : "“\(failure.fileName)”: \(failure.reason)"
            }))
        }
        if !alreadyImported.isEmpty {
            paragraphs.append(Self.list("Already in Local Imports:", alreadyImported.map { "“\($0)”" }))
        }
        return paragraphs.joined(separator: "\n\n")
    }

    /// What VoiceOver is told when the result appears. `nil` when files failed: the alert says it then.
    public var announcement: String? {
        failures.isEmpty ? title : nil
    }

    /// Whether the library still has every file that the report says is in Local Imports.
    var isCurrent: Bool {
        copies.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Records that `fileName` did not go in. The error itself goes to `log`.
    mutating func addFailure(
        of fileName: String,
        error: any Error,
        log: (_ fileName: String, _ error: any Error) -> Void = LocalImportReport.logFailure
    ) {
        log(fileName, error)
        failures.append(Failure(fileName: fileName, reason: Self.reason(for: error)))
    }

    private static func logFailure(of fileName: String, error: any Error) {
        let details = error as NSError
        log.error("""
            Import failed: \(details.domain, privacy: .public) \(details.code, privacy: .public), \
            \(fileName, privacy: .private): \(String(describing: error), privacy: .private)
            """)
    }

    /// Why `error` kept a file out, as something the person can act on.
    static func reason(for error: any Error) -> String {
        if case AppEnvironmentError.unsupportedLocalArchive = error {
            return error.localizedDescription
        }
        let outOfSpace = "There is not enough free space. Free some up, then choose it again."
        if let failure = DatabaseFailure(error) {
            switch failure {
            case .diskFull: return outOfSpace
            case .other: return "It could not be saved to Local Imports. Close and reopen the app, then choose it again."
            }
        }
        for error in sequence(first: error as NSError, next: { $0.userInfo[NSUnderlyingErrorKey] as? NSError }) {
            switch (error.domain, error.code) {
            case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError), (NSPOSIXErrorDomain, Int(ENOSPC)):
                return outOfSpace
            case (NSCocoaErrorDomain, NSFileReadNoPermissionError), (NSCocoaErrorDomain, NSFileWriteNoPermissionError),
                 (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)):
                return "The app is not allowed to open it. Copy it to another place in Files, then choose the copy."
            case (NSCocoaErrorDomain, NSFileNoSuchFileError), (NSCocoaErrorDomain, NSFileReadNoSuchFileError),
                 (NSPOSIXErrorDomain, Int(ENOENT)):
                return "It is no longer where it was. Find it in Files, then choose it again."
            default:
                continue
            }
        }
        return "It could not be copied into Local Imports. Check that it opens in Files, then choose it again."
    }

    private static func list(_ heading: String, _ items: [String]) -> String {
        let rest = items.count - namedFileLimit
        let lines = [heading] + items.prefix(namedFileLimit) + (rest > 0 ? ["and \(rest) more"] : [])
        return lines.joined(separator: "\n")
    }

    private static func files(_ count: Int) -> String {
        "\(count) \(count == 1 ? "file" : "files")"
    }
}

/// Finds the copy the local library already holds of a file chosen for import: one with the very same bytes.
///
/// The length and a few samples tell most files apart without reading them whole. They cannot show that two
/// files are the same: a damaged archive has the length of its repaired version, and the same directory.
struct ImportedCopyIndex: Sendable {
    private static let unsampledLimit = 4 << 20
    private static let tailLength = 512 << 10
    private static let sampleLength = 64 << 10
    private static let sampleCount = 16
    private static let chunkLength = 1 << 20

    private var archivesByLength: [Int: [URL]] = [:]

    /// Indexes the imports in a source's directory, which holds one directory per import.
    init(directory: URL) {
        let imports = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for directory in imports {
            for name in ["default.cbz", "default.epub"] {
                add(directory.appendingPathComponent(name, isDirectory: false))
            }
        }
    }

    mutating func add(_ archive: URL) {
        guard let length = Self.length(of: archive) else { return }
        archivesByLength[length, default: []].append(archive)
    }

    /// The copy of `file` among the archives that `isCandidate` accepts, which is asked before any is read.
    ///
    /// Runs off the caller's actor, and throws `CancellationError` when its task is cancelled. A file that
    /// cannot be read counts as having no copy, so that it is imported or reported and never passed over.
    func copy(of file: URL, where isCandidate: @Sendable (URL) -> Bool) async throws -> URL? {
        guard let length = Self.length(of: file), let archives = archivesByLength[length] else { return nil }
        return try archives.first { try isCandidate($0) && Self.contentsMatch($0, file, length: length) }
    }

    /// The parts to compare before the whole of a file of `length` bytes; none when it is short. The end is
    /// always one of them: a ZIP archive keeps its directory there, which lists the checksum of each page.
    static func sampledRanges(length: Int) -> [Range<Int>] {
        guard length > unsampledLimit else { return [] }
        let tail = length - tailLength
        let step = (tail - sampleLength) / (sampleCount - 1)
        return (0..<sampleCount).map { $0 * step..<$0 * step + sampleLength } + [tail..<length]
    }

    private static func length(of file: URL) -> Int? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        return (attributes?[.size] as? NSNumber)?.intValue
    }

    private static func contentsMatch(_ lhs: URL, _ rhs: URL, length: Int) throws -> Bool {
        guard let left = try? FileHandle(forReadingFrom: lhs),
              let right = try? FileHandle(forReadingFrom: rhs)
        else {
            return false
        }
        defer {
            try? left.close()
            try? right.close()
        }
        let chunks = stride(from: 0, to: length, by: chunkLength).lazy.map { $0..<min($0 + chunkLength, length) }
        for range in sampledRanges(length: length) + chunks {
            try Task.checkCancellation()
            // Each chunk is let go before the next is read, or a large archive would end up in memory whole.
            let isSame = autoreleasepool {
                guard let expected = bytes(range, of: left), let found = bytes(range, of: right) else { return false }
                return expected.count == range.count && expected == found
            }
            guard isSame else { return false }
        }
        return true
    }

    private static func bytes(_ range: Range<Int>, of handle: FileHandle) -> Data? {
        do {
            try handle.seek(toOffset: UInt64(range.lowerBound))
            return try handle.read(upToCount: range.count) ?? Data()
        } catch {
            return nil
        }
    }
}

/// Result of deleting one or more local imports from storage and disk.
public struct LocalImportDeletionResult: Sendable, Equatable {
    public let deletedVolumeIDs: Set<String>
    public let deletedSeriesIDs: Set<String>
    public let demotedSeriesIDs: Set<String>
    public let deletedSourceID: String?

    public init(
        deletedVolumeIDs: Set<String> = [],
        deletedSeriesIDs: Set<String> = [],
        demotedSeriesIDs: Set<String> = [],
        deletedSourceID: String? = nil
    ) {
        self.deletedVolumeIDs = deletedVolumeIDs
        self.deletedSeriesIDs = deletedSeriesIDs
        self.demotedSeriesIDs = demotedSeriesIDs
        self.deletedSourceID = deletedSourceID
    }
}

/// Shared confirmation alert model and copy for all local-import deletion surfaces.
public enum LocalImportDeleteConfirmation: Sendable, Equatable {
    case volume(id: String, title: String)
    case series(id: String, title: String, fileCount: Int)
    case selectedVolumes(ids: [String])
    case selectedSeries(ids: [String], fileCount: Int)

    public var title: String {
        switch self {
        case .volume(_, let title), .series(_, let title, _):
            return "Delete “\(title)”?"
        case .selectedVolumes(let ids):
            return ids.count == 1 ? "Delete 1 Local Import?" : "Delete \(ids.count) Local Imports?"
        case .selectedSeries(let ids, let fileCount):
            let count = ids.count == 1 ? max(1, fileCount) : ids.count
            return count == 1 ? "Delete 1 Local Import?" : "Delete \(count) Local Imports?"
        }
    }

    public var message: String {
        switch self {
        case .volume:
            return Self.copyMessage(fileCount: 1)
        case .series(_, _, let fileCount):
            return Self.copyMessage(fileCount: fileCount)
        case .selectedVolumes(let ids):
            return Self.copyMessage(fileCount: ids.count)
        case .selectedSeries(_, let fileCount):
            return Self.copyMessage(fileCount: fileCount)
        }
    }

    public var actionTitle: String {
        "Delete"
    }

    private static func copyMessage(fileCount: Int) -> String {
        if fileCount <= 1 {
            return "Removes only Taiyaku’s copy and its reading progress. The original file stays untouched."
        }
        return "Removes only Taiyaku’s copies (\(fileCount) files) and their reading progress. The original files stay untouched."
    }
}

/// A single local import volume paired with its parent series and on-disk byte size.
public struct LocalImportItem: Identifiable, Sendable, Equatable {
    public var id: String { volume.id }
    public let volume: Volume
    public let series: Series
    public let byteSize: Int64

    public init(volume: Volume, series: Series, byteSize: Int64) {
        self.volume = volume
        self.series = series
        self.byteSize = byteSize
    }
}

/// A multi-volume local series group with its member items and combined byte size.
public struct LocalImportSeriesGroup: Identifiable, Sendable, Equatable {
    public var id: String { series.id }
    public let series: Series
    public let items: [LocalImportItem]
    public let totalBytes: Int64

    public init(series: Series, items: [LocalImportItem]) {
        self.series = series
        self.items = items
        self.totalBytes = items.reduce(0) { $0 + $1.byteSize }
    }
}

/// Grouped inventory of local imports for storage reporting and management lists.
public struct LocalImportInventory: Sendable, Equatable {
    public let seriesGroups: [LocalImportSeriesGroup]
    public let standaloneItems: [LocalImportItem]
    public let totalVolumeCount: Int
    public let totalBytes: Int64

    public var allVolumeIDs: [String] {
        seriesGroups.flatMap { $0.items.map(\.id) } + standaloneItems.map(\.id)
    }

    public var isEmpty: Bool {
        totalVolumeCount == 0
    }

    public init(
        seriesGroups: [LocalImportSeriesGroup] = [],
        standaloneItems: [LocalImportItem] = [],
        totalVolumeCount: Int = 0,
        totalBytes: Int64 = 0
    ) {
        self.seriesGroups = seriesGroups
        self.standaloneItems = standaloneItems
        self.totalVolumeCount = totalVolumeCount
        self.totalBytes = totalBytes
    }

    /// Separates multi-volume series (`items.count >= 2`) from standalone single-volume items.
    public static func build(
        series: [Series],
        volumesBySeriesID: [String: [Volume]],
        byteSize: (Volume) -> Int64
    ) -> LocalImportInventory {
        var groups: [LocalImportSeriesGroup] = []
        var standalone: [LocalImportItem] = []
        var totalCount = 0
        var totalBytes: Int64 = 0

        for entry in series {
            let volumes = volumesBySeriesID[entry.id] ?? []
            guard !volumes.isEmpty else { continue }
            let items = volumes.map { volume in
                LocalImportItem(volume: volume, series: entry, byteSize: max(0, byteSize(volume)))
            }
            totalCount += items.count
            totalBytes += items.reduce(Int64(0)) { $0 + $1.byteSize }

            if items.count >= 2 {
                groups.append(LocalImportSeriesGroup(series: entry, items: items))
            } else {
                standalone.append(contentsOf: items)
            }
        }

        return LocalImportInventory(
            seriesGroups: groups,
            standaloneItems: standalone,
            totalVolumeCount: totalCount,
            totalBytes: totalBytes
        )
    }

    /// Sums regular file sizes directly inside a single volume's import directory.
    nonisolated static func directoryByteSize(at directory: URL) -> Int64 {
        let fm = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for entry in entries {
            guard let values = try? entry.resourceValues(forKeys: resourceKeys),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else {
                continue
            }
            total += Int64(size)
        }
        return total
    }
}
