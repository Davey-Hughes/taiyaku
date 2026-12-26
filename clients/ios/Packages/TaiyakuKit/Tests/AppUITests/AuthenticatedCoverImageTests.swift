#if canImport(UIKit)
@testable import AppUI
import CoreModels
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
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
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
            CoverImageCacheKey.sizedCacheKey(url: coverFile, authHeader: nil, sourceID: "src-retry", maxPixelSize: 512)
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

    @Test(
        "A button with a cover in it reaches no further than the cover, whatever shape the image is",
        arguments: [
            CGSize(width: 300, height: 200),
            CGSize(width: 200, height: 300),
            CGSize(width: 100, height: 300),
        ]
    )
    func coversTakeTapsInsideTheirFrameOnly(imageSize: CGSize) throws {
        let stage = try Stage()
        let art = stage.cover("art", size: imageSize, color: .blue)
        let button = try buttonAround(AuthenticatedCoverImage(url: art, title: "Tale"), width: 120, on: stage)
        // The placeholder says the title, and would be as large as the cover it stands for.
        #expect(!button.label.contains("Tale"))
        #expect(abs(button.frame.width - 120) < 1 && abs(button.frame.height - 180) < 1, "\(button.frame)")
    }

    @Test(
        "A button with a cover's placeholder in it reaches no further than the cover, however large the text",
        arguments: [32, 40, 54, 112], [DynamicTypeSize.large, .accessibility5]
    )
    func placeholdersTakeTapsInsideTheirFrameOnly(width: CGFloat, textSize: DynamicTypeSize) throws {
        let placeholder = AuthenticatedCoverImage(url: nil, title: "A Tale of Some Length", author: "Alice")
            .environment(\.dynamicTypeSize, textSize)
        let button = try buttonAround(placeholder, width: width, on: Stage())
        #expect(button.label.contains("A Tale of Some Length"))
        #expect(abs(button.frame.width - width) < 1 && abs(button.frame.height - width * 1.5) < 1, "\(button.frame)")
    }

    /// How a change is animated: `around` the cover, whose width then goes through those in between, or `inside` it, at
    /// a width that is new at once.
    enum Motion: CaseIterable {
        case still, around, inside
    }

    @Test("A cover's first picture fades in")
    func firstPicturesFadeIn() async throws {
        let screen = try CoverScreen()
        defer { screen.close() }
        screen.show(screen.cover(try screen.file(.green)), width: 150)
        #expect(try await screen.watch(until: .green).isSuperset(of: [.grey, .greenish, .green]))
        #expect(screen.colors == [.green])
    }

    /// The file goes after the first load, so a cover that has to load again for its new width has nothing to show.
    @Test(
        "A cover keeps its picture as its width changes, also from one size it is decoded at to the next",
        arguments: [(150, 155), (160, 172), (172, 160), (172, 60)] as [(CGFloat, CGFloat)], Motion.allCases
    )
    func coversKeepTheirPictureAsTheirWidthChanges(widths: (CGFloat, CGFloat), motion: Motion) async throws {
        let screen = try CoverScreen()
        defer { screen.close() }
        let art = try screen.file(.green)
        screen.show(screen.cover(art), width: widths.0)
        try await screen.wait(for: .green)
        try FileManager.default.removeItem(at: art)

        screen.show(screen.cover(art), width: widths.1, motion: motion)
        #expect(try await screen.watch() == [.green])
    }

    /// As in a drag that begins while the covers are still being loaded.
    @Test("A first picture goes on fading in as the width changes", arguments: Motion.allCases)
    func firstPicturesGoOnAsTheirWidthChanges(motion: Motion) async throws {
        let screen = try CoverScreen()
        defer { screen.close() }
        let art = try screen.file(.green)
        screen.show(screen.cover(art), width: 160)
        try await screen.waitForAFade()
        try FileManager.default.removeItem(at: art)

        screen.show(screen.cover(art), width: 172, motion: motion)
        #expect(try await screen.watch(until: .green).isSubset(of: [.greenish, .green]))
        #expect(screen.colors == [.green])
    }

    /// The file changes its colour, which tells the picture of one size from that of the next.
    @Test(
        "A cover's next size takes the place of the one before without a fade",
        arguments: [false, true], Motion.allCases
    )
    func coversTakeTheirNextSizeWithoutAFade(inMemory: Bool, motion: Motion) async throws {
        let screen = try CoverScreen()
        defer { screen.close() }
        let art = try screen.file(.green)
        screen.show(screen.cover(art), width: 150)
        try await screen.wait(for: .green)
        if inMemory {
            try screen.remember(.blue, for: art, size: 768)
        } else {
            _ = try screen.file(.blue)
        }

        screen.show(screen.cover(art), width: 172, motion: motion)
        let seen = try await screen.watch(until: .blue)
        #expect(seen.contains(.blue))
        #expect(seen.isSubset(of: inMemory && motion != .around ? [.blue] : [.green, .blue]))
        #expect(screen.colors == [.blue])
    }

    @Test("A cover made anew at another width has its picture at once", arguments: [130, 150, 170] as [CGFloat])
    func coversMadeAnewTakeTheirPictureFromMemory(width: CGFloat) async throws {
        let screen = try CoverScreen()
        defer { screen.close() }
        let art = try screen.file(.green)
        screen.show(screen.cover(art), width: 142)
        try await screen.wait(for: .green)
        try FileManager.default.removeItem(at: art)

        screen.show(screen.cover(art).id("anew"), width: width)
        #expect(try await screen.watch() == [.green])
    }

    /// How a cover goes over to another one. `isFading` is while its first picture is still on its way in.
    struct Change {
        var width: CGFloat = 150
        var motion = Motion.still
        var isFading = false
    }

    enum OtherCover: CaseIterable {
        case address, version, source, signIn, fallback, fallbackAlone, inMemory, none
    }

    @Test(
        "A view used again for another cover never shows the one before",
        arguments: OtherCover.allCases, [
            Change(), Change(width: 172), Change(motion: .around),
            Change(isFading: true), Change(motion: .around, isFading: true),
        ]
    )
    func coversOfOthersAreNeverShown(other: OtherCover, change: Change) async throws {
        let screen = try CoverScreen()
        defer { screen.close() }
        let first = screen.address("tale", version: 1)
        let poems = screen.address("poems", version: 1)
        let signIn = SourceAuthorization(headerValue: "Bearer one", sourceURL: first)
        let otherSignIn = SourceAuthorization(headerValue: "Bearer two", sourceURL: first)
        screen.keepOnDisk(.green, for: first, signIn: signIn)
        let missing = screen.directory.appendingPathComponent("missing.png")

        let before = other == .fallback
            ? screen.cover(poems, fallback: try screen.file(.green), signIn: signIn)
            : screen.cover(first, signIn: signIn)
        screen.show(before, width: 150)
        if change.isFading { try await screen.waitForAFade() } else { try await screen.wait(for: .green) }

        let next = switch other {
        case .address: screen.cover(poems, signIn: signIn)
        case .version: screen.cover(screen.address("tale", version: 2), signIn: signIn)
        case .source: screen.cover(first, signIn: signIn, source: "t")
        case .signIn: screen.cover(first, signIn: otherSignIn)
        case .fallback: screen.cover(poems, fallback: missing, signIn: signIn)
        case .fallbackAlone: screen.cover(nil, fallback: missing, signIn: signIn)
        case .inMemory: screen.cover(poems, signIn: signIn)
        case .none: screen.cover(nil, signIn: signIn)
        }
        if other == .inMemory {
            for edge in CoverImageSizing.contractLongEdges {
                try screen.remember(.blue, for: poems, signIn: signIn, size: edge)
            }
        }
        screen.show(next, width: change.width, motion: change.motion)
        let seen = try await screen.watch(until: other == .inMemory ? .blue : nil)
        if other == .inMemory {
            // The fade that the first picture has begun may go on with the next one.
            #expect(seen.contains(.blue) && seen.isSubset(of: change.isFading ? [.blue, .bluish] : [.blue]), "\(seen)")
        } else {
            #expect(seen == [.grey])
        }
    }

    /// The loads are held at their files until the test lets them go on, so that it has their order in hand.
    @Test("A load of the cover before leaves the next one alone, whichever ends last", arguments: [false, true])
    func loadsOfTheCoverBeforeLeaveTheNextOneAlone(endsLast: Bool) async throws {
        let screen = try CoverScreen()
        defer { screen.close() }
        let (before, next) = (screen.address("tale", version: 1), screen.address("poems", version: 1))
        let (beforeGate, nextGate) = (LoadGate(), LoadGate())
        defer {
            beforeGate.open()
            nextGate.open()
        }
        let beforeCache = screen.newCache("before", gate: beforeGate)
        let nextCache = screen.newCache("next", gate: nextGate)
        screen.keepOnDisk(.green, for: before, signIn: nil, in: beforeCache)
        screen.keepOnDisk(.blue, for: next, signIn: nil, in: nextCache)
        beforeGate.close()
        screen.show(screen.cover(before, cache: beforeCache), width: 150)
        try await beforeGate.wait(holding: true)

        guard endsLast else {
            nextGate.close()
            screen.show(screen.cover(next, cache: nextCache), width: 150)
            beforeGate.open()
            try await nextGate.wait(holding: true)
            #expect(try await screen.watch() == [.grey])
            nextGate.open()
            #expect(try await screen.watch(until: .blue).isDisjoint(with: [.green, .greenish]))
            #expect(screen.colors == [.blue])
            return
        }
        // From memory, as the load that is held may have the only thread that loads run on.
        try screen.remember(.blue, for: next, size: 512, in: nextCache)
        screen.show(screen.cover(next, cache: nextCache), width: 150)
        try await screen.wait(for: .blue)
        // With the cache empty and a new width drawn, only the view itself can still have the picture.
        nextCache.clear()
        screen.show(screen.cover(next, cache: nextCache), width: 151)
        #expect(try await screen.watch() == [.blue])
        beforeGate.open()
        try await beforeGate.wait(holding: false)
        #expect(try await screen.watch() == [.blue])
    }

    /// The second cache is empty, as after the system has taken the memory back.
    @Test("A cover keeps its picture when a download brings it a fallback")
    func coversKeepTheirPictureWhenAFallbackComes() async throws {
        let screen = try CoverScreen()
        defer { screen.close() }
        let url = screen.address("tale", version: 1)
        screen.keepOnDisk(.green, for: url, signIn: nil)
        screen.show(screen.cover(url), width: 150)
        try await screen.wait(for: .green)

        let missing = screen.directory.appendingPathComponent("missing.png")
        screen.show(screen.cover(url, fallback: missing, cache: screen.newCache("empty")), width: 150)
        #expect(try await screen.watch() == [.green])
    }

    /// A package's tests have no app to send touches through, and `UIWindow.hitTest` does not see how far a SwiftUI
    /// button reaches. The button's accessibility frame does: it spans all that takes its taps.
    private func buttonAround(_ cover: some View, width: CGFloat, on stage: Stage) throws -> Stage.Element {
        let elements = try stage.elements(in: Button {} label: { cover.frame(width: width) }.buttonStyle(.plain))
        try #require(elements.count == 1)
        return elements[0]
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

/// Holds the loads that read a file from a cache while it is closed. None waits longer than 10 s, so a test that fails
/// leaves none behind.
private final class LoadGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = true
    private var held = 0

    func close() { condition.withLock { isOpen = false } }

    func open() {
        condition.withLock {
            isOpen = true
            condition.broadcast()
        }
    }

    func pass() {
        condition.withLock {
            held += 1
            let end = Date(timeIntervalSinceNow: 10)
            while !isOpen, condition.wait(until: end) {}
            held -= 1
        }
    }

    func wait(holding: Bool) async throws {
        func isHolding() -> Bool { condition.withLock { held > 0 } }
        for _ in 0..<250 where isHolding() != holding { try await Task.sleep(for: .milliseconds(20)) }
        try #require(isHolding() == holding)
    }
}

/// One cover in the middle of a window, told by the colours it is drawn in, and beside it a marker that is another one
/// after every change, as a tile's title would be. SwiftUI may draw a change a frame after it is made: the cover is
/// right if it changes in the same frame as the marker.
@MainActor
private final class CoverScreen {
    /// `grey` is the placeholder, or nothing. `greenish` is a green picture on its way in or out, whatever is under or
    /// over it, and `bluish` a blue one on its way in with nothing green there.
    enum Color { case green, blue, grey, greenish, bluish }

    private struct Look {
        /// Whether the marker is that of the last change.
        var isNew: Bool
        var colors: Set<Color>
        /// One of the cover's pixels.
        var pixel: [Int]
    }

    let directory: URL
    let cache: CoverImageCache
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
    private let host = UIHostingController(rootView: AnyView(EmptyView()))
    private let format = UIGraphicsImageRendererFormat()
    private var changes = 0
    private var colorsBefore: Set<Color> = []

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cover-screen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cache = CoverImageCache(diskDirectory: directory.appendingPathComponent("disk", isDirectory: true))
        format.scale = 1
        format.preferredRange = .standard
        // A phone's safe area would move the cover off the places that `colors` looks at.
        host.safeAreaRegions = []
        window.rootViewController = host
        window.makeKeyAndVisible()
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
        try? FileManager.default.removeItem(at: directory)
    }

    /// A cache of its own directory. Its disk asks for the time whenever it has read a file, and `gate` holds it there.
    func newCache(_ name: String, gate: LoadGate? = nil) -> CoverImageCache {
        CoverImageCache(diskDirectory: directory.appendingPathComponent(name, isDirectory: true)) {
            gate?.pass()
            return Date()
        }
    }

    /// Nothing answers at this address: what neither memory nor disk holds cannot be had.
    func address(_ work: String, version: Int) -> URL {
        URL(string: "http://127.0.0.1:1/api/library/works/\(work)/cover?v=\(version)")!
    }

    func file(_ color: UIColor) throws -> URL {
        let url = directory.appendingPathComponent("art.png")
        try png(color).write(to: url)
        return url
    }

    func keepOnDisk(
        _ color: UIColor, for url: URL, signIn: SourceAuthorization?, in other: CoverImageCache? = nil
    ) {
        for edge in CoverImageSizing.contractLongEdges {
            (other ?? cache).diskCache.store(
                png(color),
                for: CoverImageSizing.requestURL(for: url, targetPixelLongEdge: edge),
                authHeader: signIn,
                sourceID: "s"
            )
        }
    }

    func remember(
        _ color: UIColor, for url: URL, signIn: SourceAuthorization? = nil, size: Int, in other: CoverImageCache? = nil
    ) throws {
        let key = try #require(CoverImageCacheKey.sizedCacheKey(
            url: CoverImageSizing.requestURL(for: url, targetPixelLongEdge: size),
            authHeader: signIn,
            sourceID: "s",
            maxPixelSize: size
        ))
        let image = try #require(UIImage(data: png(color)))
        (other ?? cache).store(image, forKey: key, sourceID: "s", authHeader: signIn)
    }

    func cover(
        _ url: URL?,
        fallback: URL? = nil,
        signIn: SourceAuthorization? = nil,
        source: String = "s",
        cache: CoverImageCache? = nil
    ) -> AuthenticatedCoverImage {
        AuthenticatedCoverImage(
            url: url,
            fallbackURL: fallback,
            authHeader: signIn,
            sourceID: source,
            title: "Tale",
            cache: cache ?? self.cache
        )
    }

    func show(_ cover: some View, width: CGFloat, motion: AuthenticatedCoverImageTests.Motion = .still) {
        colorsBefore = colors
        changes += 1
        let animation = Animation.linear(duration: 0.25)
        host.rootView = AnyView(
            cover
                .transaction(value: changes) { if motion == .inside { $0.animation = animation } }
                .frame(width: width)
                .environment(\.displayScale, 2)
                .transaction(value: changes) { if motion == .around { $0.animation = animation } }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(SwiftUI.Color(white: changes.isMultiple(of: 2) ? 0 : 1))
        )
        host.view.layoutIfNeeded()
    }

    /// Until the cover is whole in `color` and at rest, which is some looks after its fade has ended.
    func wait(for color: Color) async throws {
        var pixels: [[Int]] = []
        for _ in 0..<150 {
            let look = self.look()
            pixels = look.isNew && look.colors == [color] ? pixels + [look.pixel] : []
            if pixels.count >= 4, Set(pixels.suffix(4)).count == 1 { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("The cover never came to rest in \(color)")
        throw CancellationError()
    }

    func waitForAFade() async throws {
        for _ in 0..<600 {
            if colors == [.greenish] { return }
            try await Task.sleep(for: .milliseconds(4))
        }
        Issue.record("The first picture never faded in")
        throw CancellationError()
    }

    /// All that is drawn with the marker of the last change, for longer than the animations here, and than a load that
    /// finds nothing, take. With `color`, it goes on until that is there, or for 3 s.
    func watch(until color: Color? = nil) async throws -> Set<Color> {
        let start = ContinuousClock.now
        var seen: Set<Color> = []
        var last: Set<Color> = []
        repeat {
            let look = self.look()
            if look.isNew {
                last = look.colors
                seen.formUnion(last)
            } else {
                // A first picture on its way in goes on until the change is drawn.
                let goesOn: Set<Color> = colorsBefore.contains(.greenish) ? [.grey, .greenish, .green] : colorsBefore
                #expect(look.colors.isSubset(of: goesOn), "The cover changed before the marker")
            }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now - start < .milliseconds(400)
            || (color.map { last != [$0] } ?? false) && ContinuousClock.now - start < .seconds(3)
        try #require(!seen.isEmpty, "The change was never drawn")
        return seen
    }

    var colors: Set<Color> { look().colors }

    /// What is drawn a little left and right of the cover's middle, above the placeholder's words, and in the corner,
    /// where the marker is.
    private func look() -> Look {
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image {
            window.layer.render(in: $0.cgContext)
        }
        var pixels = [UInt8](repeating: 0, count: 300 * 400 * 4)
        let context = CGContext(
            data: &pixels, width: 300, height: 400, bitsPerComponent: 8, bytesPerRow: 300 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.draw(image.cgImage!, in: CGRect(x: 0, y: 0, width: 300, height: 400))
        func pixel(_ x: Int, _ y: Int) -> [Int] {
            (0..<3).map { Int(pixels[(y * 300 + x) * 4 + $0]) }
        }
        let drawn = [130, 170].map { pixel($0, 165) }
        let colors = Set(drawn.map { color(red: $0[0], green: $0[1], blue: $0[2]) })
        return Look(
            // Nothing drawn is black, and the first marker is white.
            isNew: (pixel(4, 4)[0] < 128) == changes.isMultiple(of: 2),
            colors: colors.union(blendsContents ? [.greenish] : []),
            pixel: drawn[0]
        )
    }

    private func color(red: Int, green: Int, blue: Int) -> Color {
        if max(red, green, blue) - min(red, green, blue) <= 8 { return .grey }
        if green > 235, red < 20, blue < 20 { return .green }
        if blue > 235, red < 20, green < 20 { return .blue }
        return green > red + 8 ? .greenish : .bluish
    }

    /// Whether Core Animation fades a layer from one picture to the next. `render` draws only the next.
    private var blendsContents: Bool {
        var layers: [CALayer] = [window.layer]
        while let layer = layers.popLast() {
            for case let animation? in (layer.animationKeys() ?? []).map(layer.animation(forKey:)) {
                let keyPath = (animation as? CAPropertyAnimation)?.keyPath
                if animation is CATransition || keyPath == "contents" { return true }
            }
            layers += layer.sublayers ?? []
        }
        return false
    }

    private func png(_ color: UIColor) -> Data {
        let size = CGSize(width: 600, height: 900)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }
}
#endif
