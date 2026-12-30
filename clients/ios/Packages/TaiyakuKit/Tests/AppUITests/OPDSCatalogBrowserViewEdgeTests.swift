import CoreModels
import Foundation
import OPDSClient
import Testing
@testable import AppUI

/// Books on their way, each of which ends when the test says so.
@MainActor
private final class HeldBooks {
    private var held: [String: CheckedContinuation<Void, any Error>] = [:]
    private(set) var failures: [String] = []
    private(set) var ended: [String] = []

    func open(_ id: String, with opener: PublicationOpener) {
        opener.open(id) {
            defer { self.ended.append(id) }
            try await withCheckedThrowingContinuation { self.held[id] = $0 }
        } onFailure: { _ in
            self.failures.append(id)
        }
    }

    func waitUntilOnItsWay(_ id: String) async throws {
        try await eventually("\(id) is not on its way") { held[id] != nil }
    }

    /// Ends the book, and waits until the page could have heard of it.
    func end(_ id: String, with error: (any Error)? = nil, in opener: PublicationOpener) async throws {
        try await waitUntilOnItsWay(id)
        let book = held.removeValue(forKey: id)
        if let error { book?.resume(throwing: error) } else { book?.resume() }
        try await eventually("\(id) still counts as on its way") { ended.contains(id) && opener.openingID != id }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct OPDSCatalogBrowserViewEdgeTests {
    private func url(_ path: String) -> URL {
        URL(string: "https://books.example\(path)")!
    }

    @Test func aTabIsTheOpenOneUnderTheAddressThatItsListGivesItself() {
        let tab = OPDSLink(href: url("/opds/recommended"), title: "Recommended")
        #expect(OPDSRootSectionTabs.isActiveTab(tab, activeFeedURL: url("/opds"), feedSelfURL: url("/opds/recommended/")))
        #expect(!OPDSRootSectionTabs.isActiveTab(tab, activeFeedURL: url("/opds"), feedSelfURL: url("/opds/browse")))
        #expect(!OPDSRootSectionTabs.isActiveTab(tab, activeFeedURL: url("/opds"), feedSelfURL: nil))
    }

    @Test func aBookWhoseLinkSaysNoTypeIsReadByTheEndOfItsAddress() {
        let book = OPDSPublication(id: "b", title: "Moon Tide", links: [OPDSLink(href: url("/files/moon.EPUB"))])
        #expect(OPDSPublicationActions.canOpenForReading(book))
    }

    // MARK: - Opening a book

    @Test func aBookIsOnItsWayUntilItHasOpened() async throws {
        let (opener, books) = (PublicationOpener(), HeldBooks())
        books.open("a", with: opener)
        #expect(opener.openingID == "a")
        try await books.end("a", in: opener)
        #expect(opener.openingID == nil)
        #expect(books.failures.isEmpty)
    }

    @Test(arguments: [(URLError(.timedOut) as any Error & Sendable, ["a"]), (URLError(.cancelled), []), (CancellationError(), [])])
    func aBookThatFailsIsReportedUnlessItWasCancelled(error: any Error & Sendable, reported: [String]) async throws {
        let (opener, books) = (PublicationOpener(), HeldBooks())
        books.open("a", with: opener)
        try await books.end("a", with: error, in: opener)
        #expect(books.failures == reported)
        #expect(opener.openingID == nil)
    }

    @Test func aSecondBookTakesThePlaceOfTheFirst() async throws {
        let (opener, books) = (PublicationOpener(), HeldBooks())
        books.open("a", with: opener)
        try await books.waitUntilOnItsWay("a")
        books.open("b", with: opener)
        #expect(opener.openingID == "b")

        // The first ends late, and with an error of its own.
        try await books.end("a", with: URLError(.timedOut), in: opener)
        #expect(books.failures.isEmpty)
        #expect(opener.openingID == "b")

        try await books.end("b", in: opener)
        #expect(opener.openingID == nil)
    }

    @Test func aBookThatIsNoLongerWantedReportsNothing() async throws {
        let (opener, books) = (PublicationOpener(), HeldBooks())
        books.open("a", with: opener)
        try await books.waitUntilOnItsWay("a")
        opener.cancel()
        #expect(opener.openingID == nil)
        try await books.end("a", with: URLError(.timedOut), in: opener)
        #expect(books.failures.isEmpty)
    }
}
