import Foundation
import Testing
import TestSupport
@testable import CoreModels
@testable import TaiyakuAPI

private final class ArrangementMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) throws -> (Int, Data)

    private static let lock = NSLock()
    private static nonisolated(unsafe) var handlers: [String: Handler] = [:]
    private static nonisolated(unsafe) var answeringURLs: [String: URL] = [:]

    static func register(host: String, answeringAs: URL?, handler: @escaping Handler) {
        lock.withLock {
            handlers[host] = handler
            answeringURLs[host] = answeringAs
        }
    }

    static func unregister(host: String) {
        lock.withLock {
            _ = handlers.removeValue(forKey: host)
            _ = answeringURLs.removeValue(forKey: host)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url,
              let handler = Self.lock.withLock({ Self.handlers[url.host ?? ""] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        do {
            let (status, data) = try handler(request, Self.body(of: request))
            let answeringURL = Self.lock.withLock { Self.answeringURLs[url.host ?? ""] } ?? url
            let response = HTTPURLResponse(url: answeringURL, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            result.append(buffer, count: read)
        }
        return result
    }
}

/// An HTTP server on 127.0.0.1 that redirects the arrangement's address to `localhost`, which is
/// another server to a client, and gives `answer` there.
private final class RedirectingServer: Sendable {
    let port: UInt16
    private let listener: Int32

    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

    init(answering status: Int, _ answer: String) throws {
        let (descriptor, boundPort) = try listenOnLoopback()
        listener = descriptor
        port = boundPort
        Thread.detachNewThread {
            while true {
                let client = accept(descriptor, nil, nil)
                guard client >= 0 else { return }
                var enabled: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
                let head = Self.readRequest(from: client)
                let reply = head.contains(" /elsewhere ")
                    ? "HTTP/1.1 \(status) Reply\r\nContent-Length: \(answer.utf8.count)\r\nConnection: close\r\n\r\n\(answer)"
                    : "HTTP/1.1 302 Found\r\nLocation: http://localhost:\(boundPort)/elsewhere\r\n"
                        + "Content-Length: 0\r\nConnection: close\r\n\r\n"
                _ = reply.withCString { write(client, $0, strlen($0)) }
                close(client)
            }
        }
    }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        close(listener)
    }

    /// Reads a whole request, body included, and returns its head.
    private static func readRequest(from client: Int32) -> String {
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            if let end = received.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: received[..<end.lowerBound], as: UTF8.self)
                let wanted = head.lowercased().components(separatedBy: "\r\n")
                    .first { $0.hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                if received.distance(from: end.upperBound, to: received.endIndex) >= wanted {
                    return head
                }
            }
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { return "" }
            received.append(buffer, count: count)
        }
    }
}

/// Runs `body` with a client whose server is `handler`, its answers saying they come from
/// `answeringAs` when that is given.
private func withServer(
    answeringAs: URL? = nil,
    _ handler: @escaping ArrangementMockURLProtocol.Handler,
    _ body: (TaiyakuClient) async throws -> Void
) async throws {
    let host = "arrangement-\(UUID().uuidString.lowercased()).example"
    ArrangementMockURLProtocol.register(host: host, answeringAs: answeringAs, handler: handler)
    defer { ArrangementMockURLProtocol.unregister(host: host) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ArrangementMockURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let baseURL = try #require(URL(string: "https://\(host)"))
    try await body(TaiyakuClient(baseURL: baseURL, credentials: .apiKey("token"), session: session))
}

private final class Recorded: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [(method: String, path: String, body: Data?)] = []

    func append(_ request: URLRequest, _ body: Data?) {
        lock.withLock {
            requests.append((request.httpMethod ?? "", request.url?.path ?? "", body))
        }
    }

    var all: [(method: String, path: String, body: Data?)] {
        lock.withLock { requests }
    }
}

private func contract(filePath: StaticString = #filePath) throws -> [String: Any] {
    var url = URL(fileURLWithPath: "\(filePath)")
    for _ in 0..<7 {
        url.deleteLastPathComponent()
    }
    url.appendPathComponent("docs/contracts/library-arrangement.json")
    return try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
}

private func decoded<T: Decodable>(_ type: T.Type, from object: Any) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object))
}

private func status(_ arrangement: String?) throws -> TaiyakuLibraryStatusDTO {
    let tail = arrangement.map { #", "arrangement": \#($0)"# } ?? ""
    let json = #"{"libraries": [{"id": 11, "name": "Volumes", "scanned": true}], "restricted": false\#(tail)}"#
    return try JSONDecoder().decode(TaiyakuLibraryStatusDTO.self, from: Data(json.utf8))
}

@Suite("LibraryArrangementAPITests")
struct LibraryArrangementAPITests {
    @Test func everySaveSendsTheContractsBodyAndReadsItsAnswer() async throws {
        let saves = try #require(try contract()["saves"] as? [String: Any])
        let cases = try #require(saves["cases"] as? [[String: Any]])
        let current = try #require(saves["current"])
        #expect(Set(cases.compactMap { $0["code"] as? Int }) == [200, 409, 400])

        for entry in cases {
            let name = try #require(entry["case"] as? String)
            let code = try #require(entry["code"] as? Int)
            let save = try #require(entry["save"] as? [String: Any])
            var answer = try #require(entry["answer"])
            if answer as? String == "current" { answer = current }
            let answerData: Data
            if let text = answer as? String {
                answerData = Data(text.utf8)
            } else {
                answerData = try JSONSerialization.data(withJSONObject: answer)
            }

            let recorded = Recorded()
            try await withServer({ request, body in
                recorded.append(request, body)
                return (code, answerData)
            }) { client in
                let result = try await client.saveLibraryArrangement(
                    base: try #require(save["base"] as? Int),
                    items: try decoded([LibraryArrangementItem].self, from: try #require(save["items"]))
                )
                switch code {
                case 200:
                    #expect(result == .stored(try decoded(LibraryArrangement.self, from: answer)), "\(name)")
                case 409:
                    #expect(result == .conflict(try decoded(LibraryArrangement.self, from: answer)), "\(name)")
                default:
                    #expect(result == .refused(try #require(answer as? String)), "\(name)")
                }
            }

            let sent = try #require(recorded.all.first)
            #expect(sent.method == "PUT")
            #expect(sent.path == "/api/me/library-arrangement")
            let sentBody = try #require(sent.body)
            let body = try #require(try JSONSerialization.jsonObject(with: sentBody) as? NSDictionary)
            #expect(body == save as NSDictionary, "\(name)")
        }
    }

    @Test func theStoredArrangementIsRead() async throws {
        let recorded = Recorded()
        try await withServer({ request, body in
            recorded.append(request, body)
            return (200, Data(#"{"revision": 4, "items": [{"kind":"group","id":7,"name":"Manga","libraries":[11]}]}"#.utf8))
        }) { client in
            let arrangement = try await client.fetchLibraryArrangement()
            #expect(arrangement == LibraryArrangement(
                revision: 4,
                items: [.group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11]))]
            ))
        }
        #expect(recorded.all.map(\.method) == ["GET"])
        #expect(recorded.all.map(\.path) == ["/api/me/library-arrangement"])
        #expect(TaiyakuLibraryGroup.id(sourceID: "s", remoteID: 7) == "s:group:7")

        // Unlike the status, an answer to these requests is read whole or not at all.
        try await withServer({ _, _ in
            (200, Data(#"{"revision": 4, "items": [{"kind":"shelf","id":11}]}"#.utf8))
        }) { client in
            await #expect(throws: TaiyakuAPIError.invalidResponse) {
                _ = try await client.fetchLibraryArrangement()
            }
        }
    }

    @Test func anyOtherAnswerThrows() async throws {
        for (code, error) in [(401, TaiyakuAPIError.unauthorized), (500, .httpStatus(500, "broken"))] {
            try await withServer({ _, _ in (code, Data("broken".utf8)) }) { client in
                await #expect(throws: error) { _ = try await client.fetchLibraryArrangement() }
                await #expect(throws: error) { _ = try await client.saveLibraryArrangement(base: 4, items: []) }
            }
        }
    }

    @Test func aStatusWithAnUnknownItemStillDecodes() throws {
        let read = try status(#"[{"kind":"shelf","id":3}, {"kind":"library","id":11}]"#)
        #expect(read.arrangement == [.library(11)])
    }

    @Test func aStatusWithoutAnArrangementDecodes() throws {
        #expect(try status(nil).arrangement == nil)
        #expect(try status("null").arrangement == nil)
        // A malformed arrangement must not fail the refresh that carries it.
        for malformed in ["5", "[5]", #"[{"kind":"group","id":7,"libraries":[]}]"#] {
            let read = try status(malformed)
            #expect(read.arrangement == nil, "\(malformed)")
            #expect(read.libraries.map(\.id) == [11])
        }
    }

    /// Taken for this server's, a 404 would say it is too old and a 200 that a save had landed.
    @Test(.needsLoopback) func aRedirectToAnotherServerIsRefused() async throws {
        let answers = [(404, ""), (200, #"{"revision": 4, "items": []}"#)]
        for (status, answer) in answers {
            let server = try RedirectingServer(answering: status, answer)
            defer { server.stop() }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let client = TaiyakuClient(baseURL: server.url, credentials: .apiKey("token"), session: session)

            await #expect(throws: ForeignServerRefusal.self, "\(status)") {
                _ = try await client.fetchLibraryArrangement()
            }
            await #expect(throws: ForeignServerRefusal.self, "\(status)") {
                _ = try await client.saveLibraryArrangement(base: 4, items: [])
            }
        }
    }

    @Test(.needsLoopback) func aMissingSeriesFromAnotherServerIsAFailedRead() async throws {
        let server = try RedirectingServer(answering: 404, "")
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let client = TaiyakuClient(baseURL: server.url, credentials: .apiKey("token"), session: session)

        await #expect(throws: TaiyakuAPIError.httpStatus(404, "")) {
            _ = try await client.fetchSeriesDetail(id: 1, libraryID: 11)
        }
    }

    @Test(.needsLoopback) func aMissingContinueListFromAnotherServerIsAFailedRead() async throws {
        let server = try RedirectingServer(answering: 404, "")
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let client = TaiyakuClient(baseURL: server.url, credentials: .apiKey("token"), session: session)

        await #expect(throws: TaiyakuAPIError.httpStatus(404, "")) {
            _ = try await client.fetchContinueList(sourceID: "src")
        }
    }

    @Test func anAnswerFromAnotherAddressIsRefused() async throws {
        let elsewhere = try #require(URL(string: "https://elsewhere.example/api/me/library-arrangement"))
        try await withServer(answeringAs: elsewhere, { _, _ in (404, Data()) }) { client in
            await #expect(throws: TaiyakuAPIError.invalidResponse) {
                _ = try await client.fetchLibraryArrangement()
            }
            await #expect(throws: TaiyakuAPIError.invalidResponse) {
                _ = try await client.saveLibraryArrangement(base: 4, items: [])
            }
        }
    }

    @Test func anOldServerHasNoArrangement() async throws {
        try await withServer({ _, _ in (404, Data()) }) { client in
            let arrangement = try await client.fetchLibraryArrangement()
            #expect(arrangement == nil)
        }
    }
}
