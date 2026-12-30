#if canImport(UIKit)
import CoreModels
import DownloadEngine
import Storage
import SwiftUI
import Testing
import TestSupport
import UIKit
@testable import AppUI

/// A menu's content draws the same buttons outside a menu, where they can be read and pressed.
@MainActor
struct VolumeMenuViewTests {
    private final class Calls {
        var made: [String] = []
    }

    @Test("The menu's buttons are in order, under their titles, and each does its own thing")
    func buttonsInOrderDoTheirOwnThing() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let calls = Calls()
        let database = try DatabaseManager.inMemory()
        let store = DownloadStore(database: database)
        let state = DownloadState.completed(localPath: "/nowhere/\(UUID())", byteSize: 1)
        let url = try #require(URL(string: "https://books.invalid/a"))
        try store.enqueue(sourceID: "s", volumeID: "v", editionKey: "a", remoteURL: url)
        try store.updateState(sourceID: "s", volumeID: "v", editionKey: "a", state: state)
        let editions = [("a", state), ("b", .remote)].map { key, state in
            Edition(id: key, key: key, label: key, pageCount: 10, isDefault: key == "a", downloadState: state)
        }
        let menu = VolumeMenu(
            volume: Volume(
                id: "v",
                sourceID: "s",
                seriesID: "series",
                title: "Volume 1",
                editions: editions,
                progress: ReadingProgress(volumeID: "v", editionKey: "a", pageIndex: 3, totalPages: 10)
            ),
            editions: editions,
            canDownloadRemote: true,
            onRead: { calls.made.append("read") },
            onChooseEdition: { calls.made.append("chooseEdition") },
            onDownload: { calls.made.append("download") },
            onGoToSeries: { calls.made.append("goToSeries") },
            onChanged: { calls.made.append("changed") }
        )
        let environment = AppEnvironment(
            database: database,
            downloadManager: DownloadManager(downloadStore: store, transport: IdleTransport()),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test.volumemenuview")
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: VStack { menu }.environment(environment))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func buttons() -> [NSObject] {
            AccessibilityAutomation.elements(in: window).filter { $0.accessibilityTraits.contains(.button) }
        }
        let titles = [
            "Continue Reading", "Choose Edition", "Download", "Remove Download", "Go to Series", "Mark as Read",
            "Mark as Unread",
        ]
        for _ in 0..<500 where buttons().count < titles.count {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(buttons().map(\.accessibilityLabel) == titles)

        func press(_ title: String) throws {
            let button = try #require(buttons().first { $0.accessibilityLabel == title })
            #expect(button.accessibilityActivate())
        }
        for title in ["Continue Reading", "Choose Edition", "Download", "Go to Series"] {
            try press(title)
        }
        #expect(calls.made == ["read", "chooseEdition", "download", "goToSeries"])

        calls.made = []
        try press("Remove Download")
        #expect(try store.fetchDownload(sourceID: "s", volumeID: "v", editionKey: "a")?.state == .remote)
        try press("Mark as Read")
        #expect(try environment.progressStore.fetchProgress(volumeID: "v").map(\.isCompleted) == [true])
        try press("Mark as Unread")
        #expect(try environment.progressStore.fetchProgress(volumeID: "v").isEmpty)
        #expect(calls.made == ["changed", "changed", "changed"])
    }
}
#endif
