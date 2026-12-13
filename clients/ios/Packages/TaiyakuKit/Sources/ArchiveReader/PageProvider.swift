import Foundation

/// Provides random-access page bytes and dimensions for a comic volume.
public protocol PageProvider: Sendable {
    var pageCount: Int { get }
    func pageData(at index: Int) async throws -> Data
    func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)?
}
