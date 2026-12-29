import CoreGraphics
import CoreModels
import CryptoKit
import Foundation
import ImageIO
import OPDSClient
import TaiyakuDesign
import UniformTypeIdentifiers

#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

/// Pure sizing and URL-classification rules for cover images across Taiyaku, OPDS, and local sources.
public enum CoverImageSizing: Sendable {
    /// Contract long-edge rungs from `docs/contracts/cover-geometry.json`.
    public static let contractLongEdges: [Int] = TaiyakuTheme.coverLongEdges
    /// Default contract rung when a cover URL is built without an explicit rendered size.
    public static let defaultLongEdge: Int = 512
    /// Maximum pixel long edge kept in memory or persisted to the cover disk cache.
    public static let maxCoverPixelSize: Int = TaiyakuTheme.coverLongEdges.last ?? 768
    /// The sizes covers are decoded at. The one below the contract's keeps the small covers of lists small in memory.
    static let decodeLongEdges: [Int] = [128] + contractLongEdges

    /// Computes the drawn long edge in pixels for a SwiftUI point size and display scale.
    public static func targetPixelLongEdge(forPointSize size: CGSize, displayScale: CGFloat) -> Int? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            return nil
        }
        let scale = displayScale.isFinite ? max(1, displayScale) : 1
        return max(32, Int(ceil(max(size.width, size.height) * scale)))
    }

    /// Maximum pixel long edge to decode a cover at: the smallest of `decodeLongEdges` that is no less than shown, or
    /// the largest. With the exact size, every pixel a window's width changes by would be another picture to load.
    public static func decodeMaxPixelSize(forPointSize size: CGSize, displayScale: CGFloat) -> Int? {
        targetPixelLongEdge(forPointSize: size, displayScale: displayScale).map { pixels in
            decodeLongEdges.first { $0 >= pixels } ?? maxCoverPixelSize
        }
    }

    /// Picks the smallest contract rung that covers `pixels`, clamping to the largest rung.
    public static func contractRung(forPixelLongEdge pixels: Int) -> Int {
        for rung in contractLongEdges where rung >= pixels {
            return rung
        }
        return contractLongEdges.last ?? defaultLongEdge
    }

    /// Whether `url` is a Taiyaku custom cover address under `/api/library/`.
    public static func isTaiyakuCustomCoverURL(_ url: URL) -> Bool {
        guard !url.isFileURL else { return false }
        let parts = url.path.split(separator: "/").map(String.init)
        if parts.count >= 6 {
            let tail = Array(parts.suffix(6))
            if tail[0] == "api" && tail[1] == "library" && tail[2] == "works" && tail[5] == "cover" {
                return true
            }
        }
        if parts.count >= 5 {
            let tail = Array(parts.suffix(5))
            if tail[0] == "api" && tail[1] == "library"
                && (tail[2] == "series" || tail[2] == "works")
                && tail[4] == "cover"
            {
                return true
            }
        }
        return false
    }

    /// Whether `url` is a Taiyaku server cover address that accepts `&w=` from `contractLongEdges`.
    public static func isTaiyakuSizableCoverURL(_ url: URL) -> Bool {
        if isTaiyakuCustomCoverURL(url) {
            return true
        }
        guard !url.isFileURL else { return false }
        let parts = url.path.split(separator: "/").map(String.init)
        if parts.count >= 7 {
            let tail = Array(parts.suffix(7))
            if tail[0] == "api" && tail[1] == "works" && tail[4] == "pages" && tail[5] == "0" && tail[6] == "thumb" {
                return true
            }
        }
        return false
    }

    /// Whether `url` carries a non-empty `v` content-version query parameter.
    public static func isVersionedCoverURL(_ url: URL) -> Bool {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems else {
            return false
        }
        return items.contains { $0.name == "v" && ($0.value?.isEmpty == false) }
    }

    /// Appends or replaces `w=` with a contract rung on Taiyaku cover URLs while preserving existing query encoding.
    public static func requestURL(for url: URL, targetPixelLongEdge: Int? = nil) -> URL {
        guard isTaiyakuSizableCoverURL(url) else { return url }
        let rung = targetPixelLongEdge.map(contractRung(forPixelLongEdge:)) ?? defaultLongEdge
        return settingWidthQueryItem(rung, on: url)
    }

    /// Returns the exact request URL for `targetPixelLongEdge` plus larger rungs (reusable without network)
    /// and smaller rungs (usable as offline fallback when network is unavailable).
    public static func candidateRungURLs(
        for url: URL,
        targetPixelLongEdge: Int?
    ) -> (exact: URL, larger: [URL], smaller: [URL]) {
        guard isTaiyakuSizableCoverURL(url) else {
            return (exact: url, larger: [], smaller: [])
        }
        let rung = targetPixelLongEdge.map(contractRung(forPixelLongEdge:)) ?? defaultLongEdge
        let exact = settingWidthQueryItem(rung, on: url)
        let larger = contractLongEdges.filter { $0 > rung }.map { settingWidthQueryItem($0, on: url) }
        let smaller = contractLongEdges.filter { $0 < rung }.reversed().map { settingWidthQueryItem($0, on: url) }
        return (exact: exact, larger: larger, smaller: smaller)
    }

    private static func settingWidthQueryItem(_ width: Int, on url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return url
        }
        var items = (components.percentEncodedQueryItems ?? []).filter { $0.name != "w" }
        items.append(URLQueryItem(name: "w", value: String(width)))
        components.percentEncodedQueryItems = items
        return components.url ?? url
    }
}

/// Off-main-thread `ImageIO` thumbnail decoder and disk-cache normalizer for covers.
public enum CoverImageDecoder: Sendable {
    /// Decodes a `CGImage` from raw bytes, downsampled to at most `maxPixelSize` on the longest edge without upscaling.
    public static func decodeCGImage(from data: Data, maxPixelSize: Int) -> CGImage? {
        guard !data.isEmpty else { return nil }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        return decodeThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    /// Decodes a `CGImage` directly from a local file URL without reading full uncompressed bitmaps into memory.
    public static func decodeCGImage(fromFileURL url: URL, maxPixelSize: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        return decodeThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    /// Probes oriented pixel dimensions without decoding pixels.
    public static func probeDimensions(from data: Data) -> (width: Int, height: Int)? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil)
        else {
            return nil
        }
        return probeDimensions(from: source)
    }

    /// Returns bytes suitable for the cover disk cache: preserves images already within `maxPixelSize`
    /// and downsamples oversized covers (such as full-resolution OPDS images) so disk usage stays bounded.
    public static func preparedDiskData(
        from data: Data,
        maxPixelSize: Int = CoverImageSizing.maxCoverPixelSize
    ) -> Data? {
        guard !data.isEmpty else { return nil }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        if let dims = probeDimensions(from: source), max(dims.width, dims.height) <= maxPixelSize {
            guard decodeThumbnail(from: source, maxPixelSize: maxPixelSize) != nil else {
                return nil
            }
            return data
        }
        guard let cgImage = decodeThumbnail(from: source, maxPixelSize: maxPixelSize) else {
            return nil
        }
        return encodeForDisk(cgImage) ?? data
    }

    private static func decodeThumbnail(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let boundedMax = max(1, maxPixelSize)
        let targetEdge: Int
        if let dims = probeDimensions(from: source) {
            targetEdge = max(1, min(boundedMax, max(dims.width, dims.height)))
        } else {
            targetEdge = boundedMax
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: targetEdge,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func probeDimensions(from source: CGImageSource) -> (width: Int, height: Int)? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0
        else {
            return nil
        }
        if let orientation = props[kCGImagePropertyOrientation] as? UInt32,
           (5...8).contains(orientation)
        {
            return (width: height, height: width)
        }
        return (width: width, height: height)
    }

    private static func encodeForDisk(_ cgImage: CGImage) -> Data? {
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(cgImage.alphaInfo)
        let typeIdentifier = (isOpaque ? UTType.jpeg : UTType.png).identifier as CFString
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(mutableData, typeIdentifier, 1, nil) else {
            return nil
        }
        let properties: [CFString: Any] = isOpaque
            ? [kCGImageDestinationLossyCompressionQuality: 0.85]
            : [:]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutableData as Data
    }
}

/// Computes deterministic, non-secret cache and task identifiers incorporating credential fingerprints.
public enum CoverImageCacheKey {
    /// Returns a stable SHA-256 hex fingerprint of `authHeader`, or `"none"` when absent.
    public static func authFingerprint(for authHeader: SourceAuthorization?) -> String {
        AuthenticatedSessionPool.authFingerprint(for: authHeader)
    }

    /// Returns the credential scope for a fallback cover URL: local files are unauthenticated,
    /// while remote fallback URLs keep the source's `authHeader` so credentials stay isolated in RAM.
    public static func fallbackAuthHeader(
        for fallbackURL: URL,
        authHeader: SourceAuthorization?
    ) -> SourceAuthorization? {
        fallbackURL.isFileURL ? nil : authHeader
    }

    /// Returns the cache key for `(url, authHeader)`, or `nil` when `url` is absent.
    public static func cacheKey(url: URL?, authHeader: SourceAuthorization?) -> String? {
        guard let url else { return nil }
        return "\(url.absoluteString)|\(authFingerprint(for: authHeader))"
    }

    /// Returns a size- and source-scoped RAM cache key so thumbnails never overwrite larger grid renders.
    public static func sizedCacheKey(
        url: URL?,
        authHeader: SourceAuthorization?,
        sourceID: String? = nil,
        maxPixelSize: Int
    ) -> String? {
        guard let url else { return nil }
        let scope = sourceID ?? "shared"
        return "\(url.absoluteString)|\(authFingerprint(for: authHeader))|\(scope)|\(maxPixelSize)"
    }

    /// Returns a SwiftUI `.task(id:)` identifier that invalidates whenever `url` or `authHeader` changes.
    public static func taskIdentifier(url: URL?, authHeader: SourceAuthorization?) -> String {
        "\(url?.absoluteString ?? "")|\(authFingerprint(for: authHeader))"
    }

    /// Returns a SwiftUI `.task(id:)` identifier including rendered pixel size, source scope,
    /// fallback URL, and cover refresh tokens.
    public static func sizedTaskIdentifier(
        url: URL?,
        fallbackURL: URL? = nil,
        authHeader: SourceAuthorization?,
        sourceID: String? = nil,
        maxPixelSize: Int?,
        refreshToken: Int = 0,
        environmentRefreshToken: Int = 0
    ) -> String {
        let scope = sourceID ?? "shared"
        let sizeText = maxPixelSize.map(String.init) ?? "0"
        return "\(url?.absoluteString ?? "")|\(fallbackURL?.absoluteString ?? "")|\(authFingerprint(for: authHeader))|\(scope)|\(sizeText)|\(refreshToken)|\(environmentRefreshToken)"
    }

    fileprivate static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Pure key-resolution rules for selecting which loaded or cached cover image to display.
public enum CoverDisplayKeyPolicy: Sendable {
    public static func effectiveKey(
        sizedKey: String?,
        legacyKey: String?,
        fallbackKey: String?
    ) -> String? {
        sizedKey ?? legacyKey ?? fallbackKey
    }

    /// `isOfThisCover` says whether `loadedImage` is of the cover to display, at any size. One that is not is never
    /// displayed: `loadedKey` does not name the fallback it may have come from.
    public static func resolveImage<Image>(
        hasPrimaryURL: Bool,
        sizedKey: String?,
        legacyKey: String?,
        fallbackKey: String?,
        loadedKey: String?,
        loadedImage: Image?,
        isOfThisCover: Bool,
        cachedImage: (String) -> Image?
    ) -> Image? {
        let held = isOfThisCover ? loadedImage : nil
        let effective = effectiveKey(sizedKey: sizedKey, legacyKey: legacyKey, fallbackKey: fallbackKey)
        if let effective, loadedKey == effective, let held {
            return held
        }
        if let sizedKey, let cached = cachedImage(sizedKey) {
            return cached
        }
        if let legacyKey, let cached = cachedImage(legacyKey) {
            return cached
        }
        if !hasPrimaryURL, let fallbackKey, let cached = cachedImage(fallbackKey) {
            return cached
        }
        // Until this cover is loaded at the size now shown, the picture of another size stands in for it.
        return held
    }
}

/// Builds cover fetch `URLRequest`s and resolves credential-scoped ephemeral `URLSession`s so
/// `URLCache.shared` and `HTTPCookieStorage.shared` never leak responses or cookies across
/// credential changes (`CoverImageCache` owns both in-memory and credential-scoped disk caches).
public enum CoverImageRequestBuilder {
    public static func makeRequest(
        url: URL,
        authHeader: SourceAuthorization?,
        targetPixelLongEdge: Int? = nil,
        etag: String? = nil,
        lastModified: String? = nil
    ) -> URLRequest {
        let resolvedURL = CoverImageSizing.requestURL(for: url, targetPixelLongEdge: targetPixelLongEdge)
        return makeRevalidationRequest(
            matchedURL: resolvedURL,
            authHeader: authHeader,
            etag: etag,
            lastModified: lastModified
        )
    }

    /// Builds a conditional request against an exact cached URL (such as a larger Taiyaku width rung)
    /// without rewriting its `w=` query parameter.
    public static func makeRevalidationRequest(
        matchedURL: URL,
        authHeader: SourceAuthorization?,
        etag: String? = nil,
        lastModified: String? = nil
    ) -> URLRequest {
        var request = URLRequest(url: matchedURL, authorization: authHeader)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified, !lastModified.isEmpty {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        return request
    }

    public static var session: URLSession {
        AuthenticatedSessionPool.shared.cookieLessSession
    }

    public static func session(for authHeader: SourceAuthorization?) -> URLSession {
        AuthenticatedSessionPool.shared.session(for: authHeader)
    }
}

/// Persistent, bounded, credential-scoped disk cache for remote cover images under `Caches`.
///
/// Entries live at `<directory>/<scopeHash>/<authFingerprint>/<urlHash>.img` alongside a tiny `.meta`
/// JSON sidecar so one credential can never read another's cached covers and deleting a source removes
/// only that source's cached files. Versioned URLs (`?v=`) remain fresh until evicted; unversioned URLs
/// are considered fresh for `unversionedFreshnessInterval` (default 24 hours) and then revalidated with
/// conditional headers while still showing the cached copy offline.
public final class CoverDiskCache: @unchecked Sendable {
    public static let defaultUnversionedFreshnessInterval: TimeInterval = 24 * 60 * 60

    public struct LookupResult: Sendable {
        public let data: Data
        public let isFresh: Bool
        public let etag: String?
        public let lastModified: String?
    }

    private struct EntryMetadata: Codable, Sendable {
        var storedAt: TimeInterval
        var etag: String?
        var lastModified: String?
    }

    public let directory: URL
    public let unversionedFreshnessInterval: TimeInterval
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var limitBytes: Int
    private var cachedTotalBytes: Int?
    private var _directoryScanCount: Int = 0

    internal var directoryScanCount: Int {
        lock.withLock { _directoryScanCount }
    }

    public init(
        directory: URL? = nil,
        limitBytes: Int = 128 * 1024 * 1024,
        unversionedFreshnessInterval: TimeInterval = defaultUnversionedFreshnessInterval,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.directory = directory ?? Self.defaultDirectory()
        self.limitBytes = max(1, limitBytes)
        self.unversionedFreshnessInterval = max(0, unversionedFreshnessInterval)
        self.now = now
    }

    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("CoverCache", isDirectory: true)
    }

    public func updateLimit(bytes: Int) {
        lock.withLock {
            limitBytes = max(1, bytes)
            if cachedTotalBytes == nil || (cachedTotalBytes ?? 0) > limitBytes {
                enforceLimitLocked()
            }
        }
    }

    public func lookup(
        url: URL,
        authHeader: SourceAuthorization?,
        sourceID: String? = nil
    ) -> LookupResult? {
        lock.withLock {
            let paths = entryPaths(url: url, authHeader: authHeader, sourceID: sourceID)
            guard let data = try? Data(contentsOf: paths.imageURL), !data.isEmpty else {
                return nil
            }
            let currentDate = now()
            let metadata = readMetadata(at: paths.metaURL)
            let isFresh: Bool
            if CoverImageSizing.isVersionedCoverURL(url) {
                isFresh = true
            } else if let metadata {
                isFresh = currentDate.timeIntervalSince1970 - metadata.storedAt < unversionedFreshnessInterval
            } else {
                isFresh = false
            }
            touchModificationDate(at: paths.imageURL, date: currentDate)
            return LookupResult(
                data: data,
                isFresh: isFresh,
                etag: metadata?.etag,
                lastModified: metadata?.lastModified
            )
        }
    }

    public func store(
        _ data: Data,
        for url: URL,
        authHeader: SourceAuthorization?,
        sourceID: String? = nil,
        etag: String? = nil,
        lastModified: String? = nil
    ) {
        guard !data.isEmpty else { return }
        lock.withLock {
            let paths = entryPaths(url: url, authHeader: authHeader, sourceID: sourceID)
            let fm = FileManager.default
            do {
                let previousBytes = cachedTotalBytes == nil
                    ? 0
                    : fileSizeLocked(at: paths.imageURL) + fileSizeLocked(at: paths.metaURL)
                try fm.createDirectory(at: paths.parentDirectory, withIntermediateDirectories: true)
                try data.write(to: paths.imageURL, options: .atomic)
                let currentDate = now()
                touchModificationDate(at: paths.imageURL, date: currentDate)
                let metadata = EntryMetadata(
                    storedAt: currentDate.timeIntervalSince1970,
                    etag: etag,
                    lastModified: lastModified
                )
                var metaBytes = 0
                if let encoded = try? JSONEncoder().encode(metadata) {
                    if (try? encoded.write(to: paths.metaURL, options: .atomic)) != nil {
                        metaBytes = encoded.count
                    } else {
                        cachedTotalBytes = nil
                    }
                }
                if let current = cachedTotalBytes {
                    cachedTotalBytes = max(0, current - previousBytes + data.count + metaBytes)
                } else {
                    let entries = allImageEntriesLocked()
                    cachedTotalBytes = entries.reduce(0) { $0 + $1.totalBytes }
                }
                if let total = cachedTotalBytes, total > limitBytes {
                    enforceLimitLocked()
                }
            } catch {
                // Disk caching is best-effort; callers still hold the decoded image in RAM.
                cachedTotalBytes = nil
            }
        }
    }

    public func refreshValidation(
        for url: URL,
        authHeader: SourceAuthorization?,
        sourceID: String? = nil,
        etag: String?,
        lastModified: String?
    ) {
        lock.withLock {
            let paths = entryPaths(url: url, authHeader: authHeader, sourceID: sourceID)
            guard FileManager.default.fileExists(atPath: paths.imageURL.path) else { return }
            let currentDate = now()
            let existing = readMetadata(at: paths.metaURL)
            let updated = EntryMetadata(
                storedAt: currentDate.timeIntervalSince1970,
                etag: etag ?? existing?.etag,
                lastModified: lastModified ?? existing?.lastModified
            )
            let previousMetaBytes = cachedTotalBytes == nil ? 0 : fileSizeLocked(at: paths.metaURL)
            if let encoded = try? JSONEncoder().encode(updated) {
                if (try? encoded.write(to: paths.metaURL, options: .atomic)) != nil {
                    if let current = cachedTotalBytes {
                        cachedTotalBytes = max(0, current - previousMetaBytes + encoded.count)
                    }
                } else {
                    cachedTotalBytes = nil
                }
            }
            touchModificationDate(at: paths.imageURL, date: currentDate)
        }
    }

    /// Removes a single cached disk entry (for example when cached bytes fail to decode).
    public func removeEntry(
        for url: URL,
        authHeader: SourceAuthorization?,
        sourceID: String? = nil
    ) {
        lock.withLock {
            let paths = entryPaths(url: url, authHeader: authHeader, sourceID: sourceID)
            let fm = FileManager.default
            let removedBytes = cachedTotalBytes == nil
                ? 0
                : fileSizeLocked(at: paths.imageURL) + fileSizeLocked(at: paths.metaURL)
            var failed = false
            if fm.fileExists(atPath: paths.imageURL.path) {
                do { try fm.removeItem(at: paths.imageURL) } catch { failed = true }
            }
            if fm.fileExists(atPath: paths.metaURL.path) {
                do { try fm.removeItem(at: paths.metaURL) } catch { failed = true }
            }
            if failed {
                cachedTotalBytes = nil
            } else if let current = cachedTotalBytes {
                cachedTotalBytes = max(0, current - removedBytes)
            }
        }
    }

    public func totalBytes() -> Int {
        lock.withLock {
            let total = allImageEntriesLocked().reduce(0) { $0 + $1.totalBytes }
            cachedTotalBytes = total
            return total
        }
    }

    public func clear() {
        lock.withLock {
            let fm = FileManager.default
            guard let children = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
                cachedTotalBytes = nil
                return
            }
            var failed = false
            for child in children {
                do { try fm.removeItem(at: child) } catch { failed = true }
            }
            cachedTotalBytes = failed ? nil : 0
        }
    }

    public func removeEntries(forSourceID sourceID: String) {
        lock.withLock {
            let scopeDir = directory.appendingPathComponent(Self.scopeSegment(for: sourceID), isDirectory: true)
            if FileManager.default.fileExists(atPath: scopeDir.path) {
                try? FileManager.default.removeItem(at: scopeDir)
                cachedTotalBytes = nil
            }
        }
    }

    /// Removes cached covers for one `(sourceID, authHeader)` pair, including `"none"` when
    /// `authHeader` is `nil`, without touching any sibling source's cache directory.
    public func removeEntries(forSourceID sourceID: String, authHeader: SourceAuthorization?) {
        let fingerprint = CoverImageCacheKey.authFingerprint(for: authHeader)
        lock.withLock {
            let authDir = directory
                .appendingPathComponent(Self.scopeSegment(for: sourceID), isDirectory: true)
                .appendingPathComponent(fingerprint, isDirectory: true)
            if FileManager.default.fileExists(atPath: authDir.path) {
                try? FileManager.default.removeItem(at: authDir)
                cachedTotalBytes = nil
            }
        }
    }

    public func removeEntries(forAuthHeader authHeader: SourceAuthorization?) {
        let fingerprint = CoverImageCacheKey.authFingerprint(for: authHeader)
        guard fingerprint != "none" else { return }
        lock.withLock {
            let fm = FileManager.default
            guard let scopes = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
                return
            }
            for scopeDir in scopes {
                let authDir = scopeDir.appendingPathComponent(fingerprint, isDirectory: true)
                if fm.fileExists(atPath: authDir.path) {
                    try? fm.removeItem(at: authDir)
                    cachedTotalBytes = nil
                }
            }
        }
    }

    private struct DiskEntry {
        let imageURL: URL
        let metaURL: URL
        let modificationDate: Date
        let totalBytes: Int
    }

    private func allImageEntriesLocked() -> [DiskEntry] {
        _directoryScanCount += 1
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path),
              let enumerator = fm.enumerator(
                  at: directory,
                  includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                  options: [.skipsHiddenFiles]
              )
        else {
            return []
        }

        var entries: [DiskEntry] = []
        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension == "img" else { continue }
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard values?.isRegularFile == true else { continue }
            let imageSize = values?.fileSize ?? 0
            let metaURL = fileURL.deletingPathExtension().appendingPathExtension("meta")
            let metaSize = (try? metaURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            entries.append(DiskEntry(
                imageURL: fileURL,
                metaURL: metaURL,
                modificationDate: values?.contentModificationDate ?? .distantPast,
                totalBytes: imageSize + metaSize
            ))
        }
        return entries
    }

    private func enforceLimitLocked() {
        var entries = allImageEntriesLocked()
        var currentTotal = entries.reduce(0) { $0 + $1.totalBytes }
        guard currentTotal > limitBytes else {
            cachedTotalBytes = currentTotal
            return
        }

        // Stopping at the limit leaves the cache one cover short of it, so the next store would list and
        // sort the whole directory again under the lock every lookup waits on. Going a tenth below it
        // lets that many bytes of covers arrive before the next listing.
        let lowWaterBytes = limitBytes - limitBytes / 10
        entries.sort { $0.modificationDate < $1.modificationDate }
        let fm = FileManager.default
        for (index, entry) in entries.enumerated() {
            // The newest is the cover just stored or shown, so it goes only when it does not fit by itself.
            guard currentTotal > (index == entries.count - 1 ? limitBytes : lowWaterBytes) else { break }
            try? fm.removeItem(at: entry.imageURL)
            try? fm.removeItem(at: entry.metaURL)
            currentTotal -= entry.totalBytes
        }
        cachedTotalBytes = max(0, currentTotal)
    }

    private func fileSizeLocked(at url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    private func entryPaths(
        url: URL,
        authHeader: SourceAuthorization?,
        sourceID: String?
    ) -> (parentDirectory: URL, imageURL: URL, metaURL: URL) {
        let scope = Self.scopeSegment(for: sourceID)
        let fingerprint = CoverImageCacheKey.authFingerprint(for: authHeader)
        let parent = directory
            .appendingPathComponent(scope, isDirectory: true)
            .appendingPathComponent(fingerprint, isDirectory: true)
        let stem = CoverImageCacheKey.sha256Hex(url.absoluteString)
        return (
            parentDirectory: parent,
            imageURL: parent.appendingPathComponent("\(stem).img"),
            metaURL: parent.appendingPathComponent("\(stem).meta")
        )
    }

    private static func scopeSegment(for sourceID: String?) -> String {
        guard let sourceID, !sourceID.isEmpty else { return "shared" }
        return CoverImageCacheKey.sha256Hex("source:\(sourceID)")
    }

    private func readMetadata(at url: URL) -> EntryMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(EntryMetadata.self, from: data)
    }

    private func touchModificationDate(at url: URL, date: Date) {
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
}

/// Outcome of fetching or revalidating a remote cover.
public enum RemoteCoverFetchResult: Sendable {
    case fetched(data: Data, requestURL: URL)
    case notModified
    case failed
}

/// Result of a disk-cache lookup for a cover, including revalidation metadata and the exact matched URL.
public struct CoverDiskLookup: Sendable {
    public let data: Data
    public let isFresh: Bool
    public let etag: String?
    public let lastModified: String?
    public let matchedURL: URL
}

/// Thread-safe in-memory and persistent disk cache for cover thumbnails fetched with optional authentication headers.
public final class CoverImageCache: @unchecked Sendable {
    public static let shared = CoverImageCache()

    public let diskCache: CoverDiskCache

    #if canImport(UIKit)
    private let cache = NSCache<NSString, UIImage>()
    private let keyLock = NSLock()
    private var keysBySourceID: [String: Set<String>] = [:]
    private var keysBySourceAndAuth: [String: [String: Set<String>]] = [:]
    private var keysByAuthFingerprint: [String: Set<String>] = [:]
    #endif

    public init(
        limitMegabytes: Int = 128,
        diskDirectory: URL? = nil,
        unversionedFreshnessInterval: TimeInterval = CoverDiskCache.defaultUnversionedFreshnessInterval,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        let clampedMB = max(32, min(limitMegabytes, 1024))
        self.diskCache = CoverDiskCache(
            directory: diskDirectory,
            limitBytes: clampedMB * 1024 * 1024,
            unversionedFreshnessInterval: unversionedFreshnessInterval,
            now: now
        )
        #if canImport(UIKit)
        // Governed by `totalCostLimit` so large cache settings are not capped early by an entry count.
        cache.countLimit = 0
        updateLimit(megabytes: limitMegabytes)
        #endif
    }

    public func updateLimit(megabytes: Int) {
        let clampedMB = max(32, min(megabytes, 1024))
        diskCache.updateLimit(bytes: clampedMB * 1024 * 1024)
        #if canImport(UIKit)
        cache.totalCostLimit = clampedMB * 1024 * 1024
        #endif
    }

    public func clear() {
        #if canImport(UIKit)
        cache.removeAllObjects()
        keyLock.withLock {
            keysBySourceID.removeAll()
            keysBySourceAndAuth.removeAll()
            keysByAuthFingerprint.removeAll()
        }
        #endif
        diskCache.clear()
        URLCache.shared.removeAllCachedResponses()
    }

    /// Removes all cached covers in RAM and on disk scoped to `sourceID` without affecting sibling sources.
    public func removeEntries(forSourceID sourceID: String) {
        #if canImport(UIKit)
        let removedKeys: Set<String> = keyLock.withLock {
            let keys = keysBySourceID.removeValue(forKey: sourceID) ?? []
            let authBuckets = keysBySourceAndAuth.removeValue(forKey: sourceID) ?? [:]
            for (fingerprint, bucketKeys) in authBuckets where fingerprint != "none" {
                if var globalKeys = keysByAuthFingerprint[fingerprint] {
                    globalKeys.subtract(bucketKeys)
                    keysByAuthFingerprint[fingerprint] = globalKeys.isEmpty ? nil : globalKeys
                }
            }
            return keys
        }
        for key in removedKeys {
            cache.removeObject(forKey: key as NSString)
        }
        #endif
        diskCache.removeEntries(forSourceID: sourceID)
    }

    /// Removes cached covers in RAM and on disk for one `(sourceID, authHeader)` pair, including
    /// unauthenticated `"none"` entries within `sourceID`, without affecting sibling sources.
    public func removeEntries(forSourceID sourceID: String, authHeader: SourceAuthorization?) {
        let fingerprint = CoverImageCacheKey.authFingerprint(for: authHeader)
        #if canImport(UIKit)
        let removedKeys: Set<String> = keyLock.withLock {
            var buckets = keysBySourceAndAuth[sourceID] ?? [:]
            let keys = buckets.removeValue(forKey: fingerprint) ?? []
            keysBySourceAndAuth[sourceID] = buckets.isEmpty ? nil : buckets
            if var sourceKeys = keysBySourceID[sourceID] {
                sourceKeys.subtract(keys)
                keysBySourceID[sourceID] = sourceKeys.isEmpty ? nil : sourceKeys
            }
            if fingerprint != "none", var globalKeys = keysByAuthFingerprint[fingerprint] {
                globalKeys.subtract(keys)
                keysByAuthFingerprint[fingerprint] = globalKeys.isEmpty ? nil : globalKeys
            }
            return keys
        }
        for key in removedKeys {
            cache.removeObject(forKey: key as NSString)
        }
        #endif
        diskCache.removeEntries(forSourceID: sourceID, authHeader: authHeader)
    }

    /// Removes cached covers in RAM and on disk for a credential that has been replaced or revoked.
    public func removeEntries(forAuthHeader authHeader: SourceAuthorization?) {
        let fingerprint = CoverImageCacheKey.authFingerprint(for: authHeader)
        guard fingerprint != "none" else { return }
        #if canImport(UIKit)
        let removedKeys: Set<String> = keyLock.withLock {
            let keys = keysByAuthFingerprint.removeValue(forKey: fingerprint) ?? []
            for sourceID in Array(keysBySourceAndAuth.keys) {
                var buckets = keysBySourceAndAuth[sourceID] ?? [:]
                if let removed = buckets.removeValue(forKey: fingerprint) {
                    keysBySourceAndAuth[sourceID] = buckets.isEmpty ? nil : buckets
                    if var sourceKeys = keysBySourceID[sourceID] {
                        sourceKeys.subtract(removed)
                        keysBySourceID[sourceID] = sourceKeys.isEmpty ? nil : sourceKeys
                    }
                }
            }
            return keys
        }
        for key in removedKeys {
            cache.removeObject(forKey: key as NSString)
        }
        #endif
        diskCache.removeEntries(forAuthHeader: authHeader)
    }

    /// Looks up a remote cover on disk, also reusing any sharper Taiyaku contract rung already cached.
    public func cachedDiskData(
        for url: URL,
        targetPixelLongEdge: Int? = nil,
        authHeader: SourceAuthorization?,
        sourceID: String? = nil
    ) -> CoverDiskLookup? {
        let candidates = CoverImageSizing.candidateRungURLs(for: url, targetPixelLongEdge: targetPixelLongEdge)
        for candidate in [candidates.exact] + candidates.larger {
            if let hit = diskCache.lookup(url: candidate, authHeader: authHeader, sourceID: sourceID) {
                return CoverDiskLookup(
                    data: hit.data,
                    isFresh: hit.isFresh,
                    etag: hit.etag,
                    lastModified: hit.lastModified,
                    matchedURL: candidate
                )
            }
        }
        return nil
    }

    /// Looks up any smaller cached Taiyaku contract rung on disk for offline fallback after network failure.
    public func offlineFallbackDiskData(
        for url: URL,
        targetPixelLongEdge: Int? = nil,
        authHeader: SourceAuthorization?,
        sourceID: String? = nil
    ) -> CoverDiskLookup? {
        let candidates = CoverImageSizing.candidateRungURLs(for: url, targetPixelLongEdge: targetPixelLongEdge)
        for candidate in candidates.smaller {
            if let hit = diskCache.lookup(url: candidate, authHeader: authHeader, sourceID: sourceID) {
                return CoverDiskLookup(
                    data: hit.data,
                    isFresh: hit.isFresh,
                    etag: hit.etag,
                    lastModified: hit.lastModified,
                    matchedURL: candidate
                )
            }
        }
        return nil
    }

    /// Fetches or conditionally revalidates a remote cover and updates the persistent disk cache.
    public func fetchRemoteCover(
        url: URL,
        targetPixelLongEdge: Int? = nil,
        authHeader: SourceAuthorization?,
        sourceID: String? = nil,
        etag: String? = nil,
        lastModified: String? = nil,
        session: URLSession? = nil
    ) async -> RemoteCoverFetchResult {
        let request = CoverImageRequestBuilder.makeRequest(
            url: url,
            authHeader: authHeader,
            targetPixelLongEdge: targetPixelLongEdge,
            etag: etag,
            lastModified: lastModified
        )
        return await performRemoteCoverRequest(
            request,
            authHeader: authHeader,
            sourceID: sourceID,
            session: session
        )
    }

    /// Conditionally revalidates a stale disk hit against its exact `matchedURL` so validators match
    /// the stored rung and `304 Not Modified` refreshes that entry's freshness timestamp.
    public func revalidateCover(
        _ hit: CoverDiskLookup,
        authHeader: SourceAuthorization?,
        sourceID: String? = nil,
        session: URLSession? = nil
    ) async -> RemoteCoverFetchResult {
        let request = CoverImageRequestBuilder.makeRevalidationRequest(
            matchedURL: hit.matchedURL,
            authHeader: authHeader,
            etag: hit.etag,
            lastModified: hit.lastModified
        )
        return await performRemoteCoverRequest(
            request,
            authHeader: authHeader,
            sourceID: sourceID,
            session: session
        )
    }

    private func performRemoteCoverRequest(
        _ request: URLRequest,
        authHeader: SourceAuthorization?,
        sourceID: String?,
        session: URLSession?
    ) async -> RemoteCoverFetchResult {
        guard let requestURL = request.url else { return .failed }

        do {
            let (responseData, response): (Data, URLResponse)
            if let session {
                (responseData, response) = try await session.data(for: request, authorization: authHeader)
            } else {
                (responseData, response) = try await AuthenticatedSessionPool.shared.data(
                    for: request,
                    authHeader: authHeader
                )
            }
            guard let http = response as? HTTPURLResponse else {
                return .failed
            }
            let responseETag = http.value(forHTTPHeaderField: "ETag")
            let responseLastModified = http.value(forHTTPHeaderField: "Last-Modified")
            if http.statusCode == 304 {
                diskCache.refreshValidation(
                    for: requestURL,
                    authHeader: authHeader,
                    sourceID: sourceID,
                    etag: responseETag,
                    lastModified: responseLastModified
                )
                return .notModified
            }
            guard (200...299).contains(http.statusCode),
                  let diskData = CoverImageDecoder.preparedDiskData(from: responseData)
            else {
                return .failed
            }
            diskCache.store(
                diskData,
                for: requestURL,
                authHeader: authHeader,
                sourceID: sourceID,
                etag: responseETag,
                lastModified: responseLastModified
            )
            return .fetched(data: diskData, requestURL: requestURL)
        } catch {
            return .failed
        }
    }

    #if canImport(UIKit)
    public func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    public func store(
        _ image: UIImage,
        forKey key: String,
        sourceID: String? = nil,
        authHeader: SourceAuthorization? = nil
    ) {
        let cost: Int
        if let cgImage = image.cgImage {
            cost = max(1, cgImage.bytesPerRow * cgImage.height)
        } else {
            let pixelWidth = Int(image.size.width * image.scale)
            let pixelHeight = Int(image.size.height * image.scale)
            cost = max(1, pixelWidth * pixelHeight * 4)
        }
        cache.setObject(image, forKey: key as NSString, cost: cost)
        let fingerprint = CoverImageCacheKey.authFingerprint(for: authHeader)
        keyLock.withLock {
            if let sourceID, !sourceID.isEmpty {
                keysBySourceID[sourceID, default: []].insert(key)
                keysBySourceAndAuth[sourceID, default: [:]][fingerprint, default: []].insert(key)
            }
            if fingerprint != "none" {
                keysByAuthFingerprint[fingerprint, default: []].insert(key)
            }
        }
    }
    #endif
}

/// Formatting helpers shared across `AppUI`.
public enum TaiyakuFormatters: Sendable {
    public static func byteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        return formatter.string(fromByteCount: max(0, bytes))
    }

    public static func volumeNumberText(_ number: Double, end: Double? = nil) -> String {
        let startText = formatVolumeComponent(number)
        if let end {
            return "Vol. \(startText)–\(formatVolumeComponent(end))"
        }
        return "Vol. \(startText)"
    }

    private static func formatVolumeComponent(_ number: Double) -> String {
        if number.isFinite,
           number.rounded(.towardZero) == number,
           abs(number) < Double(Int.max)
        {
            return number == 0 ? "0" : "\(Int(number))"
        }
        return String(number)
    }
}

/// Normalized text and layout visibility model for `AuthenticatedCoverImage`'s coverless placeholder.
public struct CoverPlaceholderContent: Sendable, Equatable, Hashable {
    public static let minimumAuthorWidth: CGFloat = 64

    public let title: String?
    public let author: String?
    public let showsDivider: Bool

    public init(title: String?, author: String?, showsDivider: Bool) {
        self.title = title
        self.author = author
        self.showsDivider = showsDivider
    }

    public static func make(
        title: String,
        author: String?,
        width: CGFloat? = nil
    ) -> CoverPlaceholderContent {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTitle = trimmedTitle.isEmpty ? nil : trimmedTitle

        let allowsAuthor = width.map { $0.isFinite && $0 >= minimumAuthorWidth } ?? true
        let trimmedAuthor = author?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAuthor = (allowsAuthor && trimmedAuthor?.isEmpty == false) ? trimmedAuthor : nil

        return CoverPlaceholderContent(
            title: normalizedTitle,
            author: normalizedAuthor,
            showsDivider: normalizedTitle != nil && normalizedAuthor != nil
        )
    }
}

#if canImport(UIKit)
/// Editorial 2:3 cover image view that supports `Authorization` headers, persistent disk caching,
/// display-sized downsampling, Taiyaku contract sizing, and local fallback thumbnails.
@MainActor
public struct AuthenticatedCoverImage: View {
    @Environment(AppEnvironment.self) private var appEnvironment: AppEnvironment?
    @Environment(\.displayScale) private var displayScale

    private let url: URL?
    private let fallbackURL: URL?
    private let authHeader: SourceAuthorization?
    private let sourceID: String?
    private let title: String
    private let author: String?
    private let cornerRadius: CGFloat
    private let explicitCache: CoverImageCache?
    private let refreshToken: Int

    @State private var loadedImage: UIImage?
    @State private var loadedKey: String?
    /// The cover `loadedImage` is of, as `coverIdentifier(withFallback:)` names it.
    @State private var loadedCover: String?
    @State private var isLoading = false

    public init(
        url: URL?,
        fallbackURL: URL? = nil,
        authHeader: SourceAuthorization? = nil,
        sourceID: String? = nil,
        title: String = "",
        author: String? = nil,
        cornerRadius: CGFloat = 8,
        cache: CoverImageCache? = nil,
        refreshToken: Int = 0
    ) {
        self.url = url
        self.fallbackURL = fallbackURL
        self.authHeader = authHeader
        self.sourceID = sourceID
        self.title = title
        self.author = author
        self.cornerRadius = cornerRadius
        self.explicitCache = cache
        self.refreshToken = refreshToken
    }

    private var resolvedCache: CoverImageCache {
        explicitCache ?? appEnvironment?.coverCache ?? .shared
    }

    /// Which cover this is, at whatever size. It names the sign-in and the source: a picture must not outlast either.
    private func coverIdentifier(withFallback: Bool) -> String {
        CoverImageCacheKey.sizedTaskIdentifier(
            url: url,
            fallbackURL: withFallback ? fallbackURL : nil,
            authHeader: authHeader,
            sourceID: sourceID,
            maxPixelSize: nil
        )
    }

    /// Whether `loadedImage` is of this cover, at any size. One that came from `url` is, whatever the fallback is now:
    /// a finished download brings one. One that came from a fallback is only as long as the fallback is the same.
    private var holdsThisCover: Bool {
        loadedCover == coverIdentifier(withFallback: false) || loadedCover == coverIdentifier(withFallback: true)
    }

    public var body: some View {
        GeometryReader { proxy in
            let targetLongEdge = CoverImageSizing.targetPixelLongEdge(
                forPointSize: proxy.size,
                displayScale: displayScale
            )
            let decodeEdge = CoverImageSizing.decodeMaxPixelSize(
                forPointSize: proxy.size,
                displayScale: displayScale
            )
            let requestURL = url.map { CoverImageSizing.requestURL(for: $0, targetPixelLongEdge: targetLongEdge) }
            let sizedKey = decodeEdge.flatMap {
                CoverImageCacheKey.sizedCacheKey(
                    url: requestURL,
                    authHeader: authHeader,
                    sourceID: sourceID,
                    maxPixelSize: $0
                )
            }
            let legacyKey = CoverImageCacheKey.cacheKey(url: url, authHeader: authHeader)
            let fallbackAuth = fallbackURL.flatMap {
                CoverImageCacheKey.fallbackAuthHeader(for: $0, authHeader: authHeader)
            }
            let fallbackKey = decodeEdge.flatMap {
                CoverImageCacheKey.sizedCacheKey(
                    url: fallbackURL,
                    authHeader: fallbackAuth,
                    sourceID: sourceID,
                    maxPixelSize: $0
                )
            }
            let taskID = CoverImageCacheKey.sizedTaskIdentifier(
                url: requestURL,
                fallbackURL: fallbackURL,
                authHeader: authHeader,
                sourceID: sourceID,
                maxPixelSize: decodeEdge,
                refreshToken: refreshToken,
                environmentRefreshToken: appEnvironment?.coverRefreshToken ?? 0
            )

            ZStack {
                if let image = displayedImage(sizedKey: sizedKey, legacyKey: legacyKey, fallbackKey: fallbackKey) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                        // The next picture is this cover at another size, which may not fade in over the one before.
                        .contentTransition(.identity)
                        // A picture goes at once: when the view is used again for another cover, it is the wrong one.
                        .transition(.asymmetric(
                            insertion: .opacity.animation(.easeOut(duration: 0.16)),
                            removal: .identity
                        ))
                } else {
                    placeholderView(width: proxy.size.width)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .task(id: taskID) {
                await loadCoverIfNeeded(
                    targetLongEdge: targetLongEdge,
                    decodeEdge: decodeEdge,
                    sizedKey: sizedKey,
                    legacyKey: legacyKey,
                    fallbackKey: fallbackKey
                )
            }
        }
        .aspectRatio(TaiyakuTheme.coverAspectRatio, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(TaiyakuTheme.coverBorder, lineWidth: 0.75)
        }
        // Clipping cuts what is drawn, not what takes taps. Without a shape of its own, a cover would take those meant
        // for the tiles around it when its image is wider or taller than 2:3, or its placeholder's text is too large.
        .contentShape(Rectangle())
    }

    private func displayedImage(sizedKey: String?, legacyKey: String?, fallbackKey: String?) -> UIImage? {
        CoverDisplayKeyPolicy.resolveImage(
            hasPrimaryURL: url != nil,
            sizedKey: sizedKey,
            legacyKey: legacyKey,
            fallbackKey: fallbackKey,
            loadedKey: loadedKey,
            loadedImage: loadedImage,
            isOfThisCover: holdsThisCover,
            cachedImage: { resolvedCache.image(forKey: $0) }
        )
    }

    private func setLoadedImage(_ image: UIImage, key: String?, fromFallback: Bool = false) {
        loadedImage = image
        loadedKey = key
        loadedCover = coverIdentifier(withFallback: fromFallback)
    }

    private func placeholderView(width: CGFloat) -> some View {
        let content = CoverPlaceholderContent.make(title: title, author: author, width: width)

        return ZStack {
            LinearGradient(
                colors: [
                    Color(uiColor: .secondarySystemFill),
                    Color(uiColor: .tertiarySystemFill),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            VStack(spacing: 6) {
                Image(systemName: "book.closed")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.secondary.opacity(0.7))

                if let displayTitle = content.title {
                    Text(displayTitle)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 8)
                }

                if content.showsDivider {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.28))
                        .frame(width: 24, height: 0.75)
                }

                if let displayAuthor = content.author {
                    Text(displayAuthor)
                        .font(.caption2)
                        .foregroundStyle(.secondary.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, 8)
                }
            }
        }
    }

    private func loadCoverIfNeeded(
        targetLongEdge: Int?,
        decodeEdge: Int?,
        sizedKey: String?,
        legacyKey: String?,
        fallbackKey: String?
    ) async {
        guard let decodeEdge else { return }
        let effectiveKey = sizedKey ?? legacyKey ?? fallbackKey

        if !holdsThisCover {
            loadedImage = nil
            loadedKey = nil
            loadedCover = nil
        }

        guard let url else {
            if let fallbackURL {
                await loadFallbackCover(fallbackURL, decodeEdge: decodeEdge, displayKey: effectiveKey)
            }
            return
        }

        let cache = resolvedCache
        if let sizedKey, let cached = cache.image(forKey: sizedKey) {
            setLoadedImage(cached, key: sizedKey)
            return
        }
        if let legacyKey, let cached = cache.image(forKey: legacyKey) {
            setLoadedImage(cached, key: effectiveKey)
            return
        }

        isLoading = true
        defer { isLoading = false }

        if url.isFileURL {
            let decoded = await Self.decodeLocalImage(at: url, maxPixelSize: decodeEdge)
            guard !Task.isCancelled else { return }
            if let decoded, let key = effectiveKey {
                cache.store(decoded, forKey: key, sourceID: sourceID, authHeader: nil)
                setLoadedImage(decoded, key: key)
                return
            }
            if let fallbackURL {
                await loadFallbackCover(fallbackURL, decodeEdge: decodeEdge, displayKey: effectiveKey)
            }
            return
        }

        let auth = authHeader
        let source = sourceID
        let diskHit: CoverDiskLookup? = await Task.detached(priority: .utility) {
            cache.cachedDiskData(
                for: url,
                targetPixelLongEdge: targetLongEdge,
                authHeader: auth,
                sourceID: source
            )
        }.value

        guard !Task.isCancelled else { return }

        if let diskHit {
            let decoded = await Self.decodeImage(from: diskHit.data, maxPixelSize: decodeEdge)
            guard !Task.isCancelled else { return }
            if let decoded, let key = effectiveKey {
                cache.store(decoded, forKey: key, sourceID: source, authHeader: auth)
                setLoadedImage(decoded, key: key)
                if diskHit.isFresh {
                    return
                }
                // Revalidate stale unversioned covers against the matched rung while keeping the cached image visible.
                let outcome = await cache.revalidateCover(
                    diskHit,
                    authHeader: auth,
                    sourceID: source
                )
                guard !Task.isCancelled else { return }
                if case let .fetched(freshData, _) = outcome,
                   let refreshed = await Self.decodeImage(from: freshData, maxPixelSize: decodeEdge),
                   !Task.isCancelled
                {
                    cache.store(refreshed, forKey: key, sourceID: source, authHeader: auth)
                    setLoadedImage(refreshed, key: key)
                }
                return
            }
            // Corrupt or undecodable disk entry: evict it and fall through to network/fallback.
            let corruptURL = diskHit.matchedURL
            await Task.detached(priority: .utility) {
                cache.diskCache.removeEntry(for: corruptURL, authHeader: auth, sourceID: source)
            }.value
            guard !Task.isCancelled else { return }
        }

        let outcome = await cache.fetchRemoteCover(
            url: url,
            targetPixelLongEdge: targetLongEdge,
            authHeader: auth,
            sourceID: source
        )
        guard !Task.isCancelled else { return }

        if case let .fetched(data, _) = outcome,
           let decoded = await Self.decodeImage(from: data, maxPixelSize: decodeEdge),
           !Task.isCancelled,
           let key = effectiveKey
        {
            cache.store(decoded, forKey: key, sourceID: source, authHeader: auth)
            setLoadedImage(decoded, key: key)
            return
        }

        let smallerDisk: CoverDiskLookup? = await Task.detached(priority: .utility) {
            cache.offlineFallbackDiskData(
                for: url,
                targetPixelLongEdge: targetLongEdge,
                authHeader: auth,
                sourceID: source
            )
        }.value
        guard !Task.isCancelled else { return }
        if let smallerDisk,
           let decoded = await Self.decodeImage(from: smallerDisk.data, maxPixelSize: decodeEdge),
           !Task.isCancelled,
           let key = effectiveKey
        {
            setLoadedImage(decoded, key: key)
            return
        }
        // The decode ends all the same when the load is cancelled, and a fallback from memory would then replace what
        // the next load has set.
        guard !Task.isCancelled else { return }

        if let fallbackURL {
            await loadFallbackCover(fallbackURL, decodeEdge: decodeEdge, displayKey: effectiveKey)
        }
    }

    private func loadFallbackCover(
        _ fallbackURL: URL,
        decodeEdge: Int,
        displayKey: String?
    ) async {
        let cache = resolvedCache
        let effectiveAuth = CoverImageCacheKey.fallbackAuthHeader(for: fallbackURL, authHeader: authHeader)
        let fallbackKey = CoverImageCacheKey.sizedCacheKey(
            url: fallbackURL,
            authHeader: effectiveAuth,
            sourceID: sourceID,
            maxPixelSize: decodeEdge
        )
        if let fallbackKey, let cached = cache.image(forKey: fallbackKey) {
            setLoadedImage(cached, key: displayKey ?? fallbackKey, fromFallback: true)
            return
        }
        let decoded: UIImage?
        if fallbackURL.isFileURL {
            decoded = await Self.decodeLocalImage(at: fallbackURL, maxPixelSize: decodeEdge)
        } else {
            let auth = effectiveAuth
            let source = sourceID
            let disk = await Task.detached(priority: .utility) {
                cache.cachedDiskData(
                    for: fallbackURL,
                    targetPixelLongEdge: decodeEdge,
                    authHeader: auth,
                    sourceID: source
                )
            }.value
            if let disk {
                decoded = await Self.decodeImage(from: disk.data, maxPixelSize: decodeEdge)
            } else {
                decoded = nil
            }
        }
        guard !Task.isCancelled, let decoded else { return }
        if let fallbackKey {
            cache.store(decoded, forKey: fallbackKey, sourceID: sourceID, authHeader: effectiveAuth)
        }
        setLoadedImage(decoded, key: displayKey ?? fallbackKey, fromFallback: true)
    }

    private nonisolated static func decodeLocalImage(at url: URL, maxPixelSize: Int) async -> UIImage? {
        await Task.detached(priority: .utility) {
            guard let cgImage = CoverImageDecoder.decodeCGImage(fromFileURL: url, maxPixelSize: maxPixelSize) else {
                return nil
            }
            let image = UIImage(cgImage: cgImage)
            return image.preparingForDisplay() ?? image
        }.value
    }

    private nonisolated static func decodeImage(from data: Data, maxPixelSize: Int) async -> UIImage? {
        await Task.detached(priority: .utility) {
            guard let cgImage = CoverImageDecoder.decodeCGImage(from: data, maxPixelSize: maxPixelSize) else {
                return nil
            }
            let image = UIImage(cgImage: cgImage)
            return image.preparingForDisplay() ?? image
        }.value
    }
}
#endif
