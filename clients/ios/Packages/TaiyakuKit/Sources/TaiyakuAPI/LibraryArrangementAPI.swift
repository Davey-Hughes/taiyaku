import Foundation
import CoreModels

/// What the server said to a save of the arrangement.
public enum LibraryArrangementAnswer: Sendable, Equatable {
    case stored(LibraryArrangement)
    /// The save was not based on what is stored, which this is.
    case conflict(LibraryArrangement)
    /// The rule the save broke, in the server's words.
    case refused(String)
}

private struct LibraryArrangementSaveDTO: Encodable {
    let base: Int
    let items: [LibraryArrangementItem]
}

extension TaiyakuClient {
    private static let arrangementPath = "/api/me/library-arrangement"

    /// Fetches `GET /api/me/library-arrangement`, returning `nil` on `404`.
    public func fetchLibraryArrangement() async throws -> LibraryArrangement? {
        var request = metadataRequest(for: buildEndpointURL(encodedPath: Self.arrangementPath))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await performArrangementRequest(request)
        if response.statusCode == 404 {
            return nil
        }
        try validateSuccess(response, data: data)
        return try decodeArrangement(data)
    }

    /// Replaces the arrangement through `PUT /api/me/library-arrangement`, if
    /// `base` is still the stored revision.
    public func saveLibraryArrangement(
        base: Int,
        items: [LibraryArrangementItem]
    ) async throws -> LibraryArrangementAnswer {
        var request = metadataRequest(for: buildEndpointURL(encodedPath: Self.arrangementPath), method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(LibraryArrangementSaveDTO(base: base, items: items))
        let (data, response) = try await performArrangementRequest(request)
        switch response.statusCode {
        case 409:
            return .conflict(try decodeArrangement(data))
        case 400:
            return .refused(String(decoding: data, as: UTF8.self))
        default:
            try validateSuccess(response, data: data)
            return .stored(try decodeArrangement(data))
        }
    }

    private func decodeArrangement(_ data: Data) throws -> LibraryArrangement {
        do {
            return try JSONDecoder().decode(LibraryArrangement.self, from: data)
        } catch {
            throw TaiyakuAPIError.invalidResponse
        }
    }

    /// An answer from another server would pass for this account's: a 404 as
    /// a server too old to arrange, a 200 as a save that landed.
    private func performArrangementRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await performRawRequest(request, rejectForeignRedirect: true)
        guard cameFromOwnServer(response) == true else {
            throw TaiyakuAPIError.invalidResponse
        }
        return (data, response)
    }
}
