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

        let reader = try CBZArchiveReader(fileURL: cbzURL)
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
                ("004.heic", Data("fourth".utf8)),
            ]
        )

        let reader = try CBZArchiveReader(fileURL: cbzURL)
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
            _ = try CBZArchiveReader(fileURL: htmlURL)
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

        let reader = try CBZArchiveReader(fileURL: cbzURL)
        let dims0 = try await reader.pageDimensions(at: 0)
        #expect(dims0?.width == 24)
        #expect(dims0?.height == 36)

        let dims1 = try await reader.pageDimensions(at: 1)
        #expect(dims1 == nil)
    }

    @Test func testSupportedImageExtensionsAndConcurrentReads() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let extensions = ["jpg", "jpeg", "png", "webp", "jxl", "gif", "heic"]
        let entries = extensions.enumerated().map { idx, ext in
            ("page_\(idx + 1).\(ext.uppercased())", Data("payload-\(idx)".utf8))
        }
        let cbzURL = tempDir.appendingPathComponent("formats.cbz")
        try makeZIP(at: cbzURL, entries: entries)

        let reader = try CBZArchiveReader(fileURL: cbzURL)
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
