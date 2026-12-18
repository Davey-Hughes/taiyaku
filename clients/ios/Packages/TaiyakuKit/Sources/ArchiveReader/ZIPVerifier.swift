import Foundation
import ZIPFoundation

public enum ZIPVerifier {
    private static let localFileHeaderMagic: [UInt8] = [0x50, 0x4B, 0x03, 0x04]

    /// Returns `true` if `url` starts with the ZIP local file header magic
    /// (`PK\x03\x04`) and its central directory can be opened and read.
    public static func isValidZIPHeader(at url: URL) -> Bool {
        guard url.isFileURL,
              let handle = try? FileHandle(forReadingFrom: url)
        else {
            return false
        }
        defer { try? handle.close() }

        guard let header = try? handle.read(upToCount: localFileHeaderMagic.count),
              header.count == localFileHeaderMagic.count,
              Array(header) == localFileHeaderMagic
        else {
            return false
        }

        do {
            let archive = try Archive(url: url, accessMode: .read)
            return archive.contains { _ in true }
        } catch {
            return false
        }
    }

    /// Returns `true` when `mimeType` is an HTML media type or the file at `fileURL` starts with
    /// an HTML document marker (`<!doctype html` or `<html`, skipping an optional UTF-8 BOM and
    /// ASCII whitespace).
    public static func looksLikeHTML(mimeType: String?, fileURL: URL) -> Bool {
        if let mimeType {
            let mediaType = mimeType
                .split(separator: ";", maxSplits: 1)
                .first
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
            if mediaType == "text/html" || mediaType == "application/xhtml+xml" {
                return true
            }
        }
        guard fileURL.isFileURL,
              let handle = try? FileHandle(forReadingFrom: fileURL)
        else {
            return false
        }
        defer { try? handle.close() }

        guard let prefixData = try? handle.read(upToCount: 512), !prefixData.isEmpty else {
            return false
        }
        var index = prefixData.startIndex
        if prefixData.count >= 3,
           prefixData[index] == 0xEF,
           prefixData[prefixData.index(index, offsetBy: 1)] == 0xBB,
           prefixData[prefixData.index(index, offsetBy: 2)] == 0xBF
        {
            index = prefixData.index(index, offsetBy: 3)
        }
        while index < prefixData.endIndex {
            let byte = prefixData[index]
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                index = prefixData.index(after: index)
                continue
            }
            break
        }
        guard index < prefixData.endIndex else { return false }
        let snippet = String(decoding: prefixData[index...], as: UTF8.self).lowercased()
        return snippet.hasPrefix("<!doctype html") || snippet.hasPrefix("<html")
    }
}
