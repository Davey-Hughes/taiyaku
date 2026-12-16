import CryptoKit
import Foundation
import CoreModels

/// The directories the app keeps its own files in, and how the database names the files in them.
///
/// iOS moves the app's container to a new path on an update or a restore. The database and the files
/// move together, so a stored absolute path points nowhere while the file it names is still there.
/// Paths are therefore stored relative to these directories and made absolute when they are read.
/// An absolute path from another container is recognised by the layout the app gives its files. Any
/// other path stays in its row as it is, and is never followed.
public struct AppFileDirectories: Sendable, Equatable {
    /// Scheme of a stored URL whose path is relative to `localLibrary`.
    static let localLibraryScheme = "taiyaku-local"

    private static let localLibraryFileNames: Set<String> = ["default.cbz", "default.epub", "cover.img"]

    public let downloads: URL?
    public let localLibrary: URL?

    public init(downloads: URL? = nil, localLibrary: URL? = nil) {
        self.downloads = downloads
        self.localLibrary = localLibrary
    }

    // MARK: - Downloads

    /// Where a download's archive goes, relative to `downloads`.
    public static func downloadPath(
        sourceID: String,
        volumeID: String,
        editionKey: String,
        fileExtension: String
    ) -> String {
        "\(downloadPathStem(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey)).\(fileExtension)"
    }

    private static func downloadPathStem(sourceID: String, volumeID: String, editionKey: String) -> String {
        [sourceID, volumeID, editionKey].map(sanitizePathComponent).joined(separator: "/")
    }

    /// Sanitizes an arbitrary identifier for safe use as a single path component.
    ///
    /// Safe ASCII strings stay verbatim; whenever sanitization alters `raw` (non-ASCII or special
    /// punctuation), a deterministic 8-hex-character SHA-256 suffix prevents collisions.
    public static func sanitizePathComponent(_ raw: String) -> String {
        var sanitized = String(raw.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            let isAllowed =
                (v >= 0x30 && v <= 0x39) || // 0-9
                (v >= 0x41 && v <= 0x5A) || // A-Z
                (v >= 0x61 && v <= 0x7A) || // a-z
                v == 0x2D || // -
                v == 0x5F || // _
                v == 0x2E    // .
            return isAllowed ? Character(scalar) : "_"
        })
        while sanitized.contains("..") {
            sanitized = sanitized.replacingOccurrences(of: "..", with: "__")
        }
        while sanitized.hasPrefix(".") {
            sanitized = "_" + sanitized.dropFirst()
        }
        if sanitized.isEmpty {
            sanitized = "_"
        }
        if sanitized == raw {
            return sanitized
        }
        let digest = SHA256.hash(data: Data(raw.utf8))
        let suffix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        let prefix = sanitized.count > 180 ? String(sanitized.prefix(180)) : sanitized
        return "\(prefix)-\(suffix)"
    }

    /// Where the archive of a download can be, relative to `downloads`. Its extension says whether it is a comic or a book.
    private static func archivePaths(sourceID: String, volumeID: String, editionKey: String) -> [String] {
        let stem = downloadPathStem(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey)
        return ["\(stem).cbz", "\(stem).epub"]
    }

    /// Which of a download's `archives` a path names, whether relative or written in some container.
    private static func archive(named path: String, among archives: [String], in downloads: URL) -> String? {
        archives.first { path == $0 || path.hasSuffix("/\(downloads.lastPathComponent)/\($0)") }
    }

    /// The form of a download's path to store: relative when the file is the archive of that download.
    func storedDownloadPath(_ path: String, sourceID: String, volumeID: String, editionKey: String) -> String {
        guard let downloads else { return path }
        let archives = Self.archivePaths(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey)
        return Self.archive(named: path, among: archives, in: downloads) ?? path
    }

    /// A completed download as it stands on this device: its absolute path, or `.remote` when its file is gone.
    ///
    /// The app opens the file at this path, and deleting the download deletes it. It is therefore always the
    /// download's own archive, whatever the row says.
    func completedDownload(
        storedPath: String,
        byteSize: Int64,
        sourceID: String,
        volumeID: String,
        editionKey: String
    ) -> DownloadState {
        guard let downloads else { return .completed(localPath: storedPath, byteSize: byteSize) }
        let archives = Self.archivePaths(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey)
        let named = Self.archive(named: storedPath, among: archives, in: downloads)
        let present = (named.map { [$0] } ?? archives)
            .map { downloads.appendingPathComponent($0, isDirectory: false).path }
            .first { !Self.isGone($0) }
        return present.map { .completed(localPath: $0, byteSize: byteSize) } ?? .remote
    }

    /// Whether there is no file at `path`. A file that cannot be looked at for the moment is not gone: taking
    /// it for missing would offer to download what the device already holds.
    static func isGone(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) != 0 else { return false }
        return errno == ENOENT || errno == ENOTDIR
    }

    // MARK: - Local imports

    /// The form of a catalog URL to store: a `taiyaku-local` URL when it names a file in the local library.
    func storedURLString(_ url: URL) -> String {
        guard let relative = localLibraryPath(of: url) else { return url.absoluteString }
        var components = URLComponents()
        components.scheme = Self.localLibraryScheme
        components.host = ""
        components.path = "/\(relative)"
        return components.string ?? url.absoluteString
    }

    /// The URL a stored catalog string stands for on this device, or `nil` when it names a file that is not in
    /// the local library: the app opens whatever file it is given a URL for.
    func url(fromStored string: String) -> URL? {
        guard let url = URL(string: string) else { return nil }
        guard let localLibrary, url.isFileURL || url.scheme == Self.localLibraryScheme else { return url }
        return localLibraryPath(of: url).map { localLibrary.appendingPathComponent($0, isDirectory: false) }
    }

    /// The path in the local library of the file a URL names, in whichever container it was written.
    private func localLibraryPath(of url: URL) -> String? {
        guard let localLibrary, url.isFileURL || url.scheme == Self.localLibraryScheme else { return nil }
        // <LocalLibrary>/<source>/<import's UUID>/<file>, where a stored relative URL leaves out the first.
        let components = url.path.split(separator: "/").map(String.init)
        let path = Array(components.suffix(3))
        guard path.count == 3,
              url.isFileURL ? components.dropLast(3).last == localLibrary.lastPathComponent : components.count == 3,
              !path[0].hasPrefix("."),
              UUID(uuidString: path[1]) != nil,
              Self.localLibraryFileNames.contains(path[2])
        else {
            return nil
        }
        return path.joined(separator: "/")
    }
}
