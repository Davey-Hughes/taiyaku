#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
@testable import AppUI

/// What a reader sees of the place that another device left on the server, and what comes of each of the two answers.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ReaderServerPlaceTests {
    @Test("Accepting a place from another device goes to that page in that edition")
    func acceptedPlaceIsShown() async throws {
        let comic = try await ComicOnTwoDevices()
        defer { comic.close() }
        try await comic.readOnAfterOtherDevice()
        try await comic.reader.screen.press("Continue from page 151 (English)")
        await comic.reader.expectComic("English, page 151 of 200")
        await comic.expectNoOffer(at: "151 / 200")
    }

    @Test("Stay on This Page stays there, in the same edition")
    func refusedPlaceIsNotShown() async throws {
        let comic = try await ComicOnTwoDevices()
        defer { comic.close() }
        try await comic.readOnAfterOtherDevice()
        try await comic.reader.screen.waitFor("Continue from page 151 (English)")
        try await comic.reader.screen.press("Stay on This Page")
        await comic.expectNoOffer(at: "12 / 200")
        // A jump would come a moment after the offer has gone, so the page is known to have stayed only by the next turn.
        try await comic.reader.comic().stepForward(animated: false)
        await comic.reader.expectComic("Raw, page 13 of 200")
        await comic.expectNoOffer(at: "13 / 200")
    }
}

/// A comic of a Taiyaku server in two editions, open on this device while another one reads it too.
@MainActor
private final class ComicOnTwoDevices {
    let reader: ReaderScreen
    private let harness: ProbeHarness
    private let volume: Volume
    private let directory = TemporaryDirectory()

    init() async throws {
        harness = try await ProbeHarness()
        volume = try harness.addMultiEditionVolume(isBook: false)
        // The environment of the harness gets no pictures of pages, and a reader sees nothing of a page without one.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PagesOfPictures.self, AppUITestURLProtocol.self]
        let environment = AppEnvironment(
            database: harness.database, downloadManager: .idle(database: harness.database, in: directory.url),
            localStorageDirectory: directory.url,
            epubCacheDirectory: directory.url.appendingPathComponent("EPUBCache", isDirectory: true),
            userDefaults: harness.userDefaults, urlSession: URLSession(configuration: configuration),
            progressSyncDebounceInterval: .milliseconds(1)
        )
        await environment.storedPathRewrite?.value
        environment.reloadFromStore()
        reader = ReaderScreen(environment: environment)
    }

    func close() {
        reader.close()
        harness.cleanup()
    }

    /// Opens the comic at page 11 of the raw edition. Then the other device goes to page 151 of the English one, and this
    /// one turns to page 12, with the bars shown.
    func readOnAfterOtherDevice() async throws {
        harness.server.hold(slug: "vol-1", edition: "raw", slot: 10, updated: Date().addingTimeInterval(-60), save: "here")
        try await reader.open(volume, editionKey: "raw")
        await reader.expectComic("Raw, page 11 of 200")
        harness.server.hold(slug: "vol-1", edition: "en", slot: 150, updated: Date(), save: "there")
        let comic = try await reader.comic()
        comic.onToggleHUD?()
        comic.stepForward(animated: false)
        await reader.expectComic("Raw, page 12 of 200")
    }

    /// Expects the offer to go, or not to be there, once the bars show this page.
    func expectNoOffer(at page: String, sourceLocation: SourceLocation = #_sourceLocation) async {
        await reader.screen.expectGone("Continue from", beside: page, sourceLocation: sourceLocation)
    }
}
#endif
