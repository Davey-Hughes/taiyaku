import Foundation
import Testing
import ZIPFoundation
@testable import ArchiveReader

/// A ZIP of stored entries written byte by byte, for the names and header fields that
/// ZIPFoundation's writer does not produce.
struct RawZIP {
    struct Item {
        var name: [UInt8]
        var data: Data
        var flags: UInt16
        var method: UInt16
        var madeBy: UInt16
        var attributes: UInt32
        var extra: [UInt8]

        init(
            _ name: some Sequence<UInt8>,
            data: String = "",
            flags: UInt16 = 0,
            method: UInt16 = 0,
            madeBy: UInt16 = 3 << 8,
            attributes: UInt32 = 0o100644 << 16,
            extra: [UInt8] = []
        ) {
            self.name = Array(name)
            self.data = Data(data.utf8)
            self.flags = flags
            self.method = method
            self.madeBy = madeBy
            self.attributes = attributes
            self.extra = extra
        }
    }

    var items: [Item]
    var comment: [UInt8] = []
    var isZIP64 = false

    func write(to url: URL) throws {
        var file: [UInt8] = []
        var directory: [UInt8] = []
        for item in items {
            let offset = UInt32(file.count)
            let shared = le(item.flags) + le(item.method) + le(UInt32(0)) + le(item.data.crc32(checksum: 0))
                + le(UInt32(item.data.count)) + le(UInt32(item.data.count)) + le(UInt16(item.name.count))
            file += le(UInt32(0x0403_4B50)) + le(UInt16(20)) + shared + le(UInt16(0)) + item.name + item.data
            directory += le(UInt32(0x0201_4B50)) + le(item.madeBy) + le(UInt16(20)) + shared
                + le(UInt16(item.extra.count)) + le(UInt16(0)) + le(UInt16(0)) + le(UInt16(0))
                + le(item.attributes) + le(offset) + item.name + item.extra
        }
        let start = file.count
        file += directory
        if isZIP64 {
            let record = file.count
            file += le(UInt32(0x0606_4B50)) + le(UInt64(44)) + le(UInt16(45)) + le(UInt16(45)) + le(UInt64(0))
                + le(UInt64(items.count)) + le(UInt64(items.count)) + le(UInt64(directory.count)) + le(UInt64(start))
            file += le(UInt32(0x0706_4B50)) + le(UInt32(0)) + le(UInt64(record)) + le(UInt32(1))
        }
        let count = isZIP64 ? UInt16.max : UInt16(items.count)
        file += le(UInt32(0x0605_4B50)) + le(UInt32(0)) + le(count) + le(count)
            + le(isZIP64 ? UInt32.max : UInt32(directory.count)) + le(isZIP64 ? UInt32.max : UInt32(start))
            + le(UInt16(comment.count)) + comment
        try Data(file).write(to: url)
    }

    /// An Info-ZIP Unicode Path extra field giving `content` as the real name of `name`.
    static func unicodePath(
        _ content: some Sequence<UInt8>,
        for name: some Sequence<UInt8>,
        version: UInt8 = 1
    ) -> [UInt8] {
        let body = [version] + le(Data(name).crc32(checksum: 0)) + Array(content)
        return le(UInt16(0x7075)) + le(UInt16(body.count)) + body
    }
}

private func le<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian, Array.init)
}

struct ArchiveDirectoryTests {
    @Test func testNamesReadAsUTF8ElseCodePage437WhateverTheFlagSays() async throws {
        try await withArchive([
            .init("001 é.jpg".utf8, data: "utf8"),
            .init("002 ".utf8 + [0x82, 0x74, 0x82] + ".jpg".utf8, data: "cp437"),
            .init("003 ".utf8 + [0x82, 0x74, 0x82] + ".jpg".utf8, data: "flagged", flags: 0x800),
            .init("004.jpg".utf8, data: "ascii"),
        ]) { reader in
            #expect(reader.pagePaths == ["001 é.jpg", "002 été.jpg", "003 été.jpg", "004.jpg"])
            let texts = try await pageTexts(of: reader)
            #expect(texts == ["utf8", "cp437", "flagged", "ascii"])
        }
    }

    @Test func testRepeatedNameIsOnePageHoldingTheLastEntry() async throws {
        try await withArchive([
            .init("001.jpg".utf8, data: "first"),
            .init("002.jpg".utf8, data: "second"),
            .init("001.jpg".utf8, data: "last"),
        ]) { reader in
            #expect(reader.pagePaths == ["001.jpg", "002.jpg"])
            let texts = try await pageTexts(of: reader)
            #expect(texts == ["last", "second"])
        }
        // The page keeps the place of the name's first entry, which orders names that tie.
        try await withArchive([
            .init("1.jpg".utf8, data: "first"),
            .init("01.jpg".utf8, data: "tie"),
            .init("1.jpg".utf8, data: "last"),
        ]) { reader in
            #expect(reader.pagePaths == ["1.jpg", "01.jpg"])
            let texts = try await pageTexts(of: reader)
            #expect(texts == ["last", "tie"])
        }
        // A name is its bytes: the composed, decomposed and code page 437 forms are three pages.
        try await withArchive([
            .init("\u{E9}.jpg".utf8, data: "composed"),
            .init("e\u{301}.jpg".utf8, data: "decomposed"),
            .init([0x82] + ".jpg".utf8, data: "cp437"),
        ]) { reader in
            let texts = try await pageTexts(of: reader)
            #expect(texts == ["decomposed", "composed", "cp437"])
        }
    }

    @Test func testADeviceListKeepsEveryPageThatSharesAName() async throws {
        let items: [RawZIP.Item] = [
            .init("001.jpg".utf8, data: "first"),
            .init("002.jpg".utf8, data: "second"),
            .init("001.jpg".utf8, data: "last"),
        ]
        try await withArchive(items, listing: .device) { reader in
            #expect(reader.pagePaths == ["001.jpg", "001.jpg", "002.jpg"])
            let texts = try await pageTexts(of: reader)
            #expect(texts == ["first", "last", "second"])
        }
    }

    @Test func testUnicodePathFieldNamesTheEntry() async throws {
        let legacy: [UInt8] = [0x91, 0xE6, 0x31, 0x8F, 0xCD] + ".jpg".utf8
        try await withArchive([
            .init("a.jpg".utf8, data: "z", extra: RawZIP.unicodePath("z.jpg".utf8, for: "a.jpg".utf8)),
            .init("m.jpg".utf8, data: "m"),
            .init(legacy, data: "legacy", extra: RawZIP.unicodePath("第1章.jpg".utf8, for: legacy, version: 9)),
        ]) { reader in
            #expect(reader.pagePaths == ["m.jpg", "z.jpg", "第1章.jpg"])
            let texts = try await pageTexts(of: reader)
            #expect(texts == ["m", "z", "legacy"])
        }
        // A field after another kind counts, and so does the last of two that are valid.
        let timestamp = le(UInt16(0x5455)) + le(UInt16(1)) + [0]
        let twice = RawZIP.unicodePath("b.jpg".utf8, for: "a.jpg".utf8) + RawZIP.unicodePath("c.jpg".utf8, for: "a.jpg".utf8)
        try await withArchive([.init("a.jpg".utf8, extra: timestamp + twice)]) { reader in
            #expect(reader.pagePaths == ["c.jpg"])
        }
    }

    /// An entry can hold a 65,535-byte name and 7,281 fields, so a checksum for each field would make
    /// 477 MB of work out of 128 KB of directory.
    @Test func testANameIsChecksummedOnceForAllItsFields() {
        var checksums = 0
        func checksum() -> UInt32 {
            checksums += 1
            return Data("a.jpg".utf8).crc32(checksum: 0)
        }
        let timestamp = le(UInt16(0x5455)) + le(UInt16(1)) + [0]
        #expect(CentralDirectory.extraFields(timestamp, nameChecksum: checksum()).unicodeName == nil)
        #expect(checksums == 0)

        let fields = (0..<3).flatMap { _ in RawZIP.unicodePath("z.jpg".utf8, for: "another name".utf8) }
            + RawZIP.unicodePath("b.jpg".utf8, for: "a.jpg".utf8)
            + RawZIP.unicodePath("c.jpg".utf8, for: "a.jpg".utf8)
        #expect(CentralDirectory.extraFields(fields, nameChecksum: checksum()).unicodeName == Array("c.jpg".utf8))
        #expect(checksums == 1)
    }

    @Test func testUnusableUnicodePathFieldLeavesTheHeaderName() async throws {
        let fields: [[UInt8]] = [
            RawZIP.unicodePath("z.jpg".utf8, for: "another name".utf8),
            RawZIP.unicodePath([0x82, 0xFF], for: "a.jpg".utf8),
            le(UInt16(0x7075)) + le(UInt16(4)) + [1, 0, 0, 0],
            le(UInt16(0x7075)) + le(UInt16(60_000)) + [1, 0, 0, 0, 0],
            [0x75, 0x70, 0x01],
        ]
        for field in fields {
            try await withArchive([.init("a.jpg".utf8, extra: field), .init("m.jpg".utf8)]) { reader in
                #expect(reader.pagePaths == ["a.jpg", "m.jpg"], "\(field)")
            }
        }
    }

    @Test func testOnlyEntriesTheServerReadsAsFilesArePages() async throws {
        let readable: [UInt16] = [0, 8, 9, 12, 14, 93, 95, 98, 99]
        for method in (0...100).map(UInt16.init) + [0xFFFF] {
            try await withArchive([.init("1.jpg".utf8, method: method), .init("2.jpg".utf8)]) { reader in
                #expect(reader.pagePaths == (readable.contains(method) ? ["1.jpg", "2.jpg"] : ["2.jpg"]), "\(method)")
            }
        }
        let aes = le(UInt16(0x9901)) + le(UInt16(7)) + [2, 0, 0x41, 0x45, 3, 8, 0]
        try await withArchive([
            .init("aes.jpg".utf8, method: 99, extra: aes),
            .init("dos directory attribute.jpg".utf8, madeBy: 0, attributes: 0x10),
            .init("unix directory mode.jpg".utf8, attributes: 0o040755 << 16),
            .init("unix link.jpg".utf8, attributes: 0o120777 << 16),
            .init("ntfs link.jpg".utf8, madeBy: 10 << 8, attributes: 0o120777 << 16),
            .init("dos high bits.jpg".utf8, madeBy: 0, attributes: 0o120777 << 16),
            .init("directory.jpg/".utf8),
            .init("directory.jpg\\".utf8),
        ]) { reader in
            #expect(reader.pagePaths == ["dos directory attribute.jpg", "dos high bits.jpg", "unix directory mode.jpg"])
        }
    }

    /// No server numbers a device list, so a page that always fails has no place to keep in it.
    @Test func testADeviceListHoldsOnlyEntriesThatLoad() async throws {
        let aes = le(UInt16(0x9901)) + le(UInt16(7)) + [2, 0, 0x41, 0x45, 3, 8, 0]
        try await withArchive([
            .init("aes.jpg".utf8, method: 99, extra: aes),
            .init("bzip2.jpg".utf8, method: 12),
            .init("dos directory attribute.jpg".utf8, madeBy: 0, attributes: 0x10),
            .init("unix directory mode.jpg".utf8, attributes: 0o040755 << 16),
            .init("unix link.jpg".utf8, attributes: 0o120777 << 16),
            .init("all attribute bits.jpg".utf8, data: "loads", attributes: .max),
            .init("plain.jpg".utf8, data: "loads"),
        ], listing: .device) { reader in
            #expect(reader.pagePaths == ["all attribute bits.jpg", "plain.jpg"])
            let texts = try await pageTexts(of: reader)
            #expect(texts == ["loads", "loads"])
        }
    }

    @Test func testADirectoryIsWhatItsNameEndsIn() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("taiyaku-raw-\(UUID().uuidString).cbz")
        defer { try? FileManager.default.removeItem(at: url) }
        try RawZIP(items: [
            .init("OPS/".utf8),
            .init("OPS\\".utf8),
            .init("a".utf8, extra: RawZIP.unicodePath("a/".utf8, for: "a".utf8)),
            .init("b/".utf8, extra: RawZIP.unicodePath("b".utf8, for: "b/".utf8)),
            .init("mode".utf8, attributes: 0o040755 << 16),
        ]).write(to: url)
        let items = try Archive(url: url, accessMode: .read).items()
        #expect(items.map(\.path) == ["OPS/", "OPS\\", "a/", "b", "mode"])
        #expect(items.map(\.isFile) == [false, false, false, true, true])
    }

    @Test func testDirectoryIsFoundBehindACommentAndThroughZIP64() async throws {
        let items = [
            RawZIP.Item("a.jpg".utf8, data: "z", extra: RawZIP.unicodePath("z.jpg".utf8, for: "a.jpg".utf8)),
            RawZIP.Item("m.jpg".utf8, data: "m"),
        ]
        for length in [0, 1, 1_000, 65_535] {
            for isZIP64 in [false, true] {
                let comment = [UInt8](repeating: 0x2E, count: length)
                try await withArchive(items, comment: comment, isZIP64: isZIP64) { reader in
                    #expect(reader.pagePaths == ["m.jpg", "z.jpg"], "comment \(length), ZIP64 \(isZIP64)")
                    let texts = try await pageTexts(of: reader)
                    #expect(texts == ["m", "z"])
                }
            }
        }
    }

    @Test func testAnUnreadableDirectoryLeavesZIPFoundationsAnswers() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("taiyaku-raw-\(UUID().uuidString).cbz")
        defer { try? FileManager.default.removeItem(at: url) }
        for isZIP64 in [false, true] {
            try RawZIP(items: [
                .init("a.jpg".utf8, data: "z", extra: RawZIP.unicodePath("z.jpg".utf8, for: "a.jpg".utf8)),
                .init("m.jpg".utf8, data: "m"),
            ], isZIP64: isZIP64).write(to: url)
            let intact = [UInt8](try Data(contentsOf: url))
            let entries = Array(try Archive(url: url, accessMode: .read))
            #expect(CentralDirectory.headers(of: entries, in: url)?.count == 2)

            // Whatever a damaged byte or a short file says, the answer is nil or one header per entry.
            let damaged = intact.indices.flatMap { index in
                [UInt8(0x00), 0x7F, 0xFF].map { value in
                    var bytes = intact
                    bytes[index] = value
                    return bytes
                }
            } + intact.indices.map { Array(intact[..<$0]) }
            for bytes in damaged {
                try Data(bytes).write(to: url)
                let headers = CentralDirectory.headers(of: entries, in: url)
                #expect(headers == nil || headers?.count == 2)
            }

            // The headers of another archive are not these entries'.
            try RawZIP(items: [.init("b.jpg".utf8), .init("m.jpg".utf8)], isZIP64: isZIP64).write(to: url)
            #expect(CentralDirectory.headers(of: entries, in: url) == nil)

            // ZIPFoundation looks for the end record further back than a ZIP comment can push it.
            try Data(intact + [UInt8](repeating: 0, count: 70_000)).write(to: url)
            #expect(CentralDirectory.headers(of: entries, in: url) == nil)
            #expect(try CBZArchiveReader(fileURL: url, listing: .server).pagePaths == ["a.jpg", "m.jpg"])
        }
    }
}

private func withArchive(
    _ items: [RawZIP.Item],
    comment: [UInt8] = [],
    isZIP64: Bool = false,
    listing: ArchivePageListing = .server,
    _ body: (CBZArchiveReader) async throws -> Void
) async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("taiyaku-raw-\(UUID().uuidString).cbz")
    defer { try? FileManager.default.removeItem(at: url) }
    try RawZIP(items: items, comment: comment, isZIP64: isZIP64).write(to: url)
    try await body(CBZArchiveReader(fileURL: url, listing: listing))
}

private func pageTexts(of reader: CBZArchiveReader) async throws -> [String] {
    var texts: [String] = []
    for index in 0..<reader.pageCount {
        texts.append(String(decoding: try await reader.pageData(at: index), as: UTF8.self))
    }
    return texts
}
