import Darwin
import Foundation
import os
import Testing
import TestSupport
@testable import ArchiveReader
@testable import CoreModels
@testable import TaiyakuAPI

/// Local TCP listener on loopback that accepts connections and never sends any bytes, simulating
/// a server whose address drops packets after the handshake.
final class BlackholeTCPServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let state = OSAllocatedUnfairLock<(stopped: Bool, acceptedCount: Int, clientFDs: [Int32])>(
        initialState: (false, 0, [])
    )

    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    var acceptedConnectionCount: Int {
        state.withLock(\.acceptedCount)
    }

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EADDRINUSE)
        }
        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard gotName == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop()
        }
    }

    private func acceptLoop() {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if state.withLock(\.stopped) {
                    return
                }
                continue
            }
            let keepOpen = state.withLock { box -> Bool in
                if box.stopped {
                    return false
                }
                box.acceptedCount += 1
                box.clientFDs.append(clientFD)
                return true
            }
            if !keepOpen {
                Darwin.close(clientFD)
                return
            }
        }
    }

    func stop() {
        let fdsToClose = state.withLock { box -> [Int32] in
            guard !box.stopped else { return [] }
            box.stopped = true
            let fds = box.clientFDs
            box.clientFDs.removeAll()
            return fds
        }
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        for fd in fdsToClose {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    deinit {
        stop()
    }
}

private final class TimeoutProbeURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlers = OSAllocatedUnfairLock<[String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)]>(
        initialState: [:]
    )

    static func makeSession(
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> (URLSession, String, @Sendable () -> Void) {
        let host = "timeout-probe-\(UUID().uuidString.lowercased()).example"
        handlers.withLock { $0[host] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TimeoutProbeURLProtocol.self]
        let session = URLSession(configuration: config)
        return (session, host, {
            _ = handlers.withLock { $0.removeValue(forKey: host) }
            session.invalidateAndCancel()
        })
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.handlers.withLock({ $0[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("Taiyaku client timeouts", .serialized, .timeLimit(.minutes(1)))
struct OfflineTimeoutTests {
    @Test("Catalogue, detail, progress, and direction requests use a 10 to 15 second timeout")
    func metadataRequestsUseShortTimeout() async throws {
        let recorded = OSAllocatedUnfairLock<[(String, TimeInterval)]>(initialState: [])
        let sidecarJSON = Data(#"{"taiyaku":1,"work":{"title":"Demo","reading":"rtl"},"hub":"jp","editions":{"jp":{"label":"JP","members":[{"path":"jp.cbz","sha256":"aaa","pages":10}],"spreads":[]}}}"#.utf8)
        let gridJSON = Data(#"{"series":[],"unfiled":[]}"#.utf8)
        let statusJSON = Data(#"{"libraries":[],"restricted":false}"#.utf8)
        let seriesDetailJSON = Data(#"{"series":{"id":1,"title":"S","works":0,"editions":1,"aligned":0,"added":0,"unread":0},"works":[]}"#.utf8)
        let meJSON = Data(#"{"user_id":7}"#.utf8)
        let directionsJSON = Data(#"{"user_id":7,"entries":[]}"#.utf8)
        let keyJSON = Data(#"{"secret":"tyk_12345"}"#.utf8)

        let (session, host, cleanup) = TimeoutProbeURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let key = "\(request.httpMethod ?? "GET") \(url.path)"
            recorded.withLock { $0.append((key, request.timeoutInterval)) }
            let status: Int
            let body: Data
            switch (request.httpMethod ?? "GET", url.path) {
            case ("GET", "/api/library/status"):
                status = 200; body = statusJSON
            case ("GET", "/api/library/series"), ("GET", "/api/library/search"):
                status = 200; body = gridJSON
            case ("GET", "/api/library/series/1"):
                status = 200; body = seriesDetailJSON
            case ("GET", "/api/works/demo"):
                status = 200; body = sidecarJSON
            case ("GET", "/api/works/demo/progress"):
                status = 204; body = Data()
            case ("PUT", "/api/works/demo/progress"):
                status = 204; body = Data()
            case ("GET", "/api/me"):
                status = 200; body = meJSON
            case ("GET", "/api/me/reading-direction"):
                status = 200; body = directionsJSON
            case ("PUT", "/api/me/reading-direction"):
                status = 204; body = Data()
            case ("POST", "/api/keys"):
                status = 200; body = keyJSON
            default:
                status = 200; body = Data()
            }
            return (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, body)
        }
        defer { cleanup() }

        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)")!,
            credentials: .apiKey("tyk_test"),
            session: session
        )

        _ = try await client.fetchLibraryStatus()
        _ = try await client.fetchLibraryGrid()
        _ = try await client.searchLibrary(query: "demo")
        _ = try await client.fetchSeriesDetail(id: 1)
        _ = try await client.fetchWorkDetail(slug: "demo")
        _ = try await client.fetchPositions(work: "demo")
        try await client.putProgress(work: "demo", edition: "jp", slot: 2)
        _ = try await client.fetchDirectionUserID()
        _ = try await client.fetchDirections()
        try await client.putDirection(
            DirectionWrite(
                target: .work(slug: "demo"),
                direction: .ltr,
                seed: false,
                writer: "7e3c4438-6cb3-45be-93fa-7717bbdd405d",
                sequence: 1
            )
        )
        _ = try await client.mintAPIKey(name: "iPad")

        let entries = recorded.withLock { $0 }
        #expect(entries.count == 11)
        for (route, timeout) in entries {
            #expect(
                timeout >= 10 && timeout <= 15,
                "Expected 10...15s timeout for \(route), got \(timeout)s"
            )
        }
    }

    @Test("Page, thumbnail, and file download requests keep their own limits")
    func pageAndFileRequestsKeepOwnTimeouts() async throws {
        let recorded = OSAllocatedUnfairLock<[(String, TimeInterval)]>(initialState: [])
        let (session, host, cleanup) = TimeoutProbeURLProtocol.makeSession { request in
            let url = try #require(request.url)
            recorded.withLock { $0.append((url.path, request.timeoutInterval)) }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data([0xFF, 0xD8]))
        }
        defer { cleanup() }

        let client = TaiyakuClient(
            baseURL: URL(string: "https://\(host)")!,
            credentials: .apiKey("tyk_test"),
            session: session
        )
        let provider = TaiyakuRemotePageProvider(
            client: client,
            work: "demo",
            edition: "jp",
            pageCount: 5,
            longEdge: 2200
        )

        _ = try await provider.pageData(at: 0)
        _ = try await provider.originalPageData(at: 0)
        _ = try await provider.thumbnailData(at: 0)

        let entries = recorded.withLock { $0 }
        #expect(entries.count == 3)
        for (path, timeout) in entries {
            #expect(timeout > 15 && timeout <= 30, "Expected page/thumb timeout in (15, 30] for \(path), got \(timeout)s")
        }

        let downloadReq = client.authorizedRequest(for: client.downloadURL(work: "demo", edition: "jp"))
        #expect(downloadReq.timeoutInterval == 60)
    }

    @Test("Hanging TCP server times out with URLError.timedOut", .needsLoopback)
    func blackholeServerTimesOut() async throws {
        let server = try BlackholeTCPServer()
        defer { server.stop() }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 0.4
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let client = TaiyakuClient(baseURL: server.baseURL, session: session)
        do {
            _ = try await client.fetchLibraryStatus()
            Issue.record("Expected timeout against hanging server")
        } catch let error as URLError {
            #expect(error.code == .timedOut)
        }
        #expect(server.acceptedConnectionCount == 1)
    }
}
