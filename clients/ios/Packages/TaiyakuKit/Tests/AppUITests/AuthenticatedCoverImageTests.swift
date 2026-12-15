#if canImport(UIKit)
import AppUI
import Foundation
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
