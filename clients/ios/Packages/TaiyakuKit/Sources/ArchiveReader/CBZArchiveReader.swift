import Foundation
import ImageIO
import ZIPFoundation

public enum ArchiveReaderError: Error, Sendable, Equatable {
    case pageIndexOutOfBounds(index: Int, pageCount: Int)
}

/// Random-access reader for local CBZ/ZIP comic archives.
public actor CBZArchiveReader: PageProvider {
    private static let supportedImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "jxl", "gif", "heic",
    ]
    private static let maxPreallocationBytes = 16 * 1024 * 1024

    public nonisolated let pageCount: Int
    public nonisolated let pagePaths: [String]

    private let archive: Archive
    private let entries: [Entry]

    public init(fileURL: URL) throws {
        let archive = try Archive(url: fileURL, accessMode: .read)
        let imageEntries = archive
            .filter(Self.isSupportedPageEntry)
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        self.archive = archive
        self.entries = imageEntries
        self.pagePaths = imageEntries.map(\.path)
        self.pageCount = imageEntries.count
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

    private static func isSupportedPageEntry(_ entry: Entry) -> Bool {
        guard entry.type == .file else {
            return false
        }

        let path = entry.path
        if path.contains("__MACOSX/") {
            return false
        }

        let filename = (path as NSString).lastPathComponent
        if filename.hasPrefix(".") {
            return false
        }

        let ext = (filename as NSString).pathExtension.lowercased()
        return supportedImageExtensions.contains(ext)
    }
}
