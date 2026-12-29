import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import ZIPFoundation
@testable import ArchiveReader

struct ArchiveReaderTests {
    @Test func testNaturalSortingAndJunkFiltering() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cbzURL = tempDir.appendingPathComponent("manga.cbz")
        try makeZIP(
            at: cbzURL,
            directories: ["ch1/", "ch1/sub.jpg/"],
            entries: [
                ("ch1/page10.jpg", Data("page10-bytes".utf8)),
                ("ch1/page2.jpg", Data("page2-bytes".utf8)),
                ("ch1/page1.png", Data("page1-bytes".utf8)),
                ("__MACOSX/._page1.jpg", Data("resource-fork".utf8)),
                (".DS_Store", Data("ds-store".utf8)),
                ("ch1/.hidden.jpg", Data("hidden-dotfile".utf8)),
                ("ComicInfo.xml", Data("<ComicInfo />".utf8)),
            ]
        )

        let reader = try CBZArchiveReader(fileURL: cbzURL, listing: .server)
        #expect(reader.pageCount == 3)
        #expect(reader.pagePaths == ["ch1/page1.png", "ch1/page2.jpg", "ch1/page10.jpg"])

        let first = try await reader.pageData(at: 0)
        let second = try await reader.pageData(at: 1)
        let third = try await reader.pageData(at: 2)
        #expect(first == Data("page1-bytes".utf8))
        #expect(second == Data("page2-bytes".utf8))
        #expect(third == Data("page10-bytes".utf8))
    }

    @Test func testRandomAccessPageDataExtraction() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cbzURL = tempDir.appendingPathComponent("random.cbz")
        let expectedPage2 = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])
        try makeZIP(
            at: cbzURL,
            entries: [
                ("001.jpg", Data("first".utf8)),
                ("002.webp", Data("second".utf8)),
                ("003.jpeg", expectedPage2),
                ("004.avif", Data("fourth".utf8)),
            ]
        )

        let reader = try CBZArchiveReader(fileURL: cbzURL, listing: .server)
        #expect(reader.pageCount == 4)

        let extracted = try await reader.pageData(at: 2)
        #expect(extracted == expectedPage2)

        await #expect(throws: Error.self) {
            _ = try await reader.pageData(at: 99)
        }
        await #expect(throws: Error.self) {
            _ = try await reader.pageData(at: -1)
        }
    }

    @Test func testPagePastTheSizeLimitIsRefused() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cbzURL = tempDir.appendingPathComponent("large.cbz")
        let atLimit = Data("12345678".utf8)
        try makeZIP(
            at: cbzURL,
            entries: [
                ("001.jpg", atLimit),
                ("002.jpg", Data("123456789".utf8)),
            ]
        )

        let reader = try CBZArchiveReader(fileURL: cbzURL, listing: .server, maxPageBytes: 8)
        #expect(reader.pageCount == 2)

        let extracted = try await reader.pageData(at: 0)
        #expect(extracted == atLimit)

        await #expect(throws: ArchiveReaderError.pageTooLarge(index: 1, limitBytes: 8)) {
            _ = try await reader.pageData(at: 1)
        }
    }

    @Test("A page is refused by what it holds as well as by the size the archive states for it", arguments: [
        (bytes: 1_000, stated: 4), (bytes: 4, stated: 1_000),
    ])
    func testPageWithAWrongStatedSizeIsRefused(bytes: Int, stated: UInt32) async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cbzURL = tempDir.appendingPathComponent("wrong-size.cbz")
        try writeDeflatedZIP(at: cbzURL, entries: [("001.jpg", Data(count: bytes))])
        try stateSize(stated, of: "001.jpg", in: cbzURL)

        let reader = try CBZArchiveReader(fileURL: cbzURL, listing: .server, maxPageBytes: 8)
        await #expect(throws: ArchiveReaderError.pageTooLarge(index: 0, limitBytes: 8)) {
            _ = try await reader.pageData(at: 0)
        }
    }

    @Test func testZIPVerifierRejectsHTMLBody() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let htmlURL = tempDir.appendingPathComponent("unauthorized.cbz")
        try Data("<html>401 Unauthorized</html>".utf8).write(to: htmlURL)
        #expect(ZIPVerifier.isValidZIPHeader(at: htmlURL) == false)

        let fakePKURL = tempDir.appendingPathComponent("truncated-pk.cbz")
        try Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x00]).write(to: fakePKURL)
        #expect(ZIPVerifier.isValidZIPHeader(at: fakePKURL) == false)

        #expect(throws: Error.self) {
            _ = try CBZArchiveReader(fileURL: htmlURL, listing: .server)
        }

        let missingURL = tempDir.appendingPathComponent("missing.cbz")
        #expect(ZIPVerifier.isValidZIPHeader(at: missingURL) == false)

        let validURL = tempDir.appendingPathComponent("valid.cbz")
        try makeZIP(at: validURL, entries: [("001.png", Data("png".utf8))])
        #expect(ZIPVerifier.isValidZIPHeader(at: validURL) == true)
    }

    @Test func testPageDimensionsAndInvalidImageReturnsNil() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngData = try makePNGData(width: 24, height: 36)
        let cbzURL = tempDir.appendingPathComponent("dimensions.cbz")
        try makeZIP(
            at: cbzURL,
            entries: [
                ("01.png", pngData),
                ("02.jpg", Data("not-an-image".utf8)),
            ]
        )

        let reader = try CBZArchiveReader(fileURL: cbzURL, listing: .server)
        let dims0 = try await reader.pageDimensions(at: 0)
        #expect(dims0?.width == 24)
        #expect(dims0?.height == 36)

        let dims1 = try await reader.pageDimensions(at: 1)
        #expect(dims1 == nil)
    }

    @Test func testSupportedImageExtensionsAndConcurrentReads() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let extensions = ["jpg", "jpeg", "png", "webp", "gif", "bmp", "avif", "tif", "tiff", "jxl"]
        let entries = extensions.enumerated().map { idx, ext in
            ("page_\(idx + 1).\(ext.uppercased())", Data("payload-\(idx)".utf8))
        }
        let cbzURL = tempDir.appendingPathComponent("formats.cbz")
        try makeZIP(at: cbzURL, entries: entries)

        let reader = try CBZArchiveReader(fileURL: cbzURL, listing: .server)
        #expect(reader.pageCount == extensions.count)

        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for idx in 0..<reader.pageCount {
                group.addTask {
                    let data = try await reader.pageData(at: idx)
                    return (idx, data)
                }
            }
            for try await (idx, data) in group {
                #expect(data == Data("payload-\(idx)".utf8))
            }
        }
    }

    private struct ArchivePagesContract: Decodable {
        struct PagePath: Decodable {
            let path: String
            let isPage: Bool
        }
        struct NameList: Decodable {
            let name: String
            let names: [String]
        }
        let imageExtensions: [String]
        let pagePaths: [PagePath]
        let naturalOrder: [NameList]
        let archiveOrder: [NameList]
    }

    @Test func testPageListMatchesServerContract() async throws {
        let contract = try loadArchiveContract("archive-pages", as: ArchivePagesContract.self)
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Every contract path through a real archive, so the reader's filter and sort are the ones tested.
        let pageCases = contract.pagePaths
        let cbzURL = tempDir.appendingPathComponent("pages.cbz")
        try makeZIP(at: cbzURL, entries: pageCases.map { ($0.path, Data($0.path.utf8)) })
        let reader = try CBZArchiveReader(fileURL: cbzURL, listing: .server)
        let expectedPages = Set(pageCases.filter(\.isPage).map(\.path))
        #expect(Set(reader.pagePaths) == expectedPages)

        let sorted = contract.naturalOrder.map { (name: $0.name, stored: Array($0.names.reversed()), listed: $0.names) }
        let tied = contract.archiveOrder.flatMap { order in
            [order.names, order.names.reversed()].map { (name: order.name, stored: $0, listed: $0) }
        }
        for (index, order) in (sorted + tied).enumerated() {
            let url = tempDir.appendingPathComponent("order-\(index).cbz")
            try makeZIP(at: url, entries: order.stored.map { ($0, Data($0.utf8)) })
            let ordered = try CBZArchiveReader(fileURL: url, listing: .server)
            let pages = order.listed.filter { ArchivePageRules.isPagePath($0, listing: .server) }
            #expect(ordered.pagePaths == pages, "\(order.name)")
        }
    }

    @Test func testPagePathRulesMatchContract() throws {
        let contract = try loadArchiveContract("archive-pages", as: ArchivePagesContract.self)
        #expect(ArchivePageRules.serverImageExtensions == Set(contract.imageExtensions))
        for item in contract.pagePaths {
            #expect(ArchivePageRules.isPagePath(item.path, listing: .server) == item.isPage, "\(item.path)")
        }
        for order in contract.naturalOrder {
            let sorted = ArchivePageRules.sortedNaturally(order.names.reversed(), path: { $0 })
            #expect(sorted == order.names, "\(order.name)")
        }
        for order in contract.archiveOrder {
            for names in [order.names, order.names.reversed()] {
                #expect(ArchivePageRules.sortedNaturally(names, path: { $0 }) == names, "\(order.name)")
            }
        }
    }

    @Test func testSortingReadsEachNameOnce() {
        let names = (0..<200).map { "Series v\($0 % 7)/page \($0 * 37 % 200).jpg" }
        var reads = 0
        _ = ArchivePageRules.sortedNaturally(names, path: { name in
            reads += 1
            return name
        })
        #expect(reads == names.count)
    }

    @Test func testHEICPagesAreLeftOutOnlyOfAServersList() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mixed = tempDir.appendingPathComponent("mixed.cbz")
        try makeZIP(at: mixed, entries: ["001.jpg", "002.heic", "003.jpg"].map { ($0, Data($0.utf8)) })
        #expect(try CBZArchiveReader(fileURL: mixed, listing: .server).pagePaths == ["001.jpg", "003.jpg"])
        #expect(try CBZArchiveReader(fileURL: mixed, listing: .device).pagePaths == ["001.jpg", "002.heic", "003.jpg"])

        let heicOnly = tempDir.appendingPathComponent("heic.cbz")
        try makeZIP(at: heicOnly, entries: ["001.heic", "002.HEIC", "._003.heic"].map { ($0, Data($0.utf8)) })
        #expect(try CBZArchiveReader(fileURL: heicOnly, listing: .server).pagePaths == [])
        #expect(try CBZArchiveReader(fileURL: heicOnly, listing: .device).pagePaths == ["001.heic", "002.HEIC"])
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-archive-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeZIP(at url: URL, directories: [String] = [], entries: [(String, Data)]) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for dir in directories {
            try archive.addEntry(with: dir, type: .directory, uncompressedSize: Int64(0), provider: { _, _ in Data() })
        }
        for (path, data) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                provider: { position, size in
                    let start = Int(position)
                    let end = start + size
                    return data.subdata(in: start..<end)
                }
            )
        }
    }

    private func makePNGData(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ),
        let image = context.makeImage()
        else {
            throw ArchiveTestError.imageCreationFailed
        }

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw ArchiveTestError.imageCreationFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ArchiveTestError.imageCreationFailed
        }
        return mutableData as Data
    }

    private enum ArchiveTestError: Error {
        case imageCreationFailed
    }
}

/// Writes a ZIP whose entries are compressed, so that what comes out does not depend on their stated size.
func writeDeflatedZIP(at url: URL, entries: [(String, Data)]) throws {
    let archive = try Archive(url: url, accessMode: .create)
    for (path, data) in entries {
        try archive.addEntry(
            with: path,
            type: .file,
            uncompressedSize: Int64(data.count),
            compressionMethod: .deflate,
            provider: { position, size in data.subdata(in: Int(position)..<(Int(position) + size)) }
        )
    }
}

/// Overwrites the uncompressed size that a ZIP states for one entry, in its central directory and before its data.
func stateSize(_ size: UInt32, of path: String, in url: URL) throws {
    var bytes = try Data(contentsOf: url)
    let headers: [(signature: [UInt8], size: Int, name: Int)] = [
        ([0x50, 0x4B, 0x01, 0x02], 24, 46), ([0x50, 0x4B, 0x03, 0x04], 22, 30),
    ]
    for header in headers {
        var start = bytes.startIndex
        var isFound = false
        while !isFound, let found = bytes.range(of: Data(header.signature), in: start..<bytes.endIndex) {
            let name = found.lowerBound + header.name
            isFound = bytes[name...].starts(with: path.utf8)
            if isFound {
                let field = found.lowerBound + header.size
                bytes.replaceSubrange(field..<(field + 4), with: withUnsafeBytes(of: size.littleEndian, Array.init))
            }
            start = found.upperBound
        }
        try #require(isFound)
    }
    try bytes.write(to: url)
}
