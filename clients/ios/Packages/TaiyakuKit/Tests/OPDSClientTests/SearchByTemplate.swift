import CoreModels
@testable import OPDSClient

extension OPDSAdapter {
    /// Asks the server as the app does, which keeps the address between the two steps.
    func search(
        _ query: String, template: String, authHeader: SourceAuthorization?
    ) async throws -> [OPDSSearchHit] {
        guard let url = Self.searchURL(template: template, query: query) else {
            throw OPDSError.invalidURL(template)
        }
        return try await search(at: url, authHeader: authHeader)
    }
}
