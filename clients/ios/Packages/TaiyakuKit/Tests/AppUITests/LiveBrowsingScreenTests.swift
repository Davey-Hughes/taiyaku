#if canImport(UIKit)
import CoreModels
import Foundation
import OPDSClient
import Storage
import SwiftUI
import Testing
import TestSupport
import UIKit
@testable import AppUI

/// The sheet of a source that is switched to live browsing, worked by the words on it.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct LiveSwitchSheetScreenTests {
    @Test("Save switches at once, without a question or a request, and closes the sheet")
    func savesAtOnce() async throws {
        let stage = try await SheetStage(series: ["a", "b", "c"], read: "a")
        defer { stage.screen.close() }
        let requests = stage.library.server.requests.count

        try await stage.turnTheSwitch()
        #expect(stage.stored?.browsesLive == false)
        #expect(stage.library.seriesTitles == ["a", "b", "c"])
        try await stage.screen.pressBarButton("Save")

        // An alert would be in front of the page, and so would the sheet.
        await stage.screen.expectToShow(SheetStage.below)
        #expect(stage.stored?.browsesLive == true)
        #expect(stage.library.seriesTitles == ["a"])
        #expect(stage.library.server.requests.count == requests)
    }

    @Test("With an empty name field the switch is saved too, and the source is named after its server")
    func emptyName() async throws {
        let stage = try await SheetStage(series: ["a"])
        defer { stage.screen.close() }

        try await stage.turnTheSwitch()
        try await stage.clear("Server Name")
        try await stage.screen.pressBarButton("Save")

        await stage.screen.expectToShow(SheetStage.below)
        #expect(stage.stored?.browsesLive == true)
        #expect(stage.stored?.name == stage.library.source.baseURL?.host)
    }
}

/// The page of a live source, whose first list asks again by itself.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct LiveCatalogReturnTests {
    enum Return: CaseIterable { case page, app, book }

    @Test("The first list asks again on a return after a while, and not on an earlier one", arguments: Return.allCases)
    func returnToTheList(_ way: Return) async throws {
        let stage = try await PageStage()
        defer { stage.screen.close() }
        await stage.screen.expectToShow("Harbour")

        try await stage.leave(by: way)
        try await stage.comeBack(by: way)
        await stage.screen.expectToShow("Harbour")
        try await stage.asksNothing()

        stage.server.listOPDSSeries(["Lantern"])
        try await stage.leave(by: way)
        stage.letTimePass()
        try await stage.asksNothing()
        try await stage.comeBack(by: way)
        await stage.screen.expectToShow("Lantern")
        #expect(stage.server.requestCount(for: "/opds") == 2)
    }

    /// Nil stands for a search of everything.
    @Test("The first list asks nothing while a search covers it, and asks when the search is cleared",
          arguments: [nil, "moon"] as [String?])
    func searchCoversTheList(query: String?) async throws {
        let stage = try await PageStage()
        defer { stage.screen.close() }
        await stage.screen.expectToShow("Harbour")
        stage.state.query = query
        try await stage.isDrawn { !$0.contains("Harbour") }

        stage.letTimePass()
        for way in Return.allCases {
            try await stage.leave(by: way)
            try await stage.comeBack(by: way)
            try await stage.asksNothing()
        }

        stage.server.listOPDSSeries(["Lantern"])
        stage.state.query = ""
        await stage.screen.expectToShow("Lantern")
        #expect(stage.server.requestCount(for: "/opds") == 2)
    }
}

/// The buttons of a book in a list of the server.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct OPDSFeedListButtonTests {
    @Test("Read and Download hand over the list of the page, so that the series comes with the book",
          arguments: ["Read", "Download"])
    func buttonsHandOverTheList(button: String) async throws {
        let library = try await MovingLibrary()
        let books = (1...2).map { Book($0, "Chapter \($0)") }
        library.server["/list"] = .feed(CatalogServer.feed(volumes: books.map { $0.entry(below: "") }))
        let page = OPDSFeedPage(
            environment: library.environment, source: library.source, url: library.server.url("/list"),
            series: OPDSSeriesContext(id: "moon", title: "Moon Tide", coverURL: nil), isRoot: false
        )
        let screen = HostedScreen(
            NavigationStack { OPDSFeedView(page: page, initialTitle: "Moon Tide") }.environment(library.environment),
            size: HostedScreen.tallSize
        )
        defer { screen.close() }
        await screen.expectToShow("Chapter 2")

        try await screen.press(button)

        try await eventually("The book is not saved") { try !library.volumes().isEmpty }
        #expect(try library.volumes().keys.sorted() == ["Moon Tide/Chapter 1", "Moon Tide/Chapter 2"])
    }
}

/// A page with the sheet of its source open over it.
@MainActor
private final class SheetStage {
    static let below = "The page below"

    private struct PageWithSheet: View {
        let source: Source
        @State private var isOpen = true

        var body: some View {
            Text(SheetStage.below)
                .sheet(isPresented: $isOpen) {
                    SourceEditorSheet(kind: .opds, existingSource: source, initialDraft: nil)
                }
        }
    }

    let library: OPDSLibrary
    let screen: HostedScreen

    /// A source with a copy of these series. The one named `read` is at page 4.
    init(series: [String], read: String? = nil) async throws {
        library = try await OPDSLibrary()
        library.serveSeries(series)
        try await library.refresh()
        if let read {
            try library.environment.progressStore.saveProgress(ReadingProgress(
                volumeID: library.volumeID("\(read)-1"), editionKey: "default", pageIndex: 4, totalPages: 10,
                isCompleted: false
            ))
            library.environment.reloadFromStore()
        }
        screen = HostedScreen(
            PageWithSheet(source: library.source).environment(library.environment), size: HostedScreen.tallSize
        )
    }

    var stored: Source? { library.environment.source(id: library.source.id) }

    func turnTheSwitch() async throws {
        // The sheet is there before it has the saved sign-in, and with that comes this field.
        try await screen.waitFor("Username")
        try await screen.press("Browse Live")
        try await eventually("The switch is not on") { screen.element("Browse Live")?.accessibilityValue == "1" }
    }

    func clear(_ label: String) async throws {
        func fields(in view: UIView) -> [UITextField] {
            (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        let text = try #require(screen.text(in: label))
        try #require(fields(in: screen.front.view).first { $0.text == text }).text = ""
        // This tells the form of the change.
        try await screen.type("", into: label)
    }
}

/// The page of a live source in the place where Library has it, and what a person does around it.
@MainActor
private final class PageStage {
    @Observable
    final class State {
        var isShown = true
        var query: String? = ""
        var phase = ScenePhase.active
    }

    private struct Root: View {
        let catalog: LiveCatalog
        let state: State

        var body: some View {
            NavigationStack {
                if state.isShown {
                    LiveCatalogPage(catalog: catalog, query: state.query, showsChips: false)
                } else {
                    Text("Another page")
                }
            }
            .environment(\.scenePhase, state.phase)
        }
    }

    let state = State()
    let screen: HostedScreen
    private let library: OPDSLibrary
    private let book: Volume

    var server: CatalogServer { library.server }

    /// The server's first list has the series Harbour, of which a book is saved.
    init() async throws {
        library = try await OPDSLibrary()
        let environment = library.environment
        let source = try await environment.saveSource(
            existingID: library.source.id, kind: .opds, name: "Komga", baseURL: library.source.baseURL,
            sourceCredentials: nil, replaceCredentials: false, browsesLive: true
        )
        book = Volume(id: "book", sourceID: source.id, seriesID: "series", title: "Saved")
        library.serveSeries(["Harbour"])
        let catalog = try #require(LiveCatalog(environment: environment, source: source))
        screen = HostedScreen(Root(catalog: catalog, state: state).environment(environment))
    }

    /// Makes every answer so far an old one. The time itself cannot be handed to a view.
    func letTimePass() {
        library.environment.autoRefreshCooldown = 0
    }

    func leave(by way: LiveCatalogReturnTests.Return) async throws {
        switch way {
        case .page:
            state.isShown = false
            await screen.expectToShow("Another page")
        case .app:
            state.phase = .background
            try await turns()
        case .book:
            library.environment.openReader(volume: book)
            try #require(library.environment.activeReaderSession != nil)
            try await turns()
        }
    }

    func comeBack(by way: LiveCatalogReturnTests.Return) async throws {
        switch way {
        case .page: state.isShown = true
        case .app: state.phase = .active
        case .book: library.environment.activeReaderSession = nil
        }
        try await turns()
    }

    /// Waits for longer than the page takes to ask, and fails when its first list was asked for a second time.
    func asksNothing(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await turns()
        #expect(server.requestCount(for: "/opds") == 1, sourceLocation: sourceLocation)
    }

    func isDrawn(sourceLocation: SourceLocation = #_sourceLocation, _ hasWords: ([String]) -> Bool) async throws {
        try await eventually("The page is not drawn anew", sourceLocation: sourceLocation) { hasWords(screen.labels()) }
    }

    /// Lets SwiftUI draw and its tasks begin.
    private func turns() async throws {
        for _ in 0..<20 {
            _ = screen.labels()
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
#endif
