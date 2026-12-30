import CoreGraphics
import CoreModels
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import AppUI

/// The covers of a server of its own host, kept in a directory of their own.
private final class CoverShelf {
    let directory: URL
    let cache: CoverImageCache
    let session: URLSession
    private let host = "covers-\(UUID().uuidString.lowercased()).example"

    /// `answer` is what the server says to every request.
    init(directory: URL? = nil, answer: @escaping AppUITestURLProtocol.Handler = { _ in throw URLError(.notConnectedToInternet) }) {
        self.directory = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("cover-edge-\(UUID().uuidString)", isDirectory: true)
        cache = CoverImageCache(diskDirectory: self.directory)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AppUITestURLProtocol.self]
        session = URLSession(configuration: configuration)
        AppUITestURLProtocol.register(host: host, handler: answer)
    }

    deinit {
        AppUITestURLProtocol.unregister(host: host)
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: directory)
    }

    func url(_ path: String) -> URL {
        URL(string: "https://\(host)\(path)")!
    }

    func signIn(_ name: String) throws -> SourceAuthorization {
        try #require(SourceAuthorization(headerValue: "Bearer \(name)", sourceURL: url("/")))
    }

    static func response(_ request: URLRequest, status: Int) throws -> HTTPURLResponse {
        try #require(HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct AuthenticatedCoverImageEdgeTests {
    private func picture() throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: 40, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let data = NSMutableData()
        let file = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(file, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(file))
        return data as Data
    }

    // MARK: - Sign-ins

    @Test func theCoversOfASignInGoFromItsSourceAndTheOthersStay() throws {
        let shelf = CoverShelf()
        let (old, new) = (try shelf.signIn("old"), try shelf.signIn("new"))
        let url = shelf.url("/cover.jpg")
        func covers() -> [String] {
            let signIns: [(name: String, signIn: SourceAuthorization?)] = [("old", old), ("new", new), ("none", nil)]
            var found: [String] = []
            for (name, signIn) in signIns {
                for source in ["a", "b"]
                where shelf.cache.cachedDiskData(for: url, authHeader: signIn, sourceID: source) != nil {
                    found.append("\(name) \(source)")
                }
            }
            return found
        }
        for signIn in [old, new, nil] {
            for source in ["a", "b"] {
                shelf.cache.diskCache.store(Data([1]), for: url, authHeader: signIn, sourceID: source)
            }
        }
        #expect(covers() == ["old a", "old b", "new a", "new b", "none a", "none b"])

        shelf.cache.removeEntries(forSourceID: "a", authHeader: old)
        #expect(covers() == ["old b", "new a", "new b", "none a", "none b"])

        // A source that gets its first sign-in gives up the covers it had without one.
        shelf.cache.removeEntries(forSourceID: "a", authHeader: nil)
        #expect(covers() == ["old b", "new a", "new b", "none b"])
    }

    @Test func aPictureOnTheDeviceIsLookedForWithoutTheSignIn() throws {
        let shelf = CoverShelf()
        let signIn = try shelf.signIn("reader")
        let file = shelf.directory.appendingPathComponent("thumb.jpg")
        #expect(CoverImageCacheKey.fallbackAuthHeader(for: file, authHeader: signIn) == nil)
        #expect(CoverImageCacheKey.fallbackAuthHeader(for: shelf.url("/thumb.jpg"), authHeader: signIn) == signIn)
    }

    // MARK: - Without the server

    @Test func theLargestSmallerCoverStandsInWhenTheServerCannotBeReached() throws {
        let shelf = CoverShelf()
        let signIn = try shelf.signIn("reader")
        let url = shelf.url("/api/library/works/moon/cover?v=1")
        func standIn(for pixels: Int, signIn: SourceAuthorization?) -> Data? {
            shelf.cache.offlineFallbackDiskData(for: url, targetPixelLongEdge: pixels, authHeader: signIn, sourceID: "a")?.data
        }
        #expect(standIn(for: 768, signIn: signIn) == nil)

        for (pixels, data) in [(256, Data([1])), (512, Data([2]))] {
            shelf.cache.diskCache.store(
                data, for: CoverImageSizing.requestURL(for: url, targetPixelLongEdge: pixels), authHeader: signIn, sourceID: "a"
            )
        }
        #expect(standIn(for: 768, signIn: signIn) == Data([2]))
        #expect(standIn(for: 512, signIn: signIn) == Data([1]))
        #expect(standIn(for: 768, signIn: nil) == nil)
        // While the server can be reached, a smaller cover is no answer.
        #expect(shelf.cache.cachedDiskData(for: url, targetPixelLongEdge: 768, authHeader: signIn, sourceID: "a") == nil)
    }

    enum Trouble: CaseIterable {
        case noConnection, serverError, noPicture
    }

    @Test(arguments: Trouble.allCases)
    func aCoverStaysWhenItsServerDoesNotGiveAnother(trouble: Trouble) async throws {
        let picture = try picture()
        let shelf = CoverShelf { request in
            switch trouble {
            case .noConnection: throw URLError(.notConnectedToInternet)
            case .serverError: (try CoverShelf.response(request, status: 500), picture)
            case .noPicture: (try CoverShelf.response(request, status: 200), Data("<html>".utf8))
            }
        }
        let url = shelf.url("/cover.jpg")
        shelf.cache.diskCache.store(Data([1]), for: url, authHeader: nil, sourceID: "a")

        let result = await shelf.cache.fetchRemoteCover(url: url, authHeader: nil, sourceID: "a", session: shelf.session)
        guard case .failed = result else {
            Issue.record("The answer was taken for a cover: \(result)")
            return
        }
        #expect(shelf.cache.cachedDiskData(for: url, authHeader: nil, sourceID: "a")?.data == Data([1]))
    }

    // MARK: - What the disk holds

    @Test func aCoverIsAskedForOnlyIfItHasChangedSinceItsDate() async throws {
        let asked = OSAllocatedUnfairLock<[String?]>(initialState: [])
        let shelf = CoverShelf { request in
            asked.withLock { $0.append(request.value(forHTTPHeaderField: "If-Modified-Since")) }
            return (try CoverShelf.response(request, status: 304), Data())
        }
        let (dated, undated) = (shelf.url("/dated.jpg"), shelf.url("/undated.jpg"))
        let date = "Tue, 01 Dec 2026 10:00:00 GMT"
        shelf.cache.diskCache.store(Data([1]), for: dated, authHeader: nil, sourceID: "a", lastModified: date)
        shelf.cache.diskCache.store(Data([2]), for: undated, authHeader: nil, sourceID: "a")
        for url in [dated, undated] {
            let held = try #require(shelf.cache.cachedDiskData(for: url, authHeader: nil, sourceID: "a"))
            _ = await shelf.cache.revalidateCover(held, authHeader: nil, sourceID: "a", session: shelf.session)
        }
        #expect(asked.withLock { $0 } == [date, nil])
    }

    @Test func aCoverWhoseDateIsLostIsShownAndCheckedAgain() throws {
        let shelf = CoverShelf()
        let url = shelf.url("/cover.jpg")
        shelf.cache.diskCache.store(Data([1]), for: url, authHeader: nil, sourceID: "a")
        #expect(shelf.cache.cachedDiskData(for: url, authHeader: nil, sourceID: "a")?.isFresh == true)

        let files = try #require(FileManager.default.enumerator(at: shelf.directory, includingPropertiesForKeys: nil))
        let notes = files.compactMap { $0 as? URL }.filter { $0.pathExtension == "meta" }
        #expect(notes.count == 1)
        for note in notes { try FileManager.default.removeItem(at: note) }

        let held = try #require(shelf.cache.cachedDiskData(for: url, authHeader: nil, sourceID: "a"))
        #expect(held.data == Data([1]))
        #expect(!held.isFresh)
    }

    @Test func aCoverThatCannotBeKeptIsStillShown() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cover-edge-\(UUID().uuidString)")
        try Data().write(to: file)
        let picture = try picture()
        // A file stands where the directory of the covers would be.
        let shelf = CoverShelf(directory: file) { (try CoverShelf.response($0, status: 200), picture) }
        let url = shelf.url("/cover.png")

        let result = await shelf.cache.fetchRemoteCover(url: url, authHeader: nil, sourceID: "a", session: shelf.session)
        guard case .fetched(let data, _) = result else {
            Issue.record("The cover is lost: \(result)")
            return
        }
        #expect(CoverImageDecoder.decodeCGImage(from: data, maxPixelSize: 512)?.height == 60)
        #expect(shelf.cache.cachedDiskData(for: url, authHeader: nil, sourceID: "a") == nil)
    }

    @Test func aSizeOnDiskIsNeverBelowNothing() {
        #expect(TaiyakuFormatters.byteCount(-5_000_000) == TaiyakuFormatters.byteCount(0))
        #expect(TaiyakuFormatters.byteCount(5_000_000) != TaiyakuFormatters.byteCount(0))
    }
}
