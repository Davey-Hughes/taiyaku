import Foundation

/// Scopes reading-direction preferences to either a local device source or a verified
/// remote Taiyaku server account so replacing a server or account cannot cross-contaminate
/// cached values or replay pending edits.
public enum DirectionScope: Hashable, Sendable, Codable {
    case local(sourceID: String)
    case remote(sourceID: String, serverURL: String, userID: Int)

    /// Builds a remote scope with a canonically normalized server URL.
    public static func remote(sourceID: String, serverURL: URL, userID: Int) -> DirectionScope {
        .remote(
            sourceID: sourceID,
            serverURL: normalizeServerURL(serverURL),
            userID: userID
        )
    }

    /// Canonicalizes a Taiyaku server base URL (lowercased scheme/host, no default port,
    /// no trailing slash, no query/fragment) so equivalent URLs map to the same scope.
    public static func normalizeServerURL(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !scheme.isEmpty,
              !host.isEmpty
        else {
            return normalizeServerURL(url.absoluteString)
        }

        components.scheme = scheme
        components.host = host
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) {
            components.port = nil
        }

        var path = components.percentEncodedPath
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.percentEncodedPath = path
        components.query = nil
        components.fragment = nil

        return components.string ?? url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Canonicalizes a raw server URL string for scope identity.
    public static func normalizeServerURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed),
           let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
           components.scheme?.isEmpty == false,
           components.host?.isEmpty == false
        {
            // The other overload hands back what lacks either, so a looser check here never returns.
            return normalizeServerURL(url)
        }
        var fallback = trimmed
        while fallback.hasSuffix("/") {
            fallback.removeLast()
        }
        return fallback
    }

    /// The owning source identifier on this device.
    public var sourceID: String {
        switch self {
        case .local(let sourceID), .remote(let sourceID, _, _):
            sourceID
        }
    }

    /// Whether this scope syncs against a verified remote Taiyaku account.
    public var isRemote: Bool {
        if case .remote = self {
            return true
        }
        return false
    }

    public static func == (lhs: DirectionScope, rhs: DirectionScope) -> Bool {
        switch (lhs, rhs) {
        case let (.local(lhsSource), .local(rhsSource)):
            lhsSource == rhsSource
        case let (.remote(lhsSource, lhsURL, lhsUser), .remote(rhsSource, rhsURL, rhsUser)):
            lhsSource == rhsSource
                && lhsUser == rhsUser
                && normalizeServerURL(lhsURL) == normalizeServerURL(rhsURL)
        default:
            false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case let .local(sourceID):
            hasher.combine(0 as UInt8)
            hasher.combine(sourceID)
        case let .remote(sourceID, serverURL, userID):
            hasher.combine(1 as UInt8)
            hasher.combine(sourceID)
            hasher.combine(Self.normalizeServerURL(serverURL))
            hasher.combine(userID)
        }
    }
}

extension DirectionTarget {
    /// Whether this target represents a remote Taiyaku account preference that may cross the wire.
    public var isRemote: Bool {
        switch self {
        case .global, .library, .series, .work:
            true
        case .localSource, .localLibrary, .localSeries, .localTitle:
            false
        }
    }

    /// Whether this target satisfies the wire contract's identifier bounds.
    public var isValidRemoteTarget: Bool {
        switch self {
        case .global:
            true
        case .library(let id), .series(let id):
            id > 0
        case .work(let slug):
            !slug.isEmpty
        case .localSource, .localLibrary, .localSeries, .localTitle:
            false
        }
    }
}

/// Errors raised when encoding or validating reading-direction wire payloads.
public enum DirectionWireError: Error, LocalizedError, Sendable, Equatable {
    case localTargetNotAllowed(DirectionTarget)
    case invalidTarget(DirectionTarget)
    case invalidWriter(String)
    case invalidSequence(Int64)
    case invalidNullDirection(target: DirectionTarget, seed: Bool)
    case invalidRevision(Int64)
    case invalidUserID(Int)

    public var errorDescription: String? {
        switch self {
        case .localTargetNotAllowed(let target):
            return "Local reading-direction target \(target) cannot be encoded for server sync."
        case .invalidTarget(let target):
            return "Invalid remote reading-direction target: \(target)."
        case .invalidWriter(let writer):
            return "Reading-direction writer must be a 36-character UUID, got '\(writer)'."
        case .invalidSequence(let sequence):
            return "Reading-direction sequence must be positive, got \(sequence)."
        case .invalidNullDirection(let target, let seed):
            return "Null reading direction is not allowed for target \(target) (seed: \(seed))."
        case .invalidRevision(let revision):
            return "Reading-direction revision must be positive, got \(revision)."
        case .invalidUserID(let userID):
            return "Reading-direction user_id must be positive, got \(userID)."
        }
    }
}

private struct AnyCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

/// Strict wire representation for `DirectionTarget` matching `docs/contracts/reading-direction.json`.
/// Rejects unknown fields, local target kinds, non-positive IDs, and empty slugs.
private struct DirectionWireTarget: Codable, Hashable, Sendable {
    let target: DirectionTarget

    private enum CodingKeys: String, CodingKey {
        case kind
        case id
        case slug
    }

    init(_ target: DirectionTarget) {
        self.target = target
    }

    init(from decoder: Decoder) throws {
        let rawContainer = try decoder.container(keyedBy: AnyCodingKey.self)
        let presentKeys = Set(rawContainer.allKeys.map(\.stringValue))
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)

        switch kind {
        case "global":
            guard presentKeys == ["kind"] else {
                throw DecodingError.dataCorruptedError(
                    forKey: .kind,
                    in: container,
                    debugDescription: "Unexpected fields on global target: \(presentKeys)"
                )
            }
            self.target = .global

        case "library":
            guard presentKeys == ["kind", "id"] else {
                throw DecodingError.dataCorruptedError(
                    forKey: .kind,
                    in: container,
                    debugDescription: "Unexpected fields on library target: \(presentKeys)"
                )
            }
            let id = try container.decode(Int.self, forKey: .id)
            guard id > 0 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .id,
                    in: container,
                    debugDescription: "Library id must be positive, got \(id)"
                )
            }
            self.target = .library(id)

        case "series":
            guard presentKeys == ["kind", "id"] else {
                throw DecodingError.dataCorruptedError(
                    forKey: .kind,
                    in: container,
                    debugDescription: "Unexpected fields on series target: \(presentKeys)"
                )
            }
            let id = try container.decode(Int.self, forKey: .id)
            guard id > 0 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .id,
                    in: container,
                    debugDescription: "Series id must be positive, got \(id)"
                )
            }
            self.target = .series(id)

        case "work":
            guard presentKeys == ["kind", "slug"] else {
                throw DecodingError.dataCorruptedError(
                    forKey: .kind,
                    in: container,
                    debugDescription: "Unexpected fields on work target: \(presentKeys)"
                )
            }
            let slug = try container.decode(String.self, forKey: .slug)
            guard !slug.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .slug,
                    in: container,
                    debugDescription: "Work slug must not be empty"
                )
            }
            self.target = .work(slug: slug)

        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unsupported wire target kind '\(kind)'"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        guard target.isRemote else {
            throw DirectionWireError.localTargetNotAllowed(target)
        }
        guard target.isValidRemoteTarget else {
            throw DirectionWireError.invalidTarget(target)
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch target {
        case .global:
            try container.encode("global", forKey: .kind)
        case .library(let id):
            try container.encode("library", forKey: .kind)
            try container.encode(id, forKey: .id)
        case .series(let id):
            try container.encode("series", forKey: .kind)
            try container.encode(id, forKey: .id)
        case .work(let slug):
            try container.encode("work", forKey: .kind)
            try container.encode(slug, forKey: .slug)
        case .localSource, .localLibrary, .localSeries, .localTitle:
            throw DirectionWireError.localTargetNotAllowed(target)
        }
    }
}

/// One visible reading-direction entry returned by `GET /api/me/reading-direction`.
/// A `nil` direction represents an explicit visible clear; absence means never set or hidden.
public struct DirectionEntry: Hashable, Sendable, Codable {
    public let target: DirectionTarget
    public let direction: ReadingDirection?
    public let revision: Int64

    private enum CodingKeys: String, CodingKey {
        case target
        case direction
        case revision
    }

    public init(target: DirectionTarget, direction: ReadingDirection?, revision: Int64) {
        self.target = target
        self.direction = direction
        self.revision = revision
    }

    public init(from decoder: Decoder) throws {
        let rawContainer = try decoder.container(keyedBy: AnyCodingKey.self)
        let presentKeys = Set(rawContainer.allKeys.map(\.stringValue))
        guard presentKeys == ["target", "direction", "revision"] else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "DirectionEntry requires exact keys target, direction, revision; got \(presentKeys)"
                )
            )
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        let wireTarget = try container.decode(DirectionWireTarget.self, forKey: .target)
        let direction: ReadingDirection? = if try container.decodeNil(forKey: .direction) {
            nil
        } else {
            try container.decode(ReadingDirection.self, forKey: .direction)
        }
        let revision = try container.decode(Int64.self, forKey: .revision)
        guard revision > 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .revision,
                in: container,
                debugDescription: "Revision must be positive, got \(revision)"
            )
        }

        self.target = wireTarget.target
        self.direction = direction
        self.revision = revision
    }

    public func encode(to encoder: Encoder) throws {
        guard revision > 0 else {
            throw DirectionWireError.invalidRevision(revision)
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(DirectionWireTarget(target), forKey: .target)
        // Explicit encodeNil ensures clears serialize `"direction":null` rather than omitting the key.
        if let direction {
            try container.encode(direction, forKey: .direction)
        } else {
            try container.encodeNil(forKey: .direction)
        }
        try container.encode(revision, forKey: .revision)
    }
}

/// Complete visible reading-direction snapshot returned by `GET /api/me/reading-direction`.
public struct DirectionSnapshot: Hashable, Sendable, Codable {
    public let userID: Int
    public let entries: [DirectionEntry]

    private enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case entries
    }

    public init(userID: Int, entries: [DirectionEntry]) {
        self.userID = userID
        self.entries = entries
    }

    public init(from decoder: Decoder) throws {
        let rawContainer = try decoder.container(keyedBy: AnyCodingKey.self)
        let presentKeys = Set(rawContainer.allKeys.map(\.stringValue))
        guard presentKeys == ["user_id", "entries"] else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "DirectionSnapshot requires exact keys user_id, entries; got \(presentKeys)"
                )
            )
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        let userID = try container.decode(Int.self, forKey: .userID)
        guard userID > 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .userID,
                in: container,
                debugDescription: "Snapshot user_id must be positive, got \(userID)"
            )
        }
        let entries = try container.decode([DirectionEntry].self, forKey: .entries)
        self.userID = userID
        self.entries = entries
    }

    public func encode(to encoder: Encoder) throws {
        guard userID > 0 else {
            throw DirectionWireError.invalidUserID(userID)
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(userID, forKey: .userID)
        try container.encode(entries, forKey: .entries)
    }
}

/// Retry-safe wire write payload for `PUT /api/me/reading-direction`.
/// All fields are required on the wire; clearing an exception sends explicit `"direction":null`.
public struct DirectionWrite: Hashable, Sendable, Codable {
    public let target: DirectionTarget
    public let direction: ReadingDirection?
    public let seed: Bool
    public let writer: String
    public let sequence: Int64

    private enum CodingKeys: String, CodingKey {
        case target
        case direction
        case seed
        case writer
        case sequence
    }

    public init(
        target: DirectionTarget,
        direction: ReadingDirection?,
        seed: Bool,
        writer: String,
        sequence: Int64
    ) {
        self.target = target
        self.direction = direction
        self.seed = seed
        self.writer = writer
        self.sequence = sequence
    }

    /// Validates the 36-character canonical ASCII UUID shape enforced by the server contract.
    public static func isValidWriterUUID(_ writer: String) -> Bool {
        let bytes = Array(writer.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            switch index {
            case 8, 13, 18, 23:
                if byte != UInt8(ascii: "-") { return false }
            default:
                let isDigit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
                let isLowerHex = byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f")
                let isUpperHex = byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "F")
                if !(isDigit || isLowerHex || isUpperHex) { return false }
            }
        }
        return true
    }

    /// Validates all wire-contract invariants before serialization or acceptance.
    public func validate() throws {
        guard target.isRemote else {
            throw DirectionWireError.localTargetNotAllowed(target)
        }
        guard target.isValidRemoteTarget else {
            throw DirectionWireError.invalidTarget(target)
        }
        guard Self.isValidWriterUUID(writer) else {
            throw DirectionWireError.invalidWriter(writer)
        }
        guard sequence > 0 else {
            throw DirectionWireError.invalidSequence(sequence)
        }
        if direction == nil && (seed || target == .global) {
            throw DirectionWireError.invalidNullDirection(target: target, seed: seed)
        }
    }

    /// Encodes deterministic canonical JSON bytes suitable for durable frozen-request retries.
    public func encodedWireData() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public init(from decoder: Decoder) throws {
        let rawContainer = try decoder.container(keyedBy: AnyCodingKey.self)
        let presentKeys = Set(rawContainer.allKeys.map(\.stringValue))
        guard presentKeys == ["target", "direction", "seed", "writer", "sequence"] else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "DirectionWrite requires exact keys target, direction, seed, writer, sequence; got \(presentKeys)"
                )
            )
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        let wireTarget = try container.decode(DirectionWireTarget.self, forKey: .target)
        let direction: ReadingDirection? = if try container.decodeNil(forKey: .direction) {
            nil
        } else {
            try container.decode(ReadingDirection.self, forKey: .direction)
        }
        let seed = try container.decode(Bool.self, forKey: .seed)
        let writer = try container.decode(String.self, forKey: .writer)
        let sequence = try container.decode(Int64.self, forKey: .sequence)

        let write = DirectionWrite(
            target: wireTarget.target,
            direction: direction,
            seed: seed,
            writer: writer,
            sequence: sequence
        )
        do {
            try write.validate()
        } catch {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: error.localizedDescription,
                    underlyingError: error
                )
            )
        }
        self = write
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(DirectionWireTarget(target), forKey: .target)
        // Explicit encodeNil ensures clears serialize `"direction":null` rather than omitting the key.
        if let direction {
            try container.encode(direction, forKey: .direction)
        } else {
            try container.encodeNil(forKey: .direction)
        }
        try container.encode(seed, forKey: .seed)
        try container.encode(writer, forKey: .writer)
        try container.encode(sequence, forKey: .sequence)
    }
}
