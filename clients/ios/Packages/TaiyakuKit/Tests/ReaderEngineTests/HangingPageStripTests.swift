#if canImport(UIKit)
import ArchiveReader
import CoreGraphics
import CoreModels
import Darwin
import Foundation
import ImageIO
import os
import Testing
import TestSupport
import UIKit
import UniformTypeIdentifiers
@testable import ReaderEngine
@testable import TaiyakuAPI

/// Loopback HTTP server that serves strip PNGs for normal pages and accepts without replying for
/// pages in `hangingPages`, reproducing a hanging page request over a real TCP socket.
private final class SelectiveHangHTTPServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let hangingPages: Set<Int>
    private let fittedPNG: Data
    private let originalPNG: Data

    private struct State {
        var stopped = false
        var clientFDs: [Int32] = []
        var fittedRequests: [Int] = []
        var originalRequests: [Int] = []
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    var originalRequests: [Int] {
        state.withLock(\.originalRequests)
    }

    var fittedRequests: [Int] {
        state.withLock(\.fittedRequests)
    }

    init(hangingPages: Set<Int>, fittedPNG: Data, originalPNG: Data) throws {
        self.hangingPages = hangingPages
        self.fittedPNG = fittedPNG
        self.originalPNG = originalPNG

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
        guard Darwin.listen(fd, 32) == 0 else {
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
                if state.withLock(\.stopped) { return }
                continue
            }
            let accepted = state.withLock { box -> Bool in
                guard !box.stopped else { return false }
                box.clientFDs.append(clientFD)
                return true
            }
            if !accepted {
                Darwin.close(clientFD)
                return
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        var raw = Data()
        while raw.count < 16384 {
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            if n <= 0 {
                closeClient(fd)
                return
            }
            raw.append(buffer, count: n)
            if raw.range(of: Data("\r\n\r\n".utf8)) != nil {
                break
            }
        }
        guard let text = String(data: raw, encoding: .utf8),
              let firstLine = text.split(separator: "\r\n").first
        else {
            closeClient(fd)
            return
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            closeClient(fd)
            return
        }
        let target = String(parts[1])
        let components = URLComponents(string: "http://127.0.0.1\(target)")
        let pathParts = (components?.path ?? "").split(separator: "/")
        guard let pageString = pathParts.last, let page = Int(pageString) else {
            sendResponse(fd: fd, status: "404 Not Found", body: Data())
            closeClient(fd)
            return
        }
        let isFitted = components?.queryItems?.contains(where: { $0.name == "w" }) == true
        state.withLock { box in
            if isFitted {
                box.fittedRequests.append(page)
            } else {
                box.originalRequests.append(page)
            }
        }

        if hangingPages.contains(page) {
            // Keep the connection open and silent until the client times out or the server stops.
            return
        }

        let body = isFitted ? fittedPNG : originalPNG
        sendResponse(fd: fd, status: "200 OK", body: body)
        closeClient(fd)
    }

    private func sendResponse(fd: Int32, status: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: image/png\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < payload.count {
                let n = Darwin.send(fd, base.advanced(by: sent), payload.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func closeClient(_ fd: Int32) {
        let shouldClose = state.withLock { box -> Bool in
            guard let idx = box.clientFDs.firstIndex(of: fd) else { return false }
            box.clientFDs.remove(at: idx)
            return true
        }
        if shouldClose {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    func stop() {
        let fds = state.withLock { box -> [Int32] in
            guard !box.stopped else { return [] }
            box.stopped = true
            let copy = box.clientFDs
            box.clientFDs.removeAll()
            return copy
        }
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        for fd in fds {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    deinit {
        stop()
    }
}

@MainActor
@Suite("Hanging page timeouts and strip unloading", .serialized, .timeLimit(.minutes(1)))
struct HangingPageStripTests {
    private static func makePNG(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return image.pngData() ?? Data()
    }

    private static func mount(
        provider: any PageProvider,
        layoutMode: PageLayoutMode,
        initialPage: Int
    ) -> (window: UIWindow, controller: MangaReaderViewController, cache: PagePrefetchCache) {
        let cache = PagePrefetchCache(notificationCenter: NotificationCenter())
        let edition = Edition(
            id: "hang-ed",
            key: "raw",
            label: "Raw",
            pageCount: provider.pageCount,
            isDefault: true,
            volumeID: "hang-vol"
        )
        let volume = Volume(
            id: "hang-vol",
            sourceID: "hang-src",
            seriesID: "hang-series",
            title: "Hang Strip Test",
            editions: [edition]
        )
        let prefs = ReaderPreferences(
            readingDirection: .ltr,
            layoutMode: layoutMode,
            imageCacheLimitMB: 256
        )
        let controller = MangaReaderViewController(
            volume: volume,
            editions: [edition],
            initialEditionKey: "raw",
            initialPage: initialPage,
            preferences: prefs,
            providerFactory: { _ in provider },
            prefetchCache: cache
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 820, height: 1180))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        controller.view.layoutIfNeeded()
        return (window, controller, cache)
    }

    private static func errorLabels(in view: UIView) -> [UILabel] {
        var result: [UILabel] = []
        if let label = view as? UILabel, !label.isHidden, let text = label.text, text.contains("Unable to load page") {
            result.append(label)
        }
        for subview in view.subviews {
            result.append(contentsOf: errorLabels(in: subview))
        }
        return result
    }

    @Test("A hanging page on screen times out into its error and releases strips ahead", .needsLoopback)
    func hangingPageTimesOutIntoErrorAndUnblocksStripsAhead() async throws {
        let fittedPNG = Self.makePNG(width: 15, height: 220)
        let originalPNG = Self.makePNG(width: 80, height: 1200)
        let server = try SelectiveHangHTTPServer(
            hangingPages: [6],
            fittedPNG: fittedPNG,
            originalPNG: originalPNG
        )
        defer { server.stop() }

        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 8
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let client = TaiyakuClient(
            baseURL: server.baseURL,
            session: session,
            pageTimeout: 0.6
        )
        let provider = TaiyakuRemotePageProvider(
            client: client,
            work: "strip-demo",
            edition: "raw",
            pageCount: 20,
            longEdge: 220
        )

        // 1. Single-page mode: hanging page 6 times out and displays its cell error.
        let single = Self.mount(provider: provider, layoutMode: .single, initialPage: 6)
        defer {
            single.cache.close()
            single.window.isHidden = true
            single.window.rootViewController = nil
        }

        var showedSingleError = false
        for _ in 0..<80 {
            if Self.errorLabels(in: single.controller.view).contains(where: { $0.text == "Unable to load page 7." }) {
                showedSingleError = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(showedSingleError, "Hanging page 6 must end in its error label once pageTimeout expires")

        // 2. Double-spread mode on [5, 6]: while page 6 hangs, strips 7 and 8 wait; after page 6 times out, 7 and 8 fetch.
        let spreadServer = try SelectiveHangHTTPServer(
            hangingPages: [6],
            fittedPNG: fittedPNG,
            originalPNG: originalPNG
        )
        defer { spreadServer.stop() }

        let spreadClient = TaiyakuClient(
            baseURL: spreadServer.baseURL,
            session: session,
            pageTimeout: 0.6
        )
        let spreadProvider = TaiyakuRemotePageProvider(
            client: spreadClient,
            work: "strip-demo",
            edition: "raw",
            pageCount: 20,
            longEdge: 220
        )
        let spread = Self.mount(provider: spreadProvider, layoutMode: .doubleSpread, initialPage: 5)
        defer {
            spread.cache.close()
            spread.window.isHidden = true
            spread.window.rootViewController = nil
        }

        // Wait until original 5 is fetched while page 6 is still hanging.
        var sawFiveWhileSixHung = false
        for _ in 0..<40 {
            let originals = spreadServer.originalRequests
            if originals.contains(5) {
                sawFiveWhileSixHung = !originals.contains(7) && !originals.contains(8)
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(sawFiveWhileSixHung, "While page 6 hangs, original 5 fetches while strips 7 and 8 wait")

        // After page 6 times out into its error, strips 7 and 8 must be fetched.
        var unblockedAhead = false
        for _ in 0..<100 {
            let originals = spreadServer.originalRequests
            if originals.contains(7) && originals.contains(8) {
                unblockedAhead = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(
            unblockedAhead,
            "Strips 7 and 8 must be fetched once hanging page 6 times out; saw \(spreadServer.originalRequests)"
        )
    }
}
#endif
