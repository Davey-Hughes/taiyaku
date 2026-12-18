import CoreModels
import CryptoKit
import Foundation

/// Provides ephemeral, in-memory `URLSession`s scoped by credential fingerprint so authenticated
/// requests to a source, its covers, and streamed pages share a server session cookie without touching
/// `HTTPCookieStorage.shared`, while unauthenticated or explicitly cookie-less requests never
/// store or replay cookies. A request to a server other than the credential's own counts as
/// unauthenticated. A source without a credential gets a session too when its authorization
/// `keepsCookies`.
public final class AuthenticatedSessionPool: @unchecked Sendable {
    public static let shared = AuthenticatedSessionPool()

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    /// Holds a `URLSession` alive until every caller referencing this wrapper drops it, deferring
    /// `finishTasksAndInvalidate()` to `deinit` so concurrent `invalidate(...)` calls never race
    /// with task creation (which would raise an uncatchable `NSGenericException`).
    private final class ManagedSession: @unchecked Sendable {
        let session: URLSession

        init(session: URLSession) {
            self.session = session
        }

        deinit {
            session.finishTasksAndInvalidate()
        }
    }

    private let lock = NSLock()
    private let protocolClasses: [AnyClass]?
    private var sessionsByFingerprint: [String: ManagedSession] = [:]

    /// Ephemeral session that disables cookie storage and transmission completely.
    public let cookieLessSession: URLSession

    public convenience init() {
        self.init(protocolClasses: nil)
    }

    init(protocolClasses: [AnyClass]?) {
        self.protocolClasses = protocolClasses
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        if let protocolClasses {
            config.protocolClasses = protocolClasses
        }
        self.cookieLessSession = URLSession(configuration: config)
    }

    deinit {
        cookieLessSession.finishTasksAndInvalidate()
        let sessions = lock.withLock {
            let values = Array(sessionsByFingerprint.values)
            sessionsByFingerprint.removeAll()
            return values
        }
        withExtendedLifetime(sessions) {}
    }

    /// Returns a stable lowercase SHA-256 hex fingerprint of `authHeader`, or `"none"` when it has no session.
    ///
    /// The server is part of it: cookies ignore ports, so two servers on one host that take the same
    /// password would otherwise be sent each other's session cookie.
    public static func authFingerprint(for authHeader: SourceAuthorization?) -> String {
        guard let authHeader, authHeader.keepsCookies else {
            return "none"
        }
        let digest = SHA256.hash(data: Data("\(authHeader.origin)\0\(authHeader.headerValue ?? "")".utf8))
        var bytes: [UInt8] = []
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func managedSession(for authHeader: SourceAuthorization?) -> ManagedSession? {
        guard let authHeader, authHeader.keepsCookies else {
            return nil
        }
        let fingerprint = Self.authFingerprint(for: authHeader)
        return lock.withLock {
            if let existing = sessionsByFingerprint[fingerprint] {
                return existing
            }
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.httpShouldSetCookies = true
            config.httpCookieAcceptPolicy = .onlyFromMainDocumentDomain
            if let protocolClasses {
                config.protocolClasses = protocolClasses
            }
            let created = ManagedSession(session: URLSession(configuration: config))
            sessionsByFingerprint[fingerprint] = created
            return created
        }
    }

    private func managedSession(
        for authHeader: SourceAuthorization?,
        reaching url: URL?
    ) -> ManagedSession? {
        guard let authHeader, let url, authHeader.covers(url) else {
            return nil
        }
        return managedSession(for: authHeader)
    }

    /// Returns the ephemeral `URLSession` isolated to `authHeader`, or `cookieLessSession` when
    /// `authHeader` is absent or empty. Prefer `data(for:authHeader:allowCookies:)` or
    /// `download(for:authHeader:)` for network requests so the session stays retained across
    /// concurrent `invalidate(...)` calls.
    public func session(for authHeader: SourceAuthorization?) -> URLSession {
        managedSession(for: authHeader)?.session ?? cookieLessSession
    }

    /// Executes a `data(for:)` request while retaining the credential-scoped `ManagedSession` so
    /// concurrent `invalidate(...)` calls cannot invalidate the underlying `URLSession` before
    /// task creation.
    public func data(
        for request: URLRequest,
        authHeader: SourceAuthorization?,
        allowCookies: Bool = true,
        rejectForeignRedirect: Bool = false
    ) async throws -> (Data, URLResponse) {
        guard allowCookies, let managed = managedSession(for: authHeader, reaching: request.url) else {
            return try await cookieLessSession.data(
                for: request,
                authorization: authHeader,
                rejectForeignRedirect: rejectForeignRedirect
            )
        }
        defer { withExtendedLifetime(managed) {} }
        return try await managed.session.data(
            for: request,
            authorization: authHeader,
            rejectForeignRedirect: rejectForeignRedirect
        )
    }

    /// Executes a `download(for:)` request while retaining the credential-scoped `ManagedSession`.
    public func download(
        for request: URLRequest,
        authHeader: SourceAuthorization?
    ) async throws -> (URL, URLResponse) {
        guard let managed = managedSession(for: authHeader, reaching: request.url) else {
            return try await cookieLessSession.download(for: request, authorization: authHeader)
        }
        defer { withExtendedLifetime(managed) {} }
        return try await managed.session.download(for: request, authorization: authHeader)
    }

    /// Evicts the ephemeral session for `authHeader`; its underlying `URLSession` invalidates once
    /// all in-flight callers finish.
    public func invalidate(authHeader: SourceAuthorization?) {
        guard let authHeader, authHeader.keepsCookies else {
            return
        }
        let fingerprint = Self.authFingerprint(for: authHeader)
        let removed: ManagedSession? = lock.withLock {
            sessionsByFingerprint.removeValue(forKey: fingerprint)
        }
        withExtendedLifetime(removed) {}
    }

    /// Evicts all credential-scoped ephemeral sessions; each underlying `URLSession` invalidates
    /// once its in-flight callers finish.
    public func invalidateAll() {
        let removed: [ManagedSession] = lock.withLock {
            let values = Array(sessionsByFingerprint.values)
            sessionsByFingerprint.removeAll()
            return values
        }
        withExtendedLifetime(removed) {}
    }
}
