#if canImport(UIKit)
import CoreModels
import DownloadEngine
import Storage
import SwiftUI
import Testing
import UIKit
@testable import AppUI

@MainActor
struct DownloadFailureLabelTests {
    @Test("The reason of a failed download is shown in full at every text size", arguments: DynamicTypeSize.allCases)
    func reasonIsShownInFull(textSize: DynamicTypeSize) throws {
        let address = try #require(URL(string: "http://books.home.example:18721"))
        let server = try #require(WebOrigin(address))
        let reason = ForeignServerRefusal(cause: .link, server: server, statusCode: 401).localizedDescription
        let width: CGFloat = 220
        let whole = height(of: Text(reason).font(.caption), width: width, textSize: textSize)
        // The symbol leaves the text less than the whole width, so it needs at least this much.
        #expect(height(of: DownloadFailureLabel(reason: reason), width: width, textSize: textSize) >= whole)
    }

    @Test("At the largest text size the reason has the whole width of its row")
    func reasonHasTheWidthOfItsRow() async throws {
        let address = try #require(URL(string: "http://books.home.example:18721/opds"))
        let server = try #require(WebOrigin(address))
        let reason = ForeignServerRefusal(cause: .link, server: server, statusCode: 401).localizedDescription
        let (window, defaults) = try showDownloads([.failed(reason: reason)], textSize: .accessibility5)
        defer {
            window.isHidden = true
            defaults.cleanup()
        }
        var listHeight: CGFloat = 0
        for _ in 0..<500 where listHeight < 300 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            listHeight = Self.list(in: window)?.contentSize.height ?? 0
        }
        #expect(listHeight > 300)
        // About the width that the cover and the buttons leave between them, where words break every few letters.
        let between = height(of: DownloadFailureLabel(reason: reason), width: 140, textSize: .accessibility5)
        #expect(listHeight < between)
    }

    @Test("The lines between downloads start at the title at every text size", arguments: [
        DynamicTypeSize.accessibility1, .accessibility5,
    ])
    func linesStartAtTheTitle(textSize: DynamicTypeSize) async throws {
        let starts = try await lineStarts(textSize: textSize)
        #expect(starts.count == 2)
        #expect(try await lineStarts(textSize: .large) == starts)
    }

    /// Where the lines between three downloads start, once they have stopped moving.
    private func lineStarts(textSize: DynamicTypeSize) async throws -> [CGFloat] {
        let (window, defaults) = try showDownloads(
            [.downloading(bytesReceived: 45, totalBytes: 100), .paused, .failed(reason: "HTTP error 500")],
            textSize: textSize
        )
        defer {
            window.isHidden = true
            defaults.cleanup()
        }
        var starts: [CGFloat] = []
        var unchanged = 0
        for _ in 0..<500 where unchanged < 20 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            let now = Self.lines(in: window).map { $0.convert($0.bounds, to: nil).minX }
            unchanged = now.count == 2 && now == starts ? unchanged + 1 : 0
            starts = now
        }
        return starts
    }

    private func showDownloads(
        _ states: [DownloadState],
        textSize: DynamicTypeSize
    ) throws -> (window: UIWindow, defaults: EphemeralUserDefaults) {
        let address = try #require(URL(string: "http://books.home.example:18721/opds"))
        let database = try DatabaseManager.inMemory()
        try CatalogStore(database: database).upsertSources([Source(id: "s", kind: .opds, name: "Server", baseURL: address)])
        let store = DownloadStore(database: database)
        for (index, state) in states.enumerated() {
            try store.enqueue(sourceID: "s", volumeID: "v\(index)", editionKey: "default", remoteURL: address)
            try store.updateState(sourceID: "s", volumeID: "v\(index)", editionKey: "default", state: state)
        }
        let defaults = EphemeralUserDefaults()
        let environment = AppEnvironment(
            database: database,
            downloadManager: DownloadManager(downloadStore: store, transport: StillTransport()),
            userDefaults: defaults.defaults
        )
        // Taller than a phone: a list makes only the rows and lines that fit.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 1600))
        window.rootViewController = UIHostingController(
            rootView: DownloadsView().environment(environment).environment(\.dynamicTypeSize, textSize)
        )
        window.makeKeyAndVisible()
        return (window, defaults)
    }

    private static func list(in view: UIView) -> UIScrollView? {
        (view as? UIScrollView) ?? view.subviews.lazy.compactMap(list).first
    }

    /// UIKit has no public name for the line between two rows.
    private static func lines(in view: UIView) -> [UIView] {
        String(describing: type(of: view)).contains("SeparatorView") ? [view] : view.subviews.flatMap(lines)
    }

    private func height(of view: some View, width: CGFloat, textSize: DynamicTypeSize) -> CGFloat {
        UIHostingController(rootView: view.environment(\.dynamicTypeSize, textSize))
            .sizeThatFits(in: CGSize(width: width, height: .infinity)).height
    }
}

/// Leaves every download as it was stored.
private final class StillTransport: DownloadTransport {
    func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {}
    func startDownload(_ request: DownloadRequest) {}
    func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) {}
    func cancelDownload(id: String) {}
    func reconnectActiveDownloads(completion: @escaping @Sendable ([String]) -> Void) {}
}
#endif
