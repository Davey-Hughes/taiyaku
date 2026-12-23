import Foundation

/// Provides random-access page bytes and dimensions for a comic volume.
public protocol PageProvider: Sendable {
    var pageCount: Int { get }
    /// The long edge `pageData` fits pages inside, or `nil` when it gives them as they are.
    var fittedLongEdge: Int? { get }
    func pageData(at index: Int) async throws -> Data
    /// The page as it is stored. A long strip fitted by its height is left too narrow to read.
    func originalPageData(at index: Int) async throws -> Data
    /// A small thumbnail image for filmstrip previews, defaulting to `pageData(at:)`.
    func thumbnailData(at index: Int) async throws -> Data
    /// A rendition to measure, 512 px on the long edge where the source can give one, defaulting to `pageData(at:)`.
    func smallPageData(at index: Int) async throws -> Data
    func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)?
}

extension PageProvider {
    public var fittedLongEdge: Int? { nil }

    public func originalPageData(at index: Int) async throws -> Data {
        try await pageData(at: index)
    }

    public func thumbnailData(at index: Int) async throws -> Data {
        try await pageData(at: index)
    }

    public func smallPageData(at index: Int) async throws -> Data {
        try await pageData(at: index)
    }
}
