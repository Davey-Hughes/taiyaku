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
}
