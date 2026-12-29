import Foundation
import ImageIO
import ZIPFoundation

public enum ArchiveReaderError: Error, Sendable, Equatable {
    case pageIndexOutOfBounds(index: Int, pageCount: Int)
    /// The page would inflate past the reader's limit, by the size the archive declares for it or by what
    /// the inflater went on to produce.
    case pageTooLarge(index: Int, limitBytes: UInt64)
}

/// Random-access reader for local CBZ/ZIP comic archives.
public actor CBZArchiveReader: PageProvider {
    private static let maxPreallocationBytes = 16 * 1024 * 1024
    /// The most one page may inflate to unless the caller says otherwise. It bounds the page's encoded bytes,
    /// not the picture decoded from them. They are held whole in memory, so without a limit a small archive
    /// could inflate until the app runs out of it.
    public static let defaultMaxPageBytes: UInt64 = 256 * 1024 * 1024

    public nonisolated let pageCount: Int
    public nonisolated let pagePaths: [String]

    private let archive: Archive
    private let entries: [Entry]
    private let maxPageBytes: UInt64

    public init(
        fileURL: URL,
        listing: ArchivePageListing,
        maxPageBytes: UInt64 = CBZArchiveReader.defaultMaxPageBytes
    ) throws {
        let archive = try Archive(url: fileURL, accessMode: .read)
        let items = switch listing {
        case .server: archive.items().filter { $0.isFile && $0.isReadable }
        case .device: archive.items(mergingRepeatedNames: false).filter(\.isLoadable)
        }
        let pages = ArchivePageRules.sortedNaturally(
            items.filter { ArchivePageRules.isPagePath($0.path, listing: listing) },
            path: \.path
        )

        self.archive = archive
        self.entries = pages.map(\.entry)
        self.pagePaths = pages.map(\.path)
        self.pageCount = pages.count
        self.maxPageBytes = maxPageBytes
    }

    public func pageData(at index: Int) async throws -> Data {
        try extractPageData(at: index)
    }

    public func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? {
        let data = try extractPageData(at: index)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0,
              height > 0
        else {
            return nil
        }
        return (width: width, height: height)
    }

    private func extractPageData(at index: Int) throws -> Data {
        guard index >= 0 && index < entries.count else {
            throw ArchiveReaderError.pageIndexOutOfBounds(index: index, pageCount: entries.count)
        }

        let entry = entries[index]
        let limit = maxPageBytes
        guard entry.uncompressedSize <= limit else {
            throw ArchiveReaderError.pageTooLarge(index: index, limitBytes: limit)
        }
        var data = Data()
        if entry.uncompressedSize > 0 {
            let capped = min(entry.uncompressedSize, UInt64(Self.maxPreallocationBytes))
            data.reserveCapacity(Int(capped))
        }

        _ = try archive.extract(entry) { chunk in
            // The declared size is the archive's own claim, and the inflater hands over whatever the
            // compressed bytes hold, so the limit is held against what has arrived as well.
            guard UInt64(data.count) + UInt64(chunk.count) <= limit else {
                throw ArchiveReaderError.pageTooLarge(index: index, limitBytes: limit)
            }
            data.append(chunk)
        }
        return data
    }
}
