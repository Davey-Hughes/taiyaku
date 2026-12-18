#if canImport(UIKit)
@testable import AppUI
import DownloadEngine
import Foundation
import Storage
import SwiftUI
import Testing
import UIKit

@MainActor
struct AuthenticatedCoverImageTests {
    @Test func testTransparentCachedCoverDoesNotShowPlaceholderText() throws {
        let cache = CoverImageCache()
        let url = URL(fileURLWithPath: "/unused-cached-cover.png")
        let key = try #require(CoverImageCacheKey.cacheKey(url: url, authHeader: nil))
        let artwork = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 96)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 16))
        }
        cache.store(artwork, forKey: key)

        let cached = try renderCover(url: url, cache: cache, title: "Novel", author: "Alice", width: 64)
        let cachedDifferentTitle = try renderCover(url: url, cache: cache, title: "Poems", author: "Alice", width: 64)
        let cachedDifferentAuthor = try renderCover(url: url, cache: cache, title: "Novel", author: "Bea", width: 64)
        #expect(cached == cachedDifferentTitle)
        #expect(cached == cachedDifferentAuthor)

        let missing = try renderCover(url: nil, cache: cache, title: "Novel", author: "Alice", width: 64)
        let missingDifferentTitle = try renderCover(url: nil, cache: cache, title: "Poems", author: "Alice", width: 64)
        let missingWithoutAuthor = try renderCover(url: nil, cache: cache, title: "Novel", author: nil, width: 64)
        #expect(cached != missing)
        #expect(missing != missingDifferentTitle)
        #expect(missing != missingWithoutAuthor)

        let compact = try renderCover(url: nil, cache: cache, title: "Novel", author: "Alice", width: 63)
        let compactWithoutAuthor = try renderCover(url: nil, cache: cache, title: "Novel", author: nil, width: 63)
        #expect(compact == compactWithoutAuthor)
    }

    @Test func testFailedCoverRecoversAfterCoverRefreshTokenBump() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cover-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let db = try DatabaseManager.inMemory()
        let dlStore = DownloadStore(database: db)
        let dlManager = DownloadManager(
            downloadStore: dlStore,
            downloadsDirectory: tempDir.appendingPathComponent("dl", isDirectory: true)
        )
        let cache = CoverImageCache(diskDirectory: tempDir.appendingPathComponent("disk", isDirectory: true))
        let env = AppEnvironment(
            database: db,
            downloadManager: dlManager,
            coverCache: cache,
            localStorageDirectory: tempDir.appendingPathComponent("local", isDirectory: true),
            epubCacheDirectory: tempDir.appendingPathComponent("epub", isDirectory: true),
            userDefaults: defaults
        )
        await env.storedPathRewrite?.value

        let coverFile = tempDir.appendingPathComponent("delayed-cover.png")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 300))
        let view = AuthenticatedCoverImage(
            url: coverFile,
            sourceID: "src-retry",
            title: "Delayed Cover",
            cache: cache
        )
        .frame(width: 150, height: 225)
        .environment(\.displayScale, 2)
        .environment(env)

        let host = UIHostingController(rootView: view)
        host.view.frame = window.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let sizedKey = try #require(
            CoverImageCacheKey.sizedCacheKey(url: coverFile, authHeader: nil, sourceID: "src-retry", maxPixelSize: 450)
        )
        // Initial load fails because the file does not exist yet.
        try await Task.sleep(for: .milliseconds(250))
        #expect(cache.image(forKey: sizedKey) == nil)

        // Make the cover image available on disk; reloadFromStore alone must not retry it.
        let greenPNG = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 360)).pngData { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 240, height: 360))
        }
        try greenPNG.write(to: coverFile)
        env.reloadFromStore()
        try await Task.sleep(for: .milliseconds(250))
        #expect(cache.image(forKey: sizedKey) == nil)

        // Bumping the cover refresh token retries the failed cover and caches/renders it.
        env.bumpCoverRefreshToken()
        for _ in 0..<150 {
            if cache.image(forKey: sizedKey) != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(cache.image(forKey: sizedKey) != nil)
    }

    private func renderCover(url: URL?, cache: CoverImageCache, title: String, author: String?, width: CGFloat) throws -> Data {
        let cover = AuthenticatedCoverImage(url: url, title: title, author: author, cache: cache)
            .frame(width: width, height: width * 1.5)
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: cover)
        renderer.scale = 1
        let image = try #require(renderer.uiImage)
        return try #require(image.pngData())
    }
}
#endif
