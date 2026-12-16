import Foundation
import ImageIO
import ZIPFoundation

public enum ArchiveReaderError: Error, Sendable, Equatable {
    case pageIndexOutOfBounds(index: Int, pageCount: Int)
}

/// Random-access reader for local CBZ/ZIP comic archives.
public actor CBZArchiveReader: PageProvider {
    private static let maxPreallocationBytes = 16 * 1024 * 1024

    public nonisolated let pageCount: Int
    public nonisolated let pagePaths: [String]

    private let archive: Archive
    private let entries: [Entry]

    public init(fileURL: URL, listing: ArchivePageListing) throws {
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
        var data = Data()
        if entry.uncompressedSize > 0 {
            let capped = min(entry.uncompressedSize, UInt64(Self.maxPreallocationBytes))
            data.reserveCapacity(Int(capped))
        }

        _ = try archive.extract(entry) { chunk in
            data.append(chunk)
        }
        return data
    }
}
