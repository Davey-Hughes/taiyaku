import Foundation
import CoreModels

/// Distinct failure modes for reading-direction sync endpoints so callers can separate
/// older unsupported servers, rejected targets, transient offline errors, and account changes.
public enum DirectionAPIError: Error, LocalizedError, Sendable, Equatable {
    /// The server does not expose the reading-direction endpoint (`GET` returned 404).
    case unsupportedServer
    /// The target no longer exists or is no longer visible to this account (`PUT` returned 404).
    case targetRejected(DirectionTarget)
    /// The request failed due to network unavailability, timeout, or transport loss.
    case offline(URLError.Code)
    /// The server's verified user ID does not match the expected bound account.
    case accountMismatch(expectedUserID: Int, actualUserID: Int)
    /// The server rejected the request as unauthorized (HTTP 401).
    case unauthorized
    /// The write violated the wire contract before any HTTP request was sent.
    case invalidWrite(String)
    /// The server returned an unexpected HTTP status code.
    case httpStatus(Int, String)
    /// The server returned a non-HTTP response or malformed JSON payload.
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .unsupportedServer:
            return "This Taiyaku server does not support reading-direction sync."
        case .targetRejected(let target):
            return "Reading-direction target \(target) was not found or is no longer visible."
        case .offline(let code):
            return "Could not reach the Taiyaku server (URLError code \(code.rawValue))."
        case .accountMismatch(let expected, let actual):
            return "Taiyaku server account mismatch: expected user \(expected), got \(actual)."
        case .unauthorized:
            return "Authentication failed while syncing reading directions."
        case .invalidWrite(let reason):
            return "Refused to send invalid reading-direction write: \(reason)"
        case .httpStatus(let code, let body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "Taiyaku reading-direction API returned HTTP \(code)."
            }
            let snippet = trimmed.count > 200 ? String(trimmed.prefix(200)) + "…" : trimmed
            return "Taiyaku reading-direction API returned HTTP \(code): \(snippet)"
        case .invalidResponse:
            return "Received an invalid reading-direction response from the Taiyaku server."
        }
    }
}

private struct DirectionMeResponseDTO: Decodable {
    let userID: Int

    private enum CodingKeys: String, CodingKey {
        case userID = "user_id"
    }
}

extension TaiyakuClient {
    /// Verifies the authenticated account via `GET /api/me` and returns its `user_id`.
    public func fetchDirectionUserID() async throws -> Int {
        let url = buildEndpointURL(encodedPath: "/api/me")
        var request = metadataRequest(for: url, method: "GET")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await performDirectionRequest(request)

        switch response.statusCode {
        case 200...299:
            let decoded: DirectionMeResponseDTO
            do {
                decoded = try JSONDecoder().decode(DirectionMeResponseDTO.self, from: data)
            } catch {
                throw DirectionAPIError.invalidResponse
            }
            guard decoded.userID > 0 else {
                throw DirectionAPIError.invalidResponse
            }
            return decoded.userID
        case 401:
            throw DirectionAPIError.unauthorized
        case 404:
            throw DirectionAPIError.unsupportedServer
        default:
            let body = String(data: data, encoding: .utf8) ?? ""
            throw DirectionAPIError.httpStatus(response.statusCode, body)
        }
    }

    /// Fetches the current account's complete visible reading-direction snapshot via
    /// `GET /api/me/reading-direction`.
    public func fetchDirections() async throws -> DirectionSnapshot {
        let url = buildEndpointURL(encodedPath: "/api/me/reading-direction")
        var request = metadataRequest(for: url, method: "GET")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await performDirectionRequest(request)

        switch response.statusCode {
        case 200...299:
            do {
                return try JSONDecoder().decode(DirectionSnapshot.self, from: data)
            } catch {
                throw DirectionAPIError.invalidResponse
            }
        case 401:
            throw DirectionAPIError.unauthorized
        case 404:
            throw DirectionAPIError.unsupportedServer
        default:
            let body = String(data: data, encoding: .utf8) ?? ""
            throw DirectionAPIError.httpStatus(response.statusCode, body)
        }
    }

    /// Fetches `GET /api/me/reading-direction` and verifies the returned snapshot belongs to
    /// `expectedUserID`, throwing `DirectionAPIError.accountMismatch` otherwise.
    public func fetchDirections(expectedUserID: Int) async throws -> DirectionSnapshot {
        let snapshot = try await fetchDirections()
        guard snapshot.userID == expectedUserID else {
            throw DirectionAPIError.accountMismatch(
                expectedUserID: expectedUserID,
                actualUserID: snapshot.userID
            )
        }
        return snapshot
    }

    /// Sends one retry-safe write via `PUT /api/me/reading-direction`.
    /// Validates and encodes wire bytes before touching the network, and requires HTTP 204
    /// so non-API 200 fallbacks cannot falsely acknowledge a write.
    public func putDirection(_ write: DirectionWrite) async throws {
        let body: Data
        do {
            body = try write.encodedWireData()
        } catch {
            throw DirectionAPIError.invalidWrite(error.localizedDescription)
        }

        let url = buildEndpointURL(encodedPath: "/api/me/reading-direction")
        var request = metadataRequest(for: url, method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body

        let (data, response) = try await performDirectionRequest(request)

        switch response.statusCode {
        case 204:
            return
        case 401:
            throw DirectionAPIError.unauthorized
        case 404:
            throw DirectionAPIError.targetRejected(write.target)
        default:
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            throw DirectionAPIError.httpStatus(response.statusCode, bodyText)
        }
    }

    private func performDirectionRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            // A 404 or 204 from another server would falsely mark the source unsupported, discard
            // a frozen write, or acknowledge an unsaved choice.
            let (data, response) = try await performRawRequest(request, rejectForeignRedirect: true)
            guard let authorization,
                  let finalURL = response.url,
                  authorization.covers(finalURL)
            else {
                throw DirectionAPIError.invalidResponse
            }
            return (data, response)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError {
            if urlError.code == .cancelled {
                throw CancellationError()
            }
            throw DirectionAPIError.offline(urlError.code)
        } catch let apiError as TaiyakuAPIError where apiError == .invalidResponse {
            throw DirectionAPIError.invalidResponse
        }
    }
}
