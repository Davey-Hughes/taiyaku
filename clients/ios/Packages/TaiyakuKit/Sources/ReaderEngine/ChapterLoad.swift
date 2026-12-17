import Foundation

/// Which load of a chapter a document belongs to.
///
/// A chapter can be asked for while another one is still arriving, and the document that is replaced can
/// still say that it is ready. Each load therefore has a number, and the number is part of the address: a
/// document cannot lose it, and an earlier load of the same chapter has another one.
enum ChapterLoad {
    private static let queryItemName = "taiyaku_load"

    static func address(of chapter: URL, load: UInt64) -> URL {
        chapter.appending(queryItems: [URLQueryItem(name: queryItemName, value: String(load))])
    }

    static func number(in address: String?) -> UInt64? {
        address
            .flatMap { URLComponents(string: $0)?.queryItems }?
            .last { $0.name == queryItemName }?
            .value
            .flatMap { UInt64($0) }
    }
}

/// Takes one "ready" for each load, whether the chapter sends it or the reader asks for it.
struct ChapterReadiness {
    private var readyLoad: UInt64?

    /// Whether the reader is to act on a "ready" of `load`, while it waits for `currentLoad`.
    mutating func takes(_ load: UInt64?, currentLoad: UInt64) -> Bool {
        guard load == currentLoad, readyLoad != currentLoad else { return false }
        readyLoad = currentLoad
        return true
    }
}
