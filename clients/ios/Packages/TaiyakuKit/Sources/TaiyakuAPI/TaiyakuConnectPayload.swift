import Foundation

/// Parsed contents of a `taiyaku://connect` QR payload or bare `tyk_` API key.
public struct TaiyakuConnectPayload: Sendable, Equatable {
    public let serverURL: URL?
    public let apiKey: String

    public init(serverURL: URL?, apiKey: String) {
        self.serverURL = serverURL
        self.apiKey = apiKey
    }

    /// Parses either a `taiyaku://connect?url=...&key=tyk_...` deep link or a bare `tyk_...` API key.
    public static func parse(_ raw: String) throws -> TaiyakuConnectPayload {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TaiyakuConnectPayloadError.unsupportedPayload
        }

        if trimmed.hasPrefix("tyk_") {
            guard isValidAPIKey(trimmed) else {
                throw TaiyakuConnectPayloadError.invalidAPIKey
            }
            return TaiyakuConnectPayload(serverURL: nil, apiKey: trimmed)
        }

        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "taiyaku",
              components.host?.lowercased() == "connect",
              components.path.isEmpty || components.path == "/"
        else {
            throw TaiyakuConnectPayloadError.unsupportedPayload
        }

        let queryItems = components.queryItems ?? []
        guard let rawURL = queryItems.first(where: { $0.name == "url" })?.value else {
            throw TaiyakuConnectPayloadError.invalidServerURL
        }
        let serverURL = try validatedServerURL(from: rawURL)

        guard let rawKey = queryItems.first(where: { $0.name == "key" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              isValidAPIKey(rawKey)
        else {
            throw TaiyakuConnectPayloadError.invalidAPIKey
        }

        return TaiyakuConnectPayload(serverURL: serverURL, apiKey: rawKey)
    }

    private static func isValidAPIKey(_ key: String) -> Bool {
        key.hasPrefix("tyk_")
            && key.count > 4
            && key.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    private static func validatedServerURL(from rawURL: String) throws -> URL {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty
        else {
            throw TaiyakuConnectPayloadError.invalidServerURL
        }

        var path = components.percentEncodedPath
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.percentEncodedPath = path

        guard let url = components.url else {
            throw TaiyakuConnectPayloadError.invalidServerURL
        }
        return url
    }
}

/// Validation errors thrown by `TaiyakuConnectPayload.parse(_:)`.
public enum TaiyakuConnectPayloadError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedPayload
    case invalidServerURL
    case invalidAPIKey

    public var errorDescription: String? {
        switch self {
        case .unsupportedPayload:
            return "Unsupported QR payload. Scan a Taiyaku connect QR code or paste a tyk_ API key."
        case .invalidServerURL:
            return "Connect payload contains an invalid server URL."
        case .invalidAPIKey:
            return "Connect payload contains an invalid API key."
        }
    }
}
