#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Foundation
import TaiyakuAPI
import Testing
import UIKit
@testable import ReaderEngine

/// Serves pages of set sizes, holding back the ones a test wants to load later.
final class StripProvider: PageProvider, @unchecked Sendable {
    let pageCount: Int
    private let pages: [Data]
    private let lock = NSLock()
    private var held: Set<Int>
    private var failure: (any Error)?
    private var pageFailures: [Int: any Error] = [:]
    private var hangingAfterFailure: Set<Int> = []
    private var requests: [Int] = []

    @MainActor
    init(sizes: [CGSize], held: Set<Int> = []) {
        var rendered: [String: Data] = [:]
        pages = sizes.map { size in
            let key = "\(size)"
            if let data = rendered[key] { return data }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let data = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
                // Not a grey, which decodes to a quarter of the memory.
                UIColor(red: 1, green: 0.95, blue: 0.85, alpha: 1).setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            rendered[key] = data
            return data
        }
        pageCount = sizes.count
        self.held = held
    }

    func release(_ indices: Set<Int>) {
        lock.withLock { held.subtract(indices) }
    }

    func hold(_ indices: Set<Int>) {
        lock.withLock { held.formUnion(indices) }
    }

    /// Makes every page asked for from now on fail, until called with `nil`.
    func fail(with error: (any Error)?) {
        lock.withLock { failure = error }
    }

    /// Makes only `indices` fail with `error` (or clears their per-page failure when `error == nil`).
    func fail(pages indices: Set<Int>, with error: (any Error)?) {
        lock.withLock {
            for index in indices {
                if let error {
                    pageFailures[index] = error
                } else {
                    pageFailures.removeValue(forKey: index)
                }
            }
        }
    }

    /// Makes the next request for each of `indices` fail, and holds back the ones after it.
    func failOnceThenHold(_ indices: Set<Int>, with error: any Error) {
        fail(pages: indices, with: error)
        lock.withLock { hangingAfterFailure.formUnion(indices) }
    }

    /// Every page asked for so far.
    var requestedPages: Set<Int> {
        Set(requestLog)
    }

    /// The same in the order asked, with every repeat.
    var requestLog: [Int] {
        lock.withLock { requests }
    }

    func pageData(at index: Int) async throws -> Data {
        lock.withLock { requests.append(index) }
        while lock.withLock({ held.contains(index) }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let failure = lock.withLock {
            if hangingAfterFailure.remove(index) != nil { held.insert(index) }
            return pageFailures[index] ?? failure
        }
        if let failure { throw failure }
        return pages[index]
    }

    func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { nil }
}

extension PagePrefetchCache {
    /// Loads a page the way a cell does, with a limit to how long that may take.
    @discardableResult
    nonisolated func load(
        _ page: Int,
        from provider: any PageProvider,
        at location: SourceLocation = #_sourceLocation
    ) async throws -> UIImage {
        let load = Task { try await image(for: page, editionKey: "raw", provider: provider) }
        return try await outcome(of: load, "page \(page) had loaded", at: location).get()
    }
}

/// What a page's cell shows.
enum PageDisplay: Equatable {
    case spinner
    case image
    case error
}

/// Drives the real reader controller in a window.
@MainActor
final class Reader {
    let controller: MangaReaderViewController
    let cache: PagePrefetchCache
    let collectionView: UICollectionView
    let provider: StripProvider
    let otherProvider: StripProvider
    private let server: PageServer?
    private let window: UIWindow
    private let sizes: [String: [CGSize]]
    private(set) var saved: [ReadingProgress] = []
    /// When the gesture behind each of them began.
    private(set) var savedBegan: [TimeInterval] = []
    private(set) var savedLandscapePages: [(editionKey: String, pages: Set<Int>)] = []
    private(set) var boundaries: [VolumeBoundaryDirection] = []

    init(
        pages: [CGSize],
        otherEditionPages: [CGSize] = [],
        initialPage: Int,
        heldPages: Set<Int> = [],
        heldOtherPages: Set<Int> = [],
        failedPages: [Int: any Error] = [:],
        initialLandscapePagesByEdition: [String: Set<Int>] = [:],
        streamMetadata: OPDSStreamMetadata? = nil,
        cachedPages: ClosedRange<Int>? = nil,
        viewport: CGSize = CGSize(width: 393, height: 852),
        layoutMode: PageLayoutMode = .vertical,
        readingDirection: ReadingDirection = .ltr,
        cache: PagePrefetchCache = PagePrefetchCache(),
        server: PageServer? = nil,
        isOtherEditionAvailable: Bool = true,
        workDetail: TaiyakuWorkDetail? = nil,
        notificationCenter: NotificationCenter = .default,
        editionMapper: @escaping EditionPageMapper = { _, page, _ in page }
    ) async throws {
        let raw = Edition(
            id: "v1:raw",
            key: "raw",
            label: "Raw",
            pageCount: pages.count,
            isDefault: true,
            volumeID: "v1",
            streamMetadata: streamMetadata
        )
        let en = Edition(id: "v1:en", key: "en", label: "English", pageCount: otherEditionPages.count, isDefault: false, volumeID: "v1")
        let editions = otherEditionPages.isEmpty ? [raw] : [raw, en]
        let volume = Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Vol 1", editions: editions)
        let rawProvider = StripProvider(sizes: pages, held: heldPages)
        for (page, error) in failedPages {
            rawProvider.fail(pages: [page], with: error)
        }
        let enProvider = StripProvider(sizes: otherEditionPages, held: heldOtherPages)

        let remoteProvider = server?.provider()

        self.cache = cache
        self.server = server
        sizes = ["raw": pages, "en": otherEditionPages]
        provider = rawProvider
        otherProvider = enProvider
        for page in cachedPages.map(Array.init) ?? [] {
            try await cache.load(page, from: rawProvider)
        }
        controller = MangaReaderViewController(
            volume: volume,
            editions: editions,
            initialEditionKey: "raw",
            initialPage: initialPage,
            preferences: ReaderPreferences(readingDirection: readingDirection, layoutMode: layoutMode),
            initialLandscapePagesByEdition: initialLandscapePagesByEdition,
            workDetail: workDetail,
            providerFactory: { edition in
                guard edition.key == "en" else { return remoteProvider ?? rawProvider }
                return isOtherEditionAvailable ? enProvider : nil
            },
            editionMapper: editionMapper,
            prefetchCache: cache
        )
        controller.notificationCenter = notificationCenter
        window = UIWindow(frame: CGRect(origin: .zero, size: viewport))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        collectionView = try #require(controller.view.subviews.first { $0 is UICollectionView } as? UICollectionView)
        controller.onProgressChange = { [weak self] progress, began in
            self?.saved.append(progress)
            self?.savedBegan.append(began)
        }
        controller.onLandscapePagesChange = { [weak self] editionKey, pages in
            self?.savedLandscapePages.append((editionKey, pages))
        }
        controller.onReachVolumeBoundary = { [weak self] direction, _, _ in self?.boundaries.append(direction) }
    }

    deinit {
        MainActor.assumeIsolated {
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    var page: Int { controller.currentSnapshot.currentPageIndex }
    var edition: String { controller.currentSnapshot.editionKey }
    var savedPages: [Int] { saved.map(\.pageIndex) }
    var offset: CGFloat { collectionView.contentOffset.y }
    var maxOffset: CGFloat { max(0, collectionView.contentSize.height - collectionView.bounds.height) }

    func release(_ pages: Set<Int>) {
        provider.release(pages)
    }

    private func frame(of page: Int) -> CGRect {
        collectionView.layoutAttributesForItem(at: IndexPath(item: page, section: 0))?.frame ?? .null
    }

    /// Distance from the top of the screen to the page's top edge.
    func top(of page: Int) -> CGFloat { frame(of: page).minY - offset }
    func bottom(of page: Int) -> CGFloat { frame(of: page).maxY - offset }
    func height(of page: Int) -> CGFloat { frame(of: page).height }
    /// Share of the page's height above the top of the screen.
    func fraction(of page: Int) -> CGFloat { -top(of: page) / height(of: page) }

    func cell(of page: Int) -> UICollectionViewCell? {
        let snapshot = controller.currentSnapshot
        guard let slot = SpreadLayoutCalculator.slotIndex(forPage: page, in: snapshot.slots) else { return nil }
        let item = SpreadLayoutCalculator.displayIndex(
            forSlot: slot,
            slotCount: snapshot.slots.count,
            direction: snapshot.readingDirection,
            mode: snapshot.layoutMode
        )
        return collectionView.cellForItem(at: IndexPath(item: item, section: 0))
    }

    func zoomView(of page: Int) -> UIScrollView? {
        cell(of: page)?.contentView.subviews.compactMap { $0 as? UIScrollView }.first
    }

    /// What the cell holding `page` shows, or `nil` when there is none. A pair counts as an image only
    /// once both halves have one.
    func display(of page: Int) -> PageDisplay? {
        guard let cell = cell(of: page),
              let slot = controller.currentSnapshot.slots.first(where: { $0.pageIndices.contains(page) })
        else { return nil }
        let labels = Self.descendants(of: cell.contentView).compactMap { $0 as? UILabel }
        if labels.contains(where: { !$0.isHidden }) { return .error }
        return images(of: page).count == slot.pageIndices.count ? .image : .spinner
    }

    /// The images in the cell holding `page`, its neighbour's in a spread included.
    func images(of page: Int) -> [UIImage] {
        guard let cell = cell(of: page) else { return [] }
        return Self.descendants(of: cell.contentView).compactMap { ($0 as? UIImageView)?.image }
    }

    /// Those of them the reader can see: a pair's page that waits for the other one is in the cell, hidden.
    func visibleImages(of page: Int) -> [UIImage] {
        guard let cell = cell(of: page) else { return [] }
        return Self.descendants(of: cell.contentView)
            .compactMap { $0 as? UIImageView }
            .filter { !$0.isHidden && $0.alpha > 0 }
            .compactMap(\.image)
    }

    private static func descendants(of view: UIView) -> [UIView] {
        // A spinner draws itself with an image view of its own.
        view.subviews.filter { !($0 is UIActivityIndicatorView) }.flatMap { [$0] + descendants(of: $0) }
    }

    /// Moves the strip the way a finger does: by offset, with no call into the controller.
    func scroll(by distance: CGFloat) {
        scroll(to: offset + distance)
    }

    func scroll(to offsetY: CGFloat) {
        collectionView.contentOffset = CGPoint(x: 0, y: offsetY)
        collectionView.layoutIfNeeded()
    }

    /// Scrolls down the way a finger does, a little at a time.
    func scrollDown(untilTopOf page: Int, isAt target: CGFloat, at location: SourceLocation = #_sourceLocation) throws {
        for _ in 0..<1000 {
            guard top(of: page) > target else { return }
            scroll(by: min(20, top(of: page) - target))
        }
        throw TimedOut("The top of page \(page) is still at \(top(of: page)) after 1000 scrolls", at: location)
    }

    /// Plays the events of the animation a step asks UIKit for, which never runs in a test process:
    /// its windows belong to no scene. Below full `progress` the animation is left unfinished.
    func playAnimation(toTopOf page: Int, progress: CGFloat = 1) {
        let distance = top(of: page) * progress
        for _ in 0..<10 {
            scroll(by: distance / 10)
        }
        if progress == 1 {
            controller.scrollViewDidEndScrollingAnimation(collectionView)
        }
    }

    func step(_ step: MangaNavigationStep) {
        switch step {
        case .forward: controller.stepForward(animated: false)
        case .backward: controller.stepBackward(animated: false)
        }
        collectionView.layoutIfNeeded()
    }

    /// Steps until `condition` holds. Steps that lead nowhere would hold the main thread, where no limit on
    /// the test's time could stop them.
    func step(
        _ step: MangaNavigationStep,
        at location: SourceLocation = #_sourceLocation,
        until condition: (Reader) -> Bool
    ) throws {
        for _ in 0..<100 {
            if condition(self) { return }
            self.step(step)
        }
        throw TimedOut("Still on page \(page) at offset \(offset) after 100 steps", at: location)
    }

    func resize(to size: CGSize) {
        window.frame = CGRect(origin: .zero, size: size)
        window.layoutIfNeeded()
    }

    func wait(
        _ what: String = "the reader got there",
        at location: SourceLocation = #_sourceLocation,
        for condition: (Reader) -> Bool
    ) async throws {
        try await waitUntil(what, at: location) { condition(self) }
    }

    func waitForHeights(of pages: ClosedRange<Int>, at location: SourceLocation = #_sourceLocation) async throws {
        try await wait("pages \(pages) had their heights", at: location) { reader in
            let sizes = reader.sizes[reader.edition] ?? []
            let width = reader.collectionView.bounds.width
            return pages.allSatisfy { page in
                let expected = max(width * sizes[page].height / sizes[page].width, 120)
                return abs(reader.height(of: page) - expected) < 1
            }
        }
        try await Task.sleep(for: .milliseconds(50))
    }
}
#endif
