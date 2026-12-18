import Foundation

/// Tells a long strip, read by scrolling down it, from a page read whole.
enum PageShape {
    static func isStrip(width: Int, height: Int) -> Bool {
        width > 0 && height > 2 * width
    }
}

/// What is known and held of a strip whose page came too narrow to read.
struct StripRecord: Sendable, Equatable {
    enum Failure: Sendable {
        /// The original could not be had.
        case fetch
        /// It came, and could not be read.
        case decode
    }

    /// What makes it worth asking again for an original that could not be had.
    enum RetryReason: Sendable {
        /// The reader has come to the strip once more.
        case visit
        /// The server has answered another request.
        case answer
    }

    /// How often each reason counts while the reader stays near. Without an end to it, a broken file would be
    /// asked for at every turn.
    static let retriesPerReason = 2

    /// Bytes the original takes as it came, once it has been fetched.
    var encodedBytes: Int?
    /// Memory its image takes decoded at reading width, once the original has been fetched.
    var decodedBytes: Int?
    var holdsEncoded = false
    var holdsDecoded = false
    /// Set while there is no reason to try for the original again. The reader keeps the narrow page.
    var failure: Failure?
    private(set) var retries: [RetryReason: Int] = [:]

    /// Has an original that could not be had asked for again, unless `reason` has led nowhere too often.
    mutating func retry(for reason: RetryReason) {
        guard failure == .fetch, retries[reason, default: 0] < Self.retriesPerReason else { return }
        retries[reason, default: 0] += 1
        failure = nil
    }

    /// Starts afresh, as with a strip that has never failed.
    mutating func forgetFailure() {
        failure = nil
        retries = [:]
    }
}

/// Which strips to keep at reading width, and what to do next to have more of them.
///
/// Originals are large, so they come one at a time: the pages on screen first, then the ones after them
/// in reading order. They are kept as they came, as far as there is room, so that a strip decoded
/// again needs no second download.
struct StripPlan: Sendable, Equatable {
    enum Step: Sendable, Hashable {
        case fetch(Int)
        case decode(Int)
    }

    let next: Step?
    let keptEncoded: Set<Int>
    let keptDecoded: Set<Int>

    /// - Parameters:
    ///   - pagesOnScreen: The reader's own page first.
    ///   - running: The step under way. It goes on unless the reader has left its page, or it is for a
    ///     later page while one on screen waits.
    ///   - settled: The pages that have loaded or failed to, strips or not. One still on its way may be a
    ///     strip, so nothing that would come after it is started.
    ///   - fetchesAhead: Whether to fetch pages that are not on screen yet.
    ///   - imageLimit: Memory one image may take, to go by while no original has been seen.
    ///   - room: Memory the strips may take. The images on screen may go beyond it, since their cells
    ///     hold them in any case.
    static func compute(
        pagesOnScreen: [Int],
        pageCount: Int,
        radius: Int,
        strips: [Int: StripRecord],
        running: Step?,
        settled: Set<Int>,
        fetchesAhead: Bool,
        imageLimit: Int,
        room: Int
    ) -> StripPlan {
        guard let readerPage = pagesOnScreen.first else {
            return StripPlan(next: nil, keptEncoded: [], keptDecoded: [])
        }
        let window = SpreadLayoutCalculator.prefetchIndices(around: readerPage, pageCount: pageCount, radius: radius)
        let ahead = window.filter { $0 > readerPage && !pagesOnScreen.contains($0) }
        // Twice the window (at least three pages when prefetching), so going back and forth keeps encoded originals at the edge.
        let farRadius = radius > 0 ? max(2 * radius, 3) : 0
        let others = SpreadLayoutCalculator
            .prefetchPriorityOrder(around: readerPage, pageCount: pageCount, radius: farRadius)
            .filter { !pagesOnScreen.contains($0) }
        let kept = keep(
            pagesOnScreen: pagesOnScreen,
            next: ahead.first,
            near: others.filter(window.contains),
            far: others.filter { !window.contains($0) },
            strips: strips,
            imageLimit: imageLimit,
            room: room
        )

        func step(for page: Int) -> Step? {
            guard let strip = strips[page], strip.failure == nil, !strip.holdsDecoded else { return nil }
            if strip.holdsEncoded {
                return kept.decoded.contains(page) ? .decode(page) : nil
            }
            return kept.encoded.contains(page) ? .fetch(page) : nil
        }

        let onScreenSteps = pagesOnScreen.compactMap(step)
        let aheadSteps = ahead.compactMap(step).filter { step in
            if case .fetch = step { return fetchesAhead }
            return true
        }
        let behindSteps = window.reversed().filter { $0 < readerPage }.compactMap(step).filter { step in
            if case .decode = step { return true }
            return false
        }

        let next: Step?
        if let running, case .decode = running {
            // Short, and not to be stopped half way: another would only wait behind it.
            next = running
        } else if let running, onScreenSteps.contains(running) || (onScreenSteps.isEmpty && aheadSteps.contains(running)) {
            next = running
        } else if !settled.contains(readerPage) {
            next = nil
        } else {
            let nextAhead = pagesOnScreen.allSatisfy(settled.contains)
                ? ahead.prefix(while: settled.contains).lazy.compactMap(step).first(where: aheadSteps.contains)
                : nil
            next = onScreenSteps.first ?? nextAhead ?? behindSteps.first
        }
        return StripPlan(next: next, keptEncoded: kept.encoded, keptDecoded: kept.decoded)
    }

    /// Shares the room out: the strips on screen, the next one ready to show, then originals before
    /// images, since an image can be made from its original again and an original has to be downloaded.
    private static func keep(
        pagesOnScreen: [Int],
        next: Int?,
        near: [Int],
        far: [Int],
        strips: [Int: StripRecord],
        imageLimit: Int,
        room: Int
    ) -> (encoded: Set<Int>, decoded: Set<Int>) {
        // One not fetched yet is taken to be as large as the largest so far, or it might be fetched only
        // to be dropped again. Compressed, a page takes about a byte for each of its pixels.
        let encodedGuess = strips.values.compactMap(\.encodedBytes).max() ?? imageLimit / 4
        let decodedGuess = strips.values.compactMap(\.decodedBytes).max() ?? imageLimit

        // The images on screen leave less room for others, and none of it is taken from the originals:
        // one dropped for an image on screen would be downloaded again a page later.
        var leftForOriginals = room
        var leftForImages = room
        var encoded: Set<Int> = []
        var decoded: Set<Int> = []
        func keepDecoded(_ page: Int) {
            guard let strip = strips[page], !decoded.contains(page) else { return }
            let size = strip.decodedBytes ?? decodedGuess
            guard size <= min(leftForImages, leftForOriginals) else { return }
            decoded.insert(page)
            leftForImages -= size
            leftForOriginals -= size
        }
        func keepEncoded(_ page: Int, always: Bool = false) {
            guard let strip = strips[page] else { return }
            let size = strip.encodedBytes ?? encodedGuess
            guard always || size <= leftForOriginals else { return }
            encoded.insert(page)
            leftForImages -= size
            leftForOriginals -= size
        }

        for page in pagesOnScreen where strips[page] != nil {
            decoded.insert(page)
            leftForImages -= strips[page]?.decodedBytes ?? decodedGuess
        }
        for page in pagesOnScreen { keepEncoded(page, always: strips[page]?.holdsDecoded == false) }
        if let next { keepDecoded(next) }
        for page in near { keepEncoded(page) }
        for page in near { keepDecoded(page) }
        for page in far { keepEncoded(page) }
        return (encoded, decoded)
    }
}
