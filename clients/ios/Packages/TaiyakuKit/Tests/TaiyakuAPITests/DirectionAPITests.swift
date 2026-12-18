import Foundation
import Testing
@testable import CoreModels
@testable import TaiyakuAPI

private final class DirectionAPIMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static nonisolated(unsafe) var handlers: [String: Handler] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler }
    }

    static func unregister(host: String) {
        lock.withLock { _ = handlers.removeValue(forKey: host) }
    }

    private static func handler(for host: String) -> Handler? {
        lock.withLock { handlers[host] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.handler(for: host)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let bodyData = Self.readBody(from: request)
        do {
            let (response, data) = try handler(request, bodyData)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read > 0 {
                result.append(buffer, count: read)
            } else {
                break
            }
        }
        return result
    }
}

private func makeDirectionMockSession(
    handler: @escaping DirectionAPIMockURLProtocol.Handler
) -> (session: URLSession, host: String, cleanup: @Sendable () -> Void) {
    let host = "dir-api-\(UUID().uuidString.lowercased()).example"
    DirectionAPIMockURLProtocol.register(host: host, handler: handler)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [DirectionAPIMockURLProtocol.self]
    let session = URLSession(configuration: config)
    return (session, host, { DirectionAPIMockURLProtocol.unregister(host: host) })
}

private func contractFixtureURL(filePath: StaticString = #filePath) -> URL {
    var url = URL(fileURLWithPath: "\(filePath)")
    for _ in 0..<7 {
        url.deleteLastPathComponent()
    }
    return url
        .appendingPathComponent("docs", isDirectory: true)
        .appendingPathComponent("contracts", isDirectory: true)
        .appendingPathComponent("reading-direction.json")
}

private final class LockedList<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ element: Element) {
        lock.withLock { items.append(element) }
    }

    func snapshot() -> [Element] {
        lock.withLock { items }
    }
}

@Suite("DirectionAPITests")
struct DirectionAPITests {
    @Test func directionWireContract() async throws {
        let fixtureURL = contractFixtureURL()
        let fixtureData = try Data(contentsOf: fixtureURL)
        let rootObject = try #require(
            try JSONSerialization.jsonObject(with: fixtureData) as? [String: Any]
        )

        // 1. Decode and re-encode the contract snapshot.
        let snapshotObj = try #require(rootObject["snapshot"])
        let snapshotData = try JSONSerialization.data(withJSONObject: snapshotObj)
        let decodedSnapshot = try JSONDecoder().decode(DirectionSnapshot.self, from: snapshotData)
        #expect(
            decodedSnapshot == DirectionSnapshot(
                userID: 7,
                entries: [
                    DirectionEntry(target: .series(42), direction: .rtl, revision: 1),
                ]
            )
        )

        // Explicit null direction in a snapshot entry decodes and re-encodes with explicit null.
        let clearedSnapshot = DirectionSnapshot(
            userID: 7,
            entries: [
                DirectionEntry(target: .series(42), direction: nil, revision: 2),
                DirectionEntry(target: .global, direction: .ltr, revision: 1),
            ]
        )
        let encodedClearedSnapshot = try JSONEncoder().encode(clearedSnapshot)
        let clearedSnapshotText = try #require(String(data: encodedClearedSnapshot, encoding: .utf8))
        #expect(clearedSnapshotText.contains(#""direction":null"#))
        #expect(try JSONDecoder().decode(DirectionSnapshot.self, from: encodedClearedSnapshot) == clearedSnapshot)

        // 2. Decode and re-encode every valid write in the contract fixture.
        let rawWrites = try #require(rootObject["writes"] as? [Any])
        #expect(rawWrites.count == 5)
        let expectedWrites: [DirectionWrite] = [
            DirectionWrite(
                target: .series(42),
                direction: .rtl,
                seed: false,
                writer: "7e3c4438-6cb3-45be-93fa-7717bbdd405d",
                sequence: 1
            ),
            DirectionWrite(
                target: .series(42),
                direction: nil,
                seed: false,
                writer: "7e3c4438-6cb3-45be-93fa-7717bbdd405d",
                sequence: 2
            ),
            DirectionWrite(
                target: .global,
                direction: .ltr,
                seed: true,
                writer: "7e3c4438-6cb3-45be-93fa-7717bbdd405d",
                sequence: 3
            ),
            DirectionWrite(
                target: .library(3),
                direction: .rtl,
                seed: false,
                writer: "8b78db4a-e014-4bcd-a216-f7ecf745b72b",
                sequence: 1
            ),
            DirectionWrite(
                target: .work(slug: "one-shot"),
                direction: .ltr,
                seed: false,
                writer: "8b78db4a-e014-4bcd-a216-f7ecf745b72b",
                sequence: 2
            ),
        ]

        for (index, rawWrite) in rawWrites.enumerated() {
            let writeData = try JSONSerialization.data(withJSONObject: rawWrite)
            let decoded = try JSONDecoder().decode(DirectionWrite.self, from: writeData)
            #expect(decoded == expectedWrites[index])

            let reencoded = try decoded.encodedWireData()
            let reencodedText = try #require(String(data: reencoded, encoding: .utf8))
            if decoded.direction == nil {
                #expect(reencodedText.contains(#""direction":null"#))
            }
            let roundTripped = try JSONDecoder().decode(DirectionWrite.self, from: reencoded)
            #expect(roundTripped == decoded)
        }

        // 3. Every invalid write in the contract fixture must be rejected.
        let rawInvalids = try #require(rootObject["invalid"] as? [Any])
        #expect(rawInvalids.count == 13)
        for (index, rawInvalid) in rawInvalids.enumerated() {
            let invalidData = try JSONSerialization.data(withJSONObject: rawInvalid)
            #expect(throws: Error.self, "Expected invalid fixture case \(index) to fail decoding") {
                _ = try JSONDecoder().decode(DirectionWrite.self, from: invalidData)
            }
        }

        // 4. Local targets and invalid semantic combinations must never encode for the wire.
        let localTargets: [DirectionTarget] = [
            .localSource,
            .localSeries("manga"),
            .localTitle("pub-1"),
        ]
        for localTarget in localTargets {
            let write = DirectionWrite(
                target: localTarget,
                direction: .rtl,
                seed: false,
                writer: "7e3c4438-6cb3-45be-93fa-7717bbdd405d",
                sequence: 1
            )
            #expect(throws: Error.self) {
                _ = try write.encodedWireData()
            }
        }
        #expect(throws: Error.self) {
            _ = try DirectionWrite(
                target: .global,
                direction: nil,
                seed: false,
                writer: "7e3c4438-6cb3-45be-93fa-7717bbdd405d",
                sequence: 1
            ).encodedWireData()
        }
        #expect(throws: Error.self) {
            _ = try DirectionWrite(
                target: .series(42),
                direction: nil,
                seed: true,
                writer: "7e3c4438-6cb3-45be-93fa-7717bbdd405d",
                sequence: 1
            ).encodedWireData()
        }

        // 5. Mock /api/me, GET /api/me/reading-direction, and PUT /api/me/reading-direction (204).
        let creds = TaiyakuCredentials.apiKey("tyk_direction_key")
        let expectedAuth = creds.authorizationHeaderValue
        let capturedPutBodies = LockedList<Data>()

        let (session, host, cleanup) = makeDirectionMockSession { request, body in
            let url = try #require(request.url)
            #expect(request.value(forHTTPHeaderField: "Authorization") == expectedAuth)
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)

            switch (request.httpMethod, url.path) {
            case ("GET", "/api/me"):
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                let meBody = Data(#"{"user_id":7,"admin":false,"can_download":true,"can_stream":true,"can_stamp":false}"#.utf8)
                return (response, meBody)

            case ("GET", "/api/me/reading-direction"):
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, snapshotData)

            case ("PUT", "/api/me/reading-direction"):
                #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
                if let body {
                    capturedPutBodies.append(body)
                }
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 204,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (response, Data())

            default:
                Issue.record("Unexpected request: \(request.httpMethod ?? "?") \(url.path)")
                let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
        }
        defer { cleanup() }

        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)")!,
            credentials: creds,
            session: session
        )

        let userID = try await client.fetchDirectionUserID()
        #expect(userID == 7)

        let snapshot = try await client.fetchDirections()
        #expect(snapshot == decodedSnapshot)

        let clearWrite = expectedWrites[1]
        try await client.putDirection(clearWrite)

        let putBodies = capturedPutBodies.snapshot()
        #expect(putBodies.count == 1)
        let sentBody = try #require(putBodies.first)
        let sentText = try #require(String(data: sentBody, encoding: .utf8))
        #expect(sentText.contains(#""direction":null"#))
        #expect(try JSONDecoder().decode(DirectionWrite.self, from: sentBody) == clearWrite)

        // Attempting to PUT a local target throws invalidWrite without hitting the network.
        let localWrite = DirectionWrite(
            target: .localTitle("pub-1"),
            direction: .ltr,
            seed: false,
            writer: "7e3c4438-6cb3-45be-93fa-7717bbdd405d",
            sequence: 4
        )
        do {
            try await client.putDirection(localWrite)
            Issue.record("Expected local target PUT to throw")
        } catch let error as DirectionAPIError {
            guard case .invalidWrite = error else {
                Issue.record("Expected invalidWrite, got \(error)")
                return
            }
        }
        #expect(capturedPutBodies.snapshot().count == 1)
    }

    @Test func directionAPIErrorDistinction() async throws {
        // 1. Unsupported GET 404 vs Rejected PUT 404 vs Account mismatch vs Unauthorized vs Non-204 PUT.
        let (session, host, cleanup) = makeDirectionMockSession { request, _ in
            let url = try #require(request.url)
            switch (request.httpMethod, url.path) {
            case ("GET", "/unsupported/api/me/reading-direction"):
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data("not found".utf8))
            case ("PUT", "/rejected/api/me/reading-direction"):
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data("target not found".utf8))
            case ("GET", "/mismatch/api/me/reading-direction"):
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(#"{"user_id":9,"entries":[]}"#.utf8)
                )
            case ("GET", "/unauth/api/me"):
                return (HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!, Data("unauthorized".utf8))
            case ("PUT", "/spa200/api/me/reading-direction"):
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("<html></html>".utf8))
            case ("GET", "/offline/api/me/reading-direction"):
                throw URLError(.notConnectedToInternet)
            case ("PUT", "/timeout/api/me/reading-direction"):
                throw URLError(.timedOut)
            default:
                return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        defer { cleanup() }

        let unsupportedClient = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/unsupported")!,
            credentials: .apiKey("tyk_test"),
            session: session
        )
        await #expect(throws: DirectionAPIError.unsupportedServer) {
            _ = try await unsupportedClient.fetchDirections()
        }

        let rejectedClient = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/rejected")!,
            credentials: .apiKey("tyk_test"),
            session: session
        )
        let write = DirectionWrite(
            target: .series(42),
            direction: .rtl,
            seed: false,
            writer: "7e3c4438-6cb3-45be-93fa-7717bbdd405d",
            sequence: 1
        )
        await #expect(throws: DirectionAPIError.targetRejected(.series(42))) {
            try await rejectedClient.putDirection(write)
        }

        let mismatchClient = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/mismatch")!,
            credentials: .apiKey("tyk_test"),
            session: session
        )
        await #expect(throws: DirectionAPIError.accountMismatch(expectedUserID: 7, actualUserID: 9)) {
            _ = try await mismatchClient.fetchDirections(expectedUserID: 7)
        }

        let unauthClient = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/unauth")!,
            credentials: .apiKey("tyk_bad"),
            session: session
        )
        await #expect(throws: DirectionAPIError.unauthorized) {
            _ = try await unauthClient.fetchDirectionUserID()
        }

        let spaClient = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/spa200")!,
            credentials: .apiKey("tyk_test"),
            session: session
        )
        await #expect(throws: DirectionAPIError.httpStatus(200, "<html></html>")) {
            try await spaClient.putDirection(write)
        }

        let offlineClient = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/offline")!,
            credentials: .apiKey("tyk_test"),
            session: session
        )
        await #expect(throws: DirectionAPIError.offline(.notConnectedToInternet)) {
            _ = try await offlineClient.fetchDirections()
        }

        let timeoutClient = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/timeout")!,
            credentials: .apiKey("tyk_test"),
            session: session
        )
        await #expect(throws: DirectionAPIError.offline(.timedOut)) {
            try await timeoutClient.putDirection(write)
        }

        // URL normalization for remote scopes strips default ports, trailing slashes, and uppercased host/scheme.
        #expect(
            DirectionScope.normalizeServerURL(URL(string: "HTTPS://Taiyaku.Example:443/sub/")!)
                == "https://taiyaku.example/sub"
        )
        #expect(
            DirectionScope.normalizeServerURL(URL(string: "http://Local.Host:80/")!)
                == "http://local.host"
        )
        #expect(
            DirectionScope.normalizeServerURL(URL(string: "https://taiyaku.example:8443/app///")!)
                == "https://taiyaku.example:8443/app"
        )
    }

    @Test func directionAPIRejectsForeignFinalURLResponses() async throws {
        let foreignURL = URL(string: "https://foreign.example/elsewhere")!
        let (session, host, cleanup) = makeDirectionMockSession { request, _ in
            let path = try #require(request.url?.path)
            switch (request.httpMethod, path) {
            case ("GET", "/plain404/api/me"):
                return (
                    HTTPURLResponse(url: foreignURL, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "text/plain"])!,
                    Data("not found".utf8)
                )
            case ("GET", "/json404/api/me/reading-direction"):
                return (
                    HTTPURLResponse(url: foreignURL, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(#"{"error":"not found"}"#.utf8)
                )
            case ("GET", "/html404/api/me/reading-direction"):
                return (
                    HTTPURLResponse(url: foreignURL, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!,
                    Data("<html>not found</html>".utf8)
                )
            case ("PUT", "/plain404/api/me/reading-direction"):
                return (
                    HTTPURLResponse(url: foreignURL, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "text/plain"])!,
                    Data("not found".utf8)
                )
            case ("PUT", "/nocontent204/api/me/reading-direction"):
                return (
                    HTTPURLResponse(url: foreignURL, statusCode: 204, httpVersion: nil, headerFields: nil)!,
                    Data()
                )
            default:
                return (HTTPURLResponse(url: foreignURL, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        defer { cleanup() }

        let write = DirectionWrite(
            target: .series(42),
            direction: .ltr,
            seed: false,
            writer: "7e3c4438-6cb3-45be-93fa-7717bbdd405d",
            sequence: 1
        )

        let plainClient = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/plain404")!,
            credentials: .apiKey("tyk_test"),
            session: session
        )
        await #expect(throws: DirectionAPIError.invalidResponse) {
            _ = try await plainClient.fetchDirectionUserID()
        }
        await #expect(throws: DirectionAPIError.invalidResponse) {
            try await plainClient.putDirection(write)
        }

        let jsonClient = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/json404")!,
            credentials: .apiKey("tyk_test"),
            session: session
        )
        await #expect(throws: DirectionAPIError.invalidResponse) {
            _ = try await jsonClient.fetchDirections()
        }

        let noAuthHTMLClient = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/html404")!,
            credentials: nil,
            session: session
        )
        await #expect(throws: DirectionAPIError.invalidResponse) {
            _ = try await noAuthHTMLClient.fetchDirections()
        }

        let noContentClient = TaiyakuClient(
            baseURL: URL(string: "https://\(host)/nocontent204")!,
            credentials: .apiKey("tyk_test"),
            session: session
        )
        await #expect(throws: DirectionAPIError.invalidResponse) {
            try await noContentClient.putDirection(write)
        }
    }
}
