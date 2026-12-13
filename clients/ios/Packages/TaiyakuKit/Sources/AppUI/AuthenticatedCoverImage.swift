import CryptoKit
import Foundation

#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

/// Computes deterministic, non-secret cache and task identifiers incorporating credential fingerprints.
public enum CoverImageCacheKey {
    /// Returns a stable SHA-256 hex fingerprint of `authHeader`, or `"none"` when absent.
    public static func authFingerprint(for authHeader: String?) -> String {
        guard let authHeader, !authHeader.isEmpty else {
            return "none"
        }
        let digest = SHA256.hash(data: Data(authHeader.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Returns the cache key for `(url, authHeader)`, or `nil` when `url` is absent.
    public static func cacheKey(url: URL?, authHeader: String?) -> String? {
        guard let url else { return nil }
        return "\(url.absoluteString)|\(authFingerprint(for: authHeader))"
    }

    /// Returns a SwiftUI `.task(id:)` identifier that invalidates whenever `url` or `authHeader` changes.
    public static func taskIdentifier(url: URL?, authHeader: String?) -> String {
        "\(url?.absoluteString ?? "")|\(authFingerprint(for: authHeader))"
    }
}

/// Builds cover fetch `URLRequest`s and provides a non-caching `URLSession` so `URLCache.shared`
/// never serves stale cover responses across credential changes (`CoverImageCache` caches decoded images).
public enum CoverImageRequestBuilder {
    public static func makeRequest(url: URL, authHeader: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let authHeader, !authHeader.isEmpty {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    public static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()
}

/// Thread-safe in-memory cache for cover thumbnails fetched with optional authentication headers.
public final class CoverImageCache: @unchecked Sendable {
    public static let shared = CoverImageCache()

    #if canImport(UIKit)
    private let cache = NSCache<NSString, UIImage>()
    #endif

    public init(limitMegabytes: Int = 128) {
        #if canImport(UIKit)
        cache.countLimit = 400
        updateLimit(megabytes: limitMegabytes)
        #else
        _ = limitMegabytes
        #endif
    }

    public func updateLimit(megabytes: Int) {
        #if canImport(UIKit)
        let clampedMB = max(32, min(megabytes, 1024))
        cache.totalCostLimit = clampedMB * 1024 * 1024
        #else
        _ = megabytes
        #endif
    }

    public func clear() {
        #if canImport(UIKit)
        cache.removeAllObjects()
        #endif
        URLCache.shared.removeAllCachedResponses()
    }

    #if canImport(UIKit)
    public func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    public func store(_ image: UIImage, forKey key: String) {
        let pixelWidth = image.cgImage?.width ?? Int(image.size.width * image.scale)
        let pixelHeight = image.cgImage?.height ?? Int(image.size.height * image.scale)
        let cost = max(1, pixelWidth * pixelHeight * 4)
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }
    #endif
}

/// Formatting helpers shared across `AppUI`.
enum TaiyakuFormatters {
    static func byteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        return formatter.string(fromByteCount: max(0, bytes))
    }

    static func volumeNumberText(_ number: Double) -> String {
        if number.rounded(.towardZero) == number {
            return "Vol. \(Int(number))"
        }
        return "Vol. \(String(format: "%.1f", number))"
    }
}

#if canImport(UIKit)
/// Shared editorial visual constants for the Taiyaku iOS interface.
enum TaiyakuTheme {
    static let coverAspectRatio: CGFloat = 2.0 / 3.0
    static let cardCornerRadius: CGFloat = 8
    static let heroCornerRadius: CGFloat = 12
    static let accent = Color(red: 0.85, green: 0.34, blue: 0.24)
    static let surfaceSecondary = Color(uiColor: .secondarySystemGroupedBackground)
    static let surfaceGrouped = Color(uiColor: .systemGroupedBackground)
    static let coverBorder = Color.primary.opacity(0.10)
}

/// Editorial 2:3 cover image view that supports `Authorization` headers and local `file://` covers.
@MainActor
public struct AuthenticatedCoverImage: View {
    @Environment(AppEnvironment.self) private var appEnvironment: AppEnvironment?

    private let url: URL?
    private let authHeader: String?
    private let title: String
    private let cornerRadius: CGFloat
    private let explicitCache: CoverImageCache?

    @State private var loadedImage: UIImage?
    @State private var loadedKey: String?
    @State private var isLoading = false

    public init(
        url: URL?,
        authHeader: String? = nil,
        title: String = "",
        cornerRadius: CGFloat = 8,
        cache: CoverImageCache? = nil
    ) {
        self.url = url
        self.authHeader = authHeader
        self.title = title
        self.cornerRadius = cornerRadius
        self.explicitCache = cache
    }

    private var resolvedCache: CoverImageCache {
        explicitCache ?? appEnvironment?.coverCache ?? .shared
    }

    private var cacheKey: String? {
        CoverImageCacheKey.cacheKey(url: url, authHeader: authHeader)
    }

    private var taskIdentifier: String {
        CoverImageCacheKey.taskIdentifier(url: url, authHeader: authHeader)
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack {
                placeholderView

                if let image = displayedImage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                        .transition(.opacity.animation(.easeOut(duration: 0.16)))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .aspectRatio(TaiyakuTheme.coverAspectRatio, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(TaiyakuTheme.coverBorder, lineWidth: 0.75)
        }
        .task(id: taskIdentifier) {
            await loadCoverIfNeeded()
        }
    }

    private var displayedImage: UIImage? {
        guard let key = cacheKey else { return nil }
        if loadedKey == key, let loadedImage {
            return loadedImage
        }
        return resolvedCache.image(forKey: key)
    }

    private var placeholderView: some View {
        ZStack {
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
                if !title.isEmpty {
                    Text(title)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 8)
                }
            }
        }
    }

    private func loadCoverIfNeeded() async {
        guard let url, let key = cacheKey else {
            loadedImage = nil
            loadedKey = nil
            return
        }

        if loadedKey != key {
            loadedImage = nil
            loadedKey = nil
        }

        let cache = resolvedCache
        if let cached = cache.image(forKey: key) {
            loadedImage = cached
            loadedKey = key
            return
        }

        isLoading = true
        defer { isLoading = false }

        do {
            let data: Data
            if url.isFileURL {
                data = try await Task.detached(priority: .utility) {
                    try Data(contentsOf: url)
                }.value
            } else {
                let request = CoverImageRequestBuilder.makeRequest(url: url, authHeader: authHeader)
                let (responseData, response) = try await CoverImageRequestBuilder.session.data(for: request)
                guard let http = response as? HTTPURLResponse,
                      (200...299).contains(http.statusCode)
                else {
                    return
                }
                data = responseData
            }

            try Task.checkCancellation()
            let decoded: UIImage? = await Task.detached(priority: .utility) {
                UIImage(data: data)
            }.value

            guard !Task.isCancelled, self.cacheKey == key, let decoded else { return }
            cache.store(decoded, forKey: key)
            loadedImage = decoded
            loadedKey = key
        } catch {
            // Leave editorial placeholder visible when offline or cover is unavailable.
        }
    }
}
#endif
