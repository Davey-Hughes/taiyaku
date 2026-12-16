import Foundation
import ZIPFoundation

/// An archive entry under the name, and with the standing, that the server's zip crate gives it.
/// Page numbers and chapter paths cross between the two, so each rule here is that crate's.
struct ArchiveItem {
    let entry: Entry
    let path: String
    /// Neither a directory, which only the name's last byte decides, nor a symbolic link.
    let isFile: Bool
    /// Whether the server can open the entry: it has a decoder for the method, and needs no password.
    let isReadable: Bool
    /// Whether ZIPFoundation can: it has fewer decoders, and gives no bytes for what it takes for a
    /// directory.
    let isLoadable: Bool
}

extension Archive {
    /// The archive's entries in directory order. The server makes one item of a repeated name: it
    /// keeps the place of the name's first entry and holds the last one.
    func items(mergingRepeatedNames: Bool = true) -> [ArchiveItem] {
        let entries = Array(self)
        let headers = CentralDirectory.headers(of: entries, in: url)
        var items: [ArchiveItem] = []
        var places: [[UInt8]: Int] = [:]
        for (index, entry) in entries.enumerated() {
            let header = headers?[index]
            let name = header?.name ?? entry.nameBytes
            let item = ArchiveItem(
                entry: entry,
                path: Entry.decodedName(name),
                isFile: header.map { !$0.isSymbolicLink && name.last != 0x2F && name.last != 0x5C }
                    ?? (entry.type == .file),
                isReadable: header?.isReadable ?? true,
                isLoadable: entry.type == .file && header.map { CompressionMethod(rawValue: $0.method) != nil } ?? true
            )
            if mergingRepeatedNames, let place = places[name] {
                items[place] = item
            } else {
                places[name] = items.count
                items.append(item)
            }
        }
        return items
    }
}

extension Entry {
    private static let codePage437 = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue))
    )

    /// The name as stored. Latin-1 maps every byte to the code point of the same value.
    var nameBytes: [UInt8] {
        path(using: .isoLatin1).unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) }
    }

    /// UTF-8 whenever the bytes are valid UTF-8, otherwise code page 437. The general-purpose UTF-8
    /// flag has no say: many writers store UTF-8 without it, and some set it over other bytes.
    static func decodedName(_ bytes: [UInt8]) -> String {
        let utf8 = String(decoding: bytes, as: UTF8.self)
        if utf8.utf8.elementsEqual(bytes) { return utf8 }
        return String(data: Data(bytes), encoding: codePage437) ?? utf8
    }
}

/// Reads the central-directory fields that ZIPFoundation keeps to itself. The file is untrusted:
/// every read is bounds-checked, and a directory that does not match what ZIPFoundation read gives
/// nil, which leaves the caller with ZIPFoundation's own answers.
enum CentralDirectory {
    struct Header {
        /// From the Info-ZIP Unicode Path field when it applies, otherwise the header's own.
        var name: [UInt8]
        var isSymbolicLink: Bool
        var isReadable: Bool
        var method: UInt16
    }

    /// The methods the server's build of the zip crate decodes. It lists AES (99) without its extra
    /// field too, though such an entry cannot be opened.
    private static let readableMethods: Set<UInt16> = [0, 8, 9, 12, 14, 93, 95, 98, 99]
    private static let endRecordSize = 22
    private static let zip64RecordSize = 56
    private static let zip64LocatorSize = 20
    /// Far above any real archive's directory, and small enough to hold in memory.
    private static let maxDirectorySize: UInt64 = 64 * 1024 * 1024

    /// One header for each of `entries`, which are the directory's first ones in order.
    static func headers(of entries: [Entry], in url: URL) -> [Header]? {
        guard let bytes = directoryBytes(in: url) else { return nil }
        var headers: [Header] = []
        headers.reserveCapacity(entries.count)
        var start = 0
        for entry in entries {
            guard bytes.integer(UInt32.self, at: start) == 0x0201_4B50,
                  let madeBy = bytes.integer(UInt16.self, at: start + 4),
                  let flags = bytes.integer(UInt16.self, at: start + 8),
                  let method = bytes.integer(UInt16.self, at: start + 10),
                  let nameLength = bytes.integer(UInt16.self, at: start + 28),
                  let extraLength = bytes.integer(UInt16.self, at: start + 30),
                  let commentLength = bytes.integer(UInt16.self, at: start + 32),
                  let attributes = bytes.integer(UInt32.self, at: start + 38)
            else { return nil }
            let nameStart = start + 46
            let extraStart = nameStart + Int(nameLength)
            let extraEnd = extraStart + Int(extraLength)
            guard extraEnd <= bytes.count else { return nil }
            let name = Array(bytes[nameStart..<extraStart])
            guard name == entry.nameBytes else { return nil }

            let extra = extraFields(
                Array(bytes[extraStart..<extraEnd]),
                nameChecksum: Data(name).crc32(checksum: 0)
            )
            headers.append(Header(
                name: extra.unicodeName ?? name,
                // The high half is a Unix mode unless the entry was made on DOS.
                isSymbolicLink: madeBy >> 8 != 0 && (attributes >> 16) & 0xA000 == 0xA000,
                isReadable: flags & 1 == 0 && !extra.isAES && readableMethods.contains(method),
                method: method
            ))
            start = extraEnd + Int(commentLength)
        }
        return headers
    }

    /// The last valid Unicode Path field names the entry: its checksum is that of the header's name
    /// and its content is UTF-8. The crate does not look at the field's version. The checksum is taken
    /// once for all the fields: an entry can hold thousands of them and a name of 64 KB.
    static func extraFields(
        _ bytes: [UInt8],
        nameChecksum: @autoclosure () -> UInt32
    ) -> (unicodeName: [UInt8]?, isAES: Bool) {
        lazy var checksum = nameChecksum()
        var unicodeName: [UInt8]?
        var isAES = false
        var start = 0
        while let id = bytes.integer(UInt16.self, at: start), let size = bytes.integer(UInt16.self, at: start + 2) {
            let content = start + 4
            let end = content + Int(size)
            guard end <= bytes.count else { break }
            if id == 0x7075, size >= 5,
               bytes.integer(UInt32.self, at: content + 1) == checksum
            {
                let candidate = Array(bytes[(content + 5)..<end])
                if String(decoding: candidate, as: UTF8.self).utf8.elementsEqual(candidate) {
                    unicodeName = candidate
                }
            } else if id == 0x9901 {
                isAES = true
            }
            start = end
        }
        return (unicodeName, isAES)
    }

    /// The bytes from the directory's start to the record that closes the archive. Both are found
    /// where ZIPFoundation finds them, so that the headers are those of its entries.
    private static func directoryBytes(in url: URL) -> [UInt8]? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let length = try? file.seekToEnd() else { return nil }
        // The end record, its longest comment, and the ZIP64 record and locator ahead of it.
        let longestTail = endRecordSize + Int(UInt16.max) + zip64LocatorSize + zip64RecordSize
        let tailStart = length - min(length, UInt64(longestTail))
        guard let tail = read(file, from: tailStart, to: length) else { return nil }

        var end = tail.count - endRecordSize
        while end >= 0, tail.integer(UInt32.self, at: end) != 0x0605_4B50 { end -= 1 }
        guard end >= 0, let offset = tail.integer(UInt32.self, at: end + 16) else { return nil }
        var start = UInt64(offset)
        let locator = end - zip64LocatorSize
        let record = locator - zip64RecordSize
        if tail.integer(UInt32.self, at: locator) == 0x0706_4B50,
           tail.integer(UInt32.self, at: record) == 0x0606_4B50,
           let offset = tail.integer(UInt64.self, at: record + 48)
        {
            start = offset
        }
        return read(file, from: start, to: tailStart + UInt64(end))
    }

    private static func read(_ file: FileHandle, from start: UInt64, to end: UInt64) -> [UInt8]? {
        guard start <= end, end - start <= maxDirectorySize, (try? file.seek(toOffset: start)) != nil else {
            return nil
        }
        let count = Int(end - start)
        guard let data = try? file.read(upToCount: count), data.count == count else { return nil }
        return [UInt8](data)
    }
}

private extension [UInt8] {
    /// The little-endian integer at `offset`, or nil when it does not lie within the bytes.
    func integer<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T? {
        let size = MemoryLayout<T>.size
        guard offset >= 0, offset <= count - size else { return nil }
        return self[offset..<(offset + size)].reversed().reduce(0) { $0 << 8 | T($1) }
    }
}
