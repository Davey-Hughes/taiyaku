#if canImport(UIKit)
import CoreModels
import OPDSClient
import Storage
import SwiftUI
import Testing
import TestSupport
import UIKit
@testable import AppUI

/// What stands where while a search is typed in Library.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct LibrarySearchWindowTests {
    @Test("The results keep their place from one letter to the next, and through a slow answer")
    func resultsKeepTheirPlace() async throws {
        let library = try await SearchedLibrary()
        defer { library.close() }
        library.answer("fo", with: [1, 2, 3])
        library.answer("for", with: [1, 2])
        library.type("fo")
        try await eventually("The first search does not end") { !library.isSearching && library.resultsTop != nil }
        let place = try #require(library.resultsTop)
        // At 285 it would be the page's own colour that is taken for the heading.
        try #require(place > 285)

        let gate = library.hold("for")
        var places: [Int?] = []
        func look() -> Bool {
            places.append(library.resultsTop)
            return true
        }
        library.type("for")
        try await eventually("The server is not asked") { look() && library.hasAsked("for") }
        try await eventually("There is no loading indicator") { look() && library.spinner != nil }
        gate.open()
        try await eventually("The search does not end") { look() && !library.isSearching }
        try await eventually("The loading indicator stays") { look() && library.spinner == nil }
        #expect(Set(places) == [place])
    }

    @Test("The search field tells of a slow search where its magnifying glass stands, and moves nothing")
    func indicatorTakesTheGlassesPlace() async throws {
        let library = try await SearchedLibrary()
        defer { library.close() }
        let field = try #require(library.field)
        let text = field.textRect(forBounds: field.bounds).minX
        let glass = try #require(field.leftView)
        let place = glass.convert(CGPoint(x: glass.bounds.midX, y: glass.bounds.midY), to: nil)
        library.answer("fo", with: [1, 2, 3])
        let gate = library.hold("fo")
        let typed = ContinuousClock.now
        library.type("fo")
        try await eventually("There is no loading indicator") { library.spinner != nil }
        #expect(ContinuousClock.now - typed >= LibrarySearchBarLink.delay)
        let spinner = try #require(library.spinner)
        #expect(abs(spinner.midX - place.x) <= 1 && abs(spinner.midY - place.y) <= 1, "\(spinner), \(place)")
        #expect(field.textRect(forBounds: field.bounds).minX == text)
        gate.open()
        try await eventually("The loading indicator stays") { library.spinner == nil }
        #expect(field.leftView === glass)
    }

    @Test("The indicator does not blink when a letter follows a slow search")
    func indicatorDoesNotBlink() async throws {
        let library = try await SearchedLibrary()
        defer { library.close() }
        library.answer("fo", with: [1, 2, 3])
        library.answer("for", with: [1, 2])
        let first = library.hold("fo")
        let second = library.hold("for")
        library.type("fo")
        try await eventually("There is no loading indicator") { library.spinner != nil }
        first.open()
        try await eventually("The first search does not end") { !library.isSearching }
        func watch(for duration: Duration) async throws {
            let end = ContinuousClock.now + duration
            while ContinuousClock.now < end {
                try #require(library.spinner != nil, "The indicator went away")
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        // The pause of someone who types slowly.
        try await watch(for: LibrarySearchBarLink.linger / 3)
        library.type("for")
        try await watch(for: LibrarySearchBarLink.delay + LibrarySearchBarLink.linger)
        second.open()
        try await eventually("The loading indicator stays") { library.spinner == nil }
    }

    @Test("A cleared search takes its indicator with it, and the next waits its own time for one")
    func clearedSearchLeavesNoIndicator() async throws {
        let library = try await SearchedLibrary()
        defer { library.close() }
        let gates = [library.hold("fo"), library.hold("f")]
        defer { gates.forEach { $0.open() } }
        library.type("fo")
        try await eventually("There is no loading indicator") { library.spinner != nil }
        library.type("")
        try await eventually("The loading indicator stays") { library.spinner == nil }
        let typed = ContinuousClock.now
        library.type("f")
        try await eventually("There is no loading indicator") { library.spinner != nil }
        #expect(ContinuousClock.now - typed >= LibrarySearchBarLink.delay)
    }

    @Test("With several sources the rows show each letter's results, and wait for no server")
    func rowsFollowTheTyping() async throws {
        let library = try await SearchedLibrary(hasSecondSource: true, crowd: 200)
        defer { library.close() }
        let counts = [("f", [203, 201]), ("fo", [3, 1]), ("for", [2, 1]), ("fores", [2, 1]), ("fa", [200, 200])]
        let gates = counts.map { library.hold($0.0) }
        defer { gates.forEach { $0.open() } }
        for (query, count) in counts {
            library.type(query)
            try await eventually("The rows are not those of \(query)") {
                library.rows.map { $0.contentSize.width } == count.map(SearchedLibrary.width)
            }
        }
    }

    @Test("A row of results goes back to its start with the next results, and is not made anew")
    func rowsStartAgain() async throws {
        let library = try await SearchedLibrary(hasSecondSource: true, crowd: 200)
        defer { library.close() }
        let gates = ["f", "fa"].map { library.hold($0) }
        defer { gates.forEach { $0.open() } }
        library.type("f")
        try await eventually("There is no row") { library.rows.first?.contentSize.width == SearchedLibrary.width(203) }
        let row = try #require(library.rows.first)
        let start = row.contentOffset.x
        row.contentOffset.x = 3000
        try await Task.sleep(for: .milliseconds(100))
        try #require(row.contentOffset.x == 3000)
        library.type("fa")
        try await eventually("The next results do not come") {
            library.rows.first?.contentSize.width == SearchedLibrary.width(200)
        }
        try await eventually("The row stays scrolled") { library.rows.first?.contentOffset.x == start }
        // New rows would load their covers again, which flashes.
        #expect(library.rows.first === row)
    }

    @Test("A row that waits for its server goes back to its start only when its own next results come")
    func heldRowStartsAgainWithItsOwnResults() async throws {
        let library = try await SearchedLibrary(hasSecondSource: true, crowd: 200)
        defer { library.close() }
        // Only "Forest Tales" on the device matches by its title, so the server's row has only what it answers.
        library.answer("tale", with: Array(4...40))
        library.answer("tales", with: Array(4...39))
        let gate = library.hold("tales")
        defer { gate.open() }
        library.type("tale")
        try await eventually("There are no rows") {
            library.rows.map { $0.contentSize.width } == [37, 1].map(SearchedLibrary.width)
        }
        let row = try #require(library.rows.first)
        let start = row.contentOffset.x
        row.contentOffset.x = 2000
        try await Task.sleep(for: .milliseconds(100))
        try #require(row.contentOffset.x == 2000)

        library.type("tales")
        try await eventually("The device's own hits do not come") { library.resultsQuery == "tales" }
        try await Task.sleep(for: .milliseconds(100))
        #expect(row.contentOffset.x == 2000)
        gate.open()
        try await eventually("The server's next results do not come") {
            library.rows.first?.contentSize.width == SearchedLibrary.width(36)
        }
        try await eventually("The row stays scrolled") { library.rows.first?.contentOffset.x == start }
        #expect(library.rows.first === row)
    }

    @Test("A page that is scrolled down goes to its top when another library's results take its place at once")
    func pageStartsAgainInAnotherLibrary() async throws {
        let library = try await SearchedLibrary(hasSecondSource: true, crowd: 200)
        defer { library.close() }
        let gate = library.hold("f")
        defer { gate.open() }
        library.environment.selectedLibraryScope = .source(sourceID: "device")
        library.type("f")
        try await eventually("The device's results do not come") {
            library.resultsQuery == "f" && !library.isSearching && (library.page?.contentSize.height ?? 0) > 5000
        }
        library.environment.selectedLibraryScope = .source(sourceID: "server")
        try await eventually("The server's results do not come") {
            library.resultsQuery == "f" && (library.page?.contentSize.height ?? 0) > 5000
        }
        let page = try #require(library.page)
        page.contentOffset.y = 3000
        try await eventually("Library does not count as scrolled down") { library.environment.isLibraryScrolledDown }
        library.environment.selectedLibraryScope = .source(sourceID: "device")
        // The device's results are still known, so no blank page comes between.
        #expect(library.resultsQuery == "f")
        try await eventually("The page is not at its top") {
            library.page.map { $0.contentOffset.y == -$0.adjustedContentInset.top } ?? false
        }
    }

    @Test("A page with nothing on it yet has the loading indicator itself, and the search field has none")
    func blankPageHasTheIndicator() async throws {
        let library = try await SearchedLibrary()
        defer { library.close() }
        let gate = library.hold("zz")
        #expect(library.pageSpinner == nil)
        library.type("zz")
        try await eventually("The page has no loading indicator") { library.pageSpinner != nil }
        let end = ContinuousClock.now + LibrarySearchBarLink.delay * 2
        while ContinuousClock.now < end {
            try #require(library.spinner == nil && library.pageSpinner != nil)
            try await Task.sleep(for: .milliseconds(20))
        }
        gate.open()
        try await eventually("The loading indicator stays") { library.pageSpinner == nil }
    }

    @Test("When results give way to a blank page, the field's indicator goes as the page's comes")
    func onlyOneIndicator() async throws {
        let library = try await SearchedLibrary()
        defer { library.close() }
        let gates = [library.hold("fo"), library.hold("zz")]
        defer { gates.forEach { $0.open() } }
        library.type("fo")
        try await eventually("There is no loading indicator") { library.spinner != nil }
        library.type("zz")
        try await eventually("The page has no loading indicator") { library.pageSpinner != nil }
        #expect(library.spinner == nil)
    }

    @Test("A page that is scrolled down goes back to its top with the next results, and not with another answer")
    func pageStartsAgain() async throws {
        let library = try await SearchedLibrary(crowd: 200)
        defer { library.close() }
        library.answer("fa", with: Array(4...150))
        let gates = [library.hold("fa"), library.hold("fo")]
        defer { gates.forEach { $0.open() } }
        library.type("fo")
        try await eventually("There are no results") { library.resultsTop != nil }
        let height = try #require(library.page?.contentSize.height)
        library.type("fa")
        try await eventually("The long list does not come") { (library.page?.contentSize.height ?? 0) > 5000 }
        let page = try #require(library.page)
        page.contentOffset.y = 3000
        try await eventually("Library does not count as scrolled down") { library.environment.isLibraryScrolledDown }
        gates[0].open()
        try await eventually("The search does not end") { !library.isSearching }
        try await Task.sleep(for: .milliseconds(100))
        #expect(page.contentOffset.y > 2000)

        library.type("fo")
        // Left far down, the lazy stack keeps a height that it only estimates, and the window can be blank. The inset is
        // smaller than at first, because the large title stays closed.
        try await eventually("The page is not at its top") {
            page.contentOffset.y == -page.adjustedContentInset.top && page.contentSize.height == height
        }
    }
}

/// What Library shows of the hits that an OPDS server found and the device lacks.
extension LibrarySearchWindowTests {
    @Test("What a server finds comes after the device's own results, is as large, and moves none of them", arguments: [
        false, true,
    ])
    func serverHitsMoveNothing(isRow: Bool) async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        // The row gets its button for the grid with the server's results. This name wraps beside that button.
        let library = try await SearchedLibrary(opdsSource: "Reading Room on the Second Floor", hasSecondSource: isRow)
        defer { library.close() }
        library.find("forest", books: ["Forest Floor"], series: ["Forest Bath", "Forest Fire"])
        let gate = library.hold("forest")
        defer { gate.open() }
        library.type("forest")
        try await eventually("The device's results do not come") { library.tiles.count == (isRow ? 3 : 2) }
        try await Task.sleep(for: .milliseconds(100))
        let before = library.tiles
        try #require(before.allSatisfy { !$0.isOnServer })

        var stayed = true
        func look() -> Bool {
            stayed = stayed && library.tiles.filter { !$0.isOnServer } == before
            return true
        }
        gate.open()
        try await eventually("The server's results do not come") { look() && library.tiles.contains(where: \.isOnServer) }
        try await eventually("The search does not end") { look() && !library.isSearching }
        try await Task.sleep(for: .milliseconds(100))
        #expect(look() && stayed)

        let hit = try #require(library.tiles.first { $0.isOnServer })
        #expect(hit.frame.size == before[0].frame.size)
        if isRow {
            #expect(hit.frame.minY == before[0].frame.minY)
            #expect(library.rows.first?.contentSize.width == SearchedLibrary.width(5))
        } else {
            // Two of the hits are in the grid's second line, and the last can be below the window.
            for tile in library.tiles.prefix(4) {
                #expect(try library.hasDarkCorner(tile) == tile.isOnServer, "\(tile.label)")
            }
        }
    }

    @Test("The server's results stand through further letters while the server is slow")
    func serverHitsDoNotBlink() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga")
        defer { library.close() }
        let queries = ["fo", "for", "fore"]
        for query in queries { library.find(query, books: ["Fortnight"]) }
        library.type("fo")
        try await eventually("The server's result does not come") { library.element(containing: "Fortnight") != nil }
        let tile = try #require(library.element(containing: "Fortnight"))

        let gates = queries.dropFirst().map(library.hold)
        defer { gates.forEach { $0.open() } }
        func look() throws -> Bool {
            // A tile that is made anew is another element, and would load its cover again.
            try #require(library.element(containing: "Fortnight") === tile, "The tile went away")
            return true
        }
        for query in queries.dropFirst() {
            library.type(query)
            try await eventually("The server is not asked for \(query)") { try look() && library.hasAsked(query) }
            try await eventually("The device's own results do not come") { try look() && library.resultsQuery == query }
        }
        gates.forEach { $0.open() }
        try await eventually("The search does not end") { try look() && !library.isSearching }
        try await Task.sleep(for: .milliseconds(100))
        _ = try look()
    }

    @Test("The number beside a source counts the server's results too")
    func rowCountsBoth() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga", hasSecondSource: true)
        defer { library.close() }
        library.find("forest", books: ["Forest Floor"], series: ["Forest Bath", "Forest Fire"])
        let gate = library.hold("forest")
        defer { gate.open() }
        library.type("forest")
        try await eventually("The device's own results are not counted") { library.labels.contains("2") }
        // The row keeps the button's room, and must not speak of a button that is not there.
        #expect(!library.labels.contains("Show Komga as a grid"))
        gate.open()
        try await eventually("The server's results are not counted") { library.labels.contains("5") }
        #expect(!library.labels.contains("2"))
        try await eventually("There is no button for the grid") { library.labels.contains("Show Komga as a grid") }
    }

    @Test("A page with nothing but the server's results shows them, with their number", arguments: [false, true])
    func onlyServerHits(isRow: Bool) async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga", hasSecondSource: isRow)
        defer { library.close() }
        library.find("zebra", books: ["Zebra Crossing"], series: ["Zebra"])
        library.type("zebra")
        try await eventually("The server's results do not come") { library.tiles.count == 2 }
        #expect(library.tiles.allSatisfy { $0.isOnServer })
        #expect(library.labels.contains(isRow ? "2" : "2 items"))
    }

    @Test("The tile of a book says which series it is of, also to VoiceOver, unless its title does")
    func bookNamesItsSeries() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga")
        defer { library.close() }
        library.find("zebra", books: ["Volume 12", "Zebra 3"], ofSeries: "Zebra")
        library.type("zebra")
        try await eventually("The server's results do not come") { library.tiles.count == 2 }
        #expect(library.tiles.map { $0.label.components(separatedBy: ", ").last } == ["Zebra", "Book"])
        #expect(library.tiles.allSatisfy { $0.isOnServer })
    }

    @Test("A row with nothing but the server's results goes back to its start with the next ones")
    func rowOfServerHitsStartsAgain() async throws {
        let library = try await SearchedLibrary(opdsSource: "Komga", hasSecondSource: true)
        defer { library.close() }
        library.find("za", books: (1...30).map { "Zany \($0)" })
        library.find("zan", books: (1...29).map { "Zany \($0)" })
        library.type("za")
        try await eventually("There is no row") { library.rows.first?.contentSize.width == SearchedLibrary.width(30) }
        let row = try #require(library.rows.first)
        let start = row.contentOffset.x
        row.contentOffset.x = 2000
        try await Task.sleep(for: .milliseconds(100))
        try #require(row.contentOffset.x == 2000)
        library.type("zan")
        try await eventually("The next results do not come") {
            library.rows.first?.contentSize.width == SearchedLibrary.width(29)
        }
        try await eventually("The row stays scrolled") { library.rows.first?.contentOffset.x == start }
        #expect(library.rows.first === row)
    }

    @Test("A book opens once however often it is tapped, and its cloud goes without a move of the row")
    func openedBookLosesItsCloudInPlace() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga", hasSecondSource: true)
        defer { library.close() }
        library.find("fo", books: (1...8).map { "Fortress \($0)" })
        library.type("fo")
        let width = SearchedLibrary.width(11)
        try await eventually("The results do not come") { library.rows.first?.contentSize.width == width }
        let row = try #require(library.rows.first)
        let start = row.contentOffset.x
        // Four tiles on.
        row.contentOffset.x = start + 584
        try await eventually("The tile does not come") { library.element(containing: "Fortress 3") != nil }
        let place = row.contentOffset.x

        let gate = library.holdPages(ofBook: 3)
        defer { gate.open() }
        for tap in 1...2 {
            let tile = try #require(library.element(containing: "Fortress 3"))
            #expect(tile.accessibilityActivate())
            try await eventually("The tile does not show that the book opens") {
                library.element(containing: "Fortress 3")?.accessibilityValue == "Opening"
            }
            if tap == 1 { await gate.reached() }
            #expect(library.pageSpinner != nil)
        }
        var stands = true
        func look() -> Bool {
            stands = stands && library.rows.first === row && row.contentOffset.x == place
                && row.contentSize.width == width
            return true
        }
        gate.open()
        try await eventually("The book does not open") { look() && library.environment.activeReaderSession != nil }
        let volume = try #require(library.environment.activeReaderSession).volume
        try await eventually("The book is not among those of the device") { look() && library.ownTitles.contains("Fortress 3") }
        library.environment.finishReaderSession(seriesID: volume.seriesID)
        try await eventually("The search does not end") { look() && !library.isSearching }
        try await Task.sleep(for: .milliseconds(100))
        #expect(look() && stands)
        #expect(library.requestCount(forPagesOfBook: 3) == 1)

        // It stands behind the device's other three now.
        row.contentOffset.x = start + 292
        try await eventually("The tile keeps its cloud") {
            library.tiles.contains { $0.label.contains("Fortress 3") && !$0.isOnServer }
        }
        #expect(library.environment.lastErrorMessage == nil)
    }

    @Test("A book that cannot be opened says so in an alert, and can be tapped again")
    func failureShowsAnAlert() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga", isInRoot: true)
        defer { library.close() }
        library.find("zebra", books: ["Zebra Crossing"])
        library.failPages(ofBook: 1)
        library.type("zebra")
        for attempt in 1...2 {
            try await library.tap("Zebra Crossing")
            // In a test without an app the first alert never closes, so the second is only due.
            try await eventually("There is no alert") { library.environment.canPresentRootAlert && library.alert != nil }
            #expect(library.alert?.message?.isEmpty == false)
            #expect(library.requestCount(forPagesOfBook: 1) == attempt)
            library.environment.lastErrorMessage = nil
        }
        #expect(library.environment.activeReaderSession == nil)
    }

    @Test("A book that cannot be opened leaves an alert that is up as it is, and its own is due after that")
    func failureWaitsForTheOpenAlert() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga", isInRoot: true)
        defer { library.close() }
        library.find("zebra", books: ["Zebra Crossing"])
        library.failPages(ofBook: 1)
        let gate = library.holdPages(ofBook: 1)
        defer { gate.open() }
        library.type("zebra")
        try await library.tap("Zebra Crossing")
        await gate.reached()
        let other = "The refresh failed."
        library.environment.lastErrorMessage = other
        try await eventually("There is no alert") { library.alert?.message == other }
        gate.open()
        try await Task.sleep(for: .milliseconds(300))
        #expect(library.environment.lastErrorMessage == other)
        #expect(library.alert?.message == other)
        library.environment.lastErrorMessage = nil
        // In a test without an app the alert never closes, so the next one is only due.
        try await eventually("The book's own alert is not due") { library.environment.canPresentRootAlert }
        #expect(library.environment.lastErrorMessage != other)
    }

    /// What opens a book while another is on its way from the server.
    enum NextBook: CaseIterable {
        case anotherHit, savedBook
    }

    @Test("A book opened while another is on its way takes its place, and the other's failure is not told", arguments: NextBook.allCases)
    func nextBookTakesThePlace(next: NextBook) async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga")
        defer { library.close() }
        library.find("zebra", books: ["Zebra Crossing", "Zebra Finch"])
        library.failPages(ofBook: 1)
        let gate = library.holdPages(ofBook: 1)
        defer { gate.open() }
        library.type("zebra")
        try await library.tap("Zebra Crossing")
        await gate.reached()
        switch next {
        case .anotherHit: try await library.tap("Zebra Finch")
        case .savedBook: library.environment.openReader(volume: Stage.volume(in: "device:forest"))
        }
        try await eventually("The next book does not open") { library.environment.activeReaderSession != nil }
        let title = library.environment.activeReaderSession?.volume.title
        #expect(title == (next == .anotherHit ? "Zebra Finch" : "Title"))
        try await eventually("The first book still opens") {
            library.element(containing: "Zebra Crossing")?.accessibilityValue != "Opening"
        }
        library.environment.finishReaderSession(seriesID: nil)
        gate.open()
        try await Task.sleep(for: .milliseconds(300))
        #expect(library.environment.activeReaderSession == nil)
        #expect(library.environment.lastErrorMessage == nil)
    }

    /// What a person does in Library while a book is on its way from the server.
    enum Meanwhile: CaseIterable {
        case choosesALibrary, clearsTheSearch, typesAnotherQuery, typesOn
    }

    @Test("A book on its way opens only while its tile is among the results", arguments: Meanwhile.allCases)
    func leftResultsOpenNothing(meanwhile: Meanwhile) async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga", hasSecondSource: true)
        defer { library.close() }
        for query in ["zeb", "zebr"] { library.find(query, books: ["Zebra Crossing"]) }
        library.find("fo")
        // The results of this library are known when it is chosen again, and have the book too.
        library.environment.selectedLibraryScope = .source(sourceID: "server")
        library.type("zeb")
        try await eventually("The first search does not end") { !library.isSearching && library.tiles.count == 1 }
        library.environment.selectedLibraryScope = .all
        try await eventually("The second search does not end") { !library.isSearching && library.tiles.count == 1 }

        let gate = library.holdPages(ofBook: 1)
        defer { gate.open() }
        try await library.tap("Zebra Crossing")
        await gate.reached()
        switch meanwhile {
        case .choosesALibrary: library.environment.selectedLibraryScope = .source(sourceID: "server")
        case .clearsTheSearch: library.type("")
        case .typesAnotherQuery: library.type("fo")
        case .typesOn: library.type("zebr")
        }
        if meanwhile != .clearsTheSearch {
            try await eventually("The next search does not end") { library.tiles.count > 0 && !library.isSearching }
        }
        try await Task.sleep(for: .milliseconds(100))
        gate.open()
        if meanwhile == .typesOn {
            try await eventually("The book does not open") { library.environment.activeReaderSession != nil }
        } else {
            try await Task.sleep(for: .milliseconds(300))
            #expect(library.environment.activeReaderSession == nil)
        }
        #expect(library.environment.lastErrorMessage == nil)
    }

    @Test("The first list of a live source keeps its place in a search that is widened to everything and back")
    func liveListKeepsItsPlace() async throws {
        let library = try await SearchedLibrary(opdsSource: "Komga", isLive: true)
        defer { library.close() }
        library.listInFirstFeed(books: 60)
        library.find("zeb", books: ["Zebra Crossing"])
        library.environment.selectedLibraryScope = .source(sourceID: "server")
        try await eventually("The first list cannot scroll") {
            (library.feedLists.first?.contentSize.height ?? 0) > 2000
        }
        let list = try #require(library.feedLists.first)
        _ = try await placeAtRest(of: list)
        list.contentOffset.y += 700
        let place = try await placeAtRest(of: list)
        #expect(place > 300)

        library.type("zeb")
        try await eventually("The answer is not shown") { library.feedLists.count == 2 }
        library.environment.searchAllLibraries = true
        try await eventually("All is not searched") { library.resultsQuery == "zeb" && !library.isSearching }
        try await Task.sleep(for: .milliseconds(300))
        library.environment.searchAllLibraries = false
        try await eventually("The answer does not come back") { library.feedLists.count == 2 }
        #expect(library.feedLists.first === list)
        library.type("")
        try await eventually("The answer stays") { library.feedLists.count == 1 }

        #expect(library.feedLists.first === list)
        let placeAfterwards = try await placeAtRest(of: list)
        #expect(abs(placeAfterwards - place) < 1)
        #expect(library.requestCount(for: "/opds") == 1)
    }

    /// How far a list is scrolled, measured from the bottom of the bars, once both have been at rest for a while. The
    /// bars are lower without the large title and higher in a search, and the offset alone changes with them.
    private func placeAtRest(of list: UIScrollView) async throws -> CGFloat {
        var (offset, inset) = (list.contentOffset.y, list.adjustedContentInset.top)
        var lastChange = ContinuousClock.now
        try await eventually("The list and the bars do not come to rest") {
            if (offset, inset) != (list.contentOffset.y, list.adjustedContentInset.top) {
                (offset, inset) = (list.contentOffset.y, list.adjustedContentInset.top)
                lastChange = .now
            }
            return ContinuousClock.now - lastChange > .milliseconds(300)
        }
        return offset + inset
    }

    /// What is typed while a book of a live source's first list is on its way.
    enum TypedMeanwhile: CaseIterable {
        case nothing, query, queryOfAll
    }

    @Test(
        "A book on its way from a live source's first list does not open over a search",
        arguments: TypedMeanwhile.allCases
    )
    func bookOfTheFirstList(typed: TypedMeanwhile) async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga", isLive: true)
        defer { library.close() }
        library.listInFirstFeed(books: 1)
        library.find("zeb", books: ["Zebra Crossing"])
        library.environment.selectedLibraryScope = .source(sourceID: "server")
        let gate = library.holdPages(ofBook: 1)
        defer { gate.open() }
        try await eventually("The book is not listed") { library.element("Read") != nil }
        #expect(library.element("Read")?.accessibilityActivate() == true)
        await gate.reached()

        if typed == .queryOfAll { library.environment.searchAllLibraries = true }
        if typed != .nothing {
            library.type("zeb")
            try await eventually("The search does not begin") { library.hasAsked("zeb") }
        }
        try await Task.sleep(for: .milliseconds(100))
        gate.open()

        if typed == .nothing {
            try await eventually("The book does not open") { library.environment.activeReaderSession != nil }
        } else {
            try await Task.sleep(for: .milliseconds(300))
            #expect(library.environment.activeReaderSession == nil)
        }
        #expect(library.environment.lastErrorMessage == nil)
    }

    /// Whether another letter follows while a book is on its way, and its server has answered that query too.
    enum NextLetter: CaseIterable {
        case none, answered, unanswered
    }

    @Test(
        "A book on its way opens although a read of its source saves it meanwhile, which takes its hit out of the results",
        arguments: NextLetter.allCases, [false, true]
    )
    func savedMeanwhileOpens(nextLetter: NextLetter, isBatch: Bool) async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga")
        defer { library.close() }
        for query in ["zebr", "zebra"] { library.find(query, books: ["Zebra Crossing"]) }
        let gate = library.holdPages(ofBook: 1)
        defer { gate.open() }
        library.type("zebr")
        try await library.tap("Zebra Crossing")
        await gate.reached()
        let answer = library.hold("zebra")
        defer { answer.open() }
        if nextLetter == .answered { answer.open() }
        if nextLetter != .none {
            library.type("zebra")
            try await eventually("The next search does not get as far as it can") {
                library.hasAsked("zebra") && library.isSearching == (nextLetter == .unanswered)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try library.save("Zebra Crossing", asBatch: isBatch)
        try await eventually("The hit does not give way to the saved book") {
            library.isSearching == (nextLetter == .unanswered) && library.ownTitles == ["Zebra Crossing"]
                && library.tiles.map(\.isOnServer) == [false]
        }
        try await Task.sleep(for: .milliseconds(100))
        gate.open()
        try await eventually("The book does not open") { library.environment.activeReaderSession != nil }
    }

    @Test("The page of a series says so when its source is removed or gets another address", arguments: [false, true])
    func pageOfALostSource(isMoved: Bool) async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga")
        defer { library.close() }
        library.find("zebra", series: ["Zebra"])
        library.list(book: 2, "Volume 2", inSeries: "Zebra")
        library.type("zebra")
        try await library.tap("Zebra")
        try await eventually("The books of the series do not come") { library.element("Read") != nil }
        if isMoved { try await library.moveSource() } else { try library.removeSource() }
        try await eventually("The page does not say so") {
            library.element(containing: isMoved ? "Source Changed" : "Source Removed") != nil
        }
        #expect(library.element("Read") == nil)
    }

    @Test("The saved series of a live source are listed, and their page says so when the source is removed")
    func savedSeriesOfALostSource() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga", isLive: true)
        defer { library.close() }
        library.environment.selectedLibraryScope = .source(sourceID: "server")
        try await eventually("The row is not there") { library.element(containing: "Saved in Library") != nil }
        #expect(library.element(containing: "Saved in Library")?.accessibilityActivate() == true)
        try await eventually("The saved series are not shown") { library.element(containing: "Forest Guide") != nil }

        try library.removeSource()
        try await eventually("The page does not say so") { library.element(containing: "Source Removed") != nil }
        #expect(library.element(containing: "No Items Yet") == nil)
    }

    @Test("A series opens as its list of books, which takes the place of a book on its way, and a book of it is saved under it")
    func seriesOpensAsItsBooks() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let library = try await SearchedLibrary(opdsSource: "Komga")
        defer { library.close() }
        library.find("zebra", books: ["Zebra Crossing"], series: ["Zebra"])
        library.list(book: 2, "Volume 2", inSeries: "Zebra")
        library.type("zebra")
        try await eventually("The server's results do not come") { library.tiles.count == 2 }
        let gate = library.holdPages(ofBook: 1)
        defer { gate.open() }
        let (series, book) = (try #require(library.tiles.first), try #require(library.tiles.last))
        #expect(library.element(containing: book.label)?.accessibilityActivate() == true)
        await gate.reached()
        #expect(library.element(containing: series.label)?.accessibilityActivate() == true)
        try await eventually("The books of the series do not come") {
            library.element("Read") != nil && library.element(containing: book.label) == nil
        }
        gate.open()
        try await Task.sleep(for: .milliseconds(300))
        #expect(library.environment.activeReaderSession == nil)

        #expect(library.element("Read")?.accessibilityActivate() == true)
        try await eventually("The book does not open") { library.environment.activeReaderSession != nil }
        let volume = try #require(library.environment.activeReaderSession).volume
        #expect(volume.title == "Volume 2")
        // The feed names no series for it.
        #expect(library.environment.series.first { $0.id == volume.seriesID }?.title == "Zebra")
    }
}

/// Library in a window, over a Taiyaku server or an OPDS server whose answers to a search a test sets and holds back.
@MainActor
private final class SearchedLibrary {
    let environment: AppEnvironment
    private let source: Source
    private let server = CatalogServer()
    private let defaults = EphemeralUserDefaults()
    private var hasAskedForElements = false
    private var hasReadTree = false
    /// The kinds of nodes whose content cannot be read.
    private var unreadNodes: Set<String> = []
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))

    /// `crowd` is how many more series each source has that "f" and "fa" find, and "fo" does not. With a name for an
    /// OPDS source, that stands in for the Taiyaku server.
    /// `isInRoot` puts Library in the app's root view, which has the alerts.
    init(
        opdsSource: String? = nil, isLive: Bool = false, hasSecondSource: Bool = false, crowd: Int = 0,
        isInRoot: Bool = false
    ) async throws {
        source = Source(
            id: "server", kind: opdsSource == nil ? .taiyaku : .opds, name: opdsSource ?? "Server",
            baseURL: server.url(opdsSource == nil ? "" : "/opds"), browsesLive: isLive
        )
        environment = try AppEnvironment(
            database: .inMemory(), userDefaults: defaults.defaults, urlSession: CatalogServer.session()
        )
        await environment.storedPathRewrite?.value
        server["/opds"] = .feed(#"""
        {"metadata":{"title":"Feed"},
         "links":[{"rel":"search","href":"/search{?query}","templated":true,"type":"application/opds+json"}]}
        """#)
        try environment.catalogStore.upsertSources([source])
        try environment.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: (["Forest", "Forest Guide", "Foam"] + (0..<crowd).map { "Fable \($0)" }).enumerated().map { index, title in
                Series(id: "server:series:\(index + 1)", sourceID: source.id, title: title, volumeCount: 1)
            },
            volumes: []
        )
        if hasSecondSource {
            let device = Source(id: "device", kind: .local, name: "On this device")
            try environment.catalogStore.upsertSources([source, device])
            try environment.catalogStore.upsertCatalog(
                sourceID: device.id,
                series: [Series(id: "device:forest", sourceID: device.id, title: "Forest Tales", volumeCount: 1)]
                    + (0..<crowd).map {
                        Series(id: "device:\($0)", sourceID: device.id, title: "Fable \($0)", volumeCount: 1)
                    },
                volumes: []
            )
        }
        environment.reloadFromStore()
        if isInRoot {
            window.rootViewController = UIHostingController(rootView: RootNavigationView(environment: environment))
        } else {
            window.rootViewController = UIHostingController(
                rootView: NavigationStack { LibraryView() }.environment(environment)
            )
        }
        // The heading is looked for in black.
        window.overrideUserInterfaceStyle = .light
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
    }

    func close() {
        if hasAskedForElements, !hasReadTree {
            Issue.record("SwiftUI's accessibility nodes have no list \"children\" to read, so this suite sees no elements")
        }
        for name in unreadNodes.sorted() {
            Issue.record("The node \(name) has no list \"children\" to read, so this suite does not see what is in it")
        }
        window.isHidden = true
        window.rootViewController = nil
    }

    func type(_ query: String) {
        environment.librarySearchText = query
    }

    func answer(_ query: String, with ids: [Int]) {
        let cards = ids.map {
            #"{"id":\#($0),"title":"\#($0)","works":1,"editions":1,"aligned":0,"added":1,"unread":1}"#
        }
        server[path(query)] = .feed(#"{"series":[\#(cards.joined(separator: ","))],"unfiled":[],"searchVersion":2}"#)
    }

    /// What the OPDS server finds. The first book is number 1.
    func find(_ query: String, books: [String] = [], ofSeries name: String? = nil, series: [String] = []) {
        let lists = series.map {
            #"""
            {"title":"\#($0)","href":"/series/\#($0.filter { $0 != " " })","type":"application/opds+json",
             "properties":{"numberOfItems":1}}
            """#
        }
        server[path(query)] = .feed("""
        {"metadata":{"title":"Search"},"navigation":[\(lists.joined(separator: ","))],
         "publications":[\(books.enumerated().map { entry(ofBook: $0 + 1, $1, ofSeries: name) }.joined(separator: ","))]}
        """)
    }

    /// Has the first feed list this many books, besides its search.
    func listInFirstFeed(books count: Int) {
        let books = (1...count).map { entry(ofBook: $0, "Book \($0)") }.joined(separator: ",")
        server["/opds"] = .feed("""
        {"metadata":{"title":"Feed"},"publications":[\(books)],
         "links":[{"rel":"search","href":"/search{?query}","templated":true,"type":"application/opds+json"}]}
        """)
    }

    func list(book number: Int, _ title: String, inSeries series: String) {
        server["/series/\(series)"] = .feed(CatalogServer.feed(volumes: [entry(ofBook: number, title)]))
    }

    /// A book whose pages only its manifest has, so that opening it takes a request.
    private func entry(ofBook number: Int, _ title: String, ofSeries name: String? = nil) -> String {
        server[Self.manifest(number)] = .page(Book(number, title).entry(below: ""), type: "application/webpub+json")
        let series = name.map { #","belongsTo":{"series":{"name":"\#($0)"}}"# } ?? ""
        return """
        {"metadata":{"title":"\(title)","numberOfPages":10\(series)},
         "links":[{"rel":"self","href":"\(Self.manifest(number))","type":"application/webpub+json"}]}
        """
    }

    /// Saves the book of a hit, as a refresh does that finds it, or a batch of a first read.
    func save(_ title: String, asBatch isBatch: Bool) throws {
        let hits = environment.librarySearch.presentation(for: environment.librarySearchRequest).serverHits
        let hit = try #require(hits.first { $0.title == title })
        let series = Series(id: "server:series:new", sourceID: source.id, title: title, volumeCount: 1)
        let edition = Edition(id: "\(hit.id):default", key: "default", label: "", pageCount: 10, isDefault: true, volumeID: hit.id)
        let volume = Volume(id: hit.id, sourceID: source.id, seriesID: series.id, title: title, editions: [edition])
        #expect(try environment.catalogStore.addVolume(volume, in: series))
        if isBatch {
            // Reloads as a batch does, whose own reload no test can call.
            environment.recordSeriesProgressChange(seriesID: nil)
        } else {
            environment.reloadFromStore()
        }
    }

    func removeSource() throws {
        try environment.deleteSource(source)
    }

    func moveSource() async throws {
        _ = try await environment.saveSource(
            existingID: source.id, kind: source.kind, name: source.name, baseURL: URL(string: "https://elsewhere.test/opds"),
            sourceCredentials: nil, replaceCredentials: false
        )
    }

    var alert: UIAlertController? {
        window.rootViewController?.presentedViewController as? UIAlertController
    }

    /// Taps the tile of a hit, once it is there and waits for a tap.
    func tap(_ title: String) async throws {
        func tile() -> NSObject? {
            element(containing: title).flatMap { $0.accessibilityValue == Self.cloudValue ? $0 : nil }
        }
        try await eventually("There is no tile of \(title)") { tile() != nil }
        #expect(tile()?.accessibilityActivate() == true)
    }

    private static let cloudValue = "On the server, not in your library"

    func holdPages(ofBook number: Int) -> CatalogServer.Gate {
        server.hold(Self.manifest(number))
    }

    func failPages(ofBook number: Int) {
        server[Self.manifest(number)] = .status(500)
    }

    func requestCount(for path: String) -> Int {
        server.requestCount(for: path)
    }

    func requestCount(forPagesOfBook number: Int) -> Int {
        server.requestCount(for: Self.manifest(number))
    }

    private static func manifest(_ number: Int) -> String {
        "/books/\(number)/manifest"
    }

    func hold(_ query: String) -> CatalogServer.Gate {
        server.hold(path(query))
    }

    func hasAsked(_ query: String) -> Bool {
        server.requests.contains { $0.url == server.url(path(query)) }
    }

    var isSearching: Bool {
        environment.librarySearch.presentation(for: environment.librarySearchRequest).isSearching
    }

    /// The query that found what the page shows.
    var resultsQuery: String {
        environment.librarySearch.presentation(for: environment.librarySearchRequest).query
    }

    /// The titles of what the page shows as the device's own.
    var ownTitles: [String] {
        environment.librarySearch.presentation(for: environment.librarySearchRequest).items.map(\.title)
    }

    struct Tile: Equatable {
        let label: String
        let isOnServer: Bool
        let frame: CGRect
    }

    /// The covers in the results, as VoiceOver finds them. Needs `AccessibilityAutomation`, as all that asks for
    /// elements does.
    var tiles: [Tile] {
        // To a hundredth of a point, because the frames of equal tiles differ in the last digit of a `Float`.
        func rounded(_ length: CGFloat) -> CGFloat { (length * 100).rounded() / 100 }
        return elements.filter { $0.accessibilityTraits.contains(.button) && $0.accessibilityFrame.height > 150 }.map {
            let frame = $0.accessibilityFrame
            return Tile(
                label: $0.accessibilityLabel ?? "",
                isOnServer: $0.accessibilityValue == Self.cloudValue,
                frame: CGRect(
                    x: rounded(frame.minX), y: rounded(frame.minY), width: rounded(frame.width), height: rounded(frame.height)
                )
            )
        }
    }

    var labels: [String] { elements.compactMap(\.accessibilityLabel) }

    func element(_ label: String) -> NSObject? {
        elements.first { $0.accessibilityLabel == label }
    }

    func element(containing label: String) -> NSObject? {
        elements.first { $0.accessibilityLabel?.contains(label) == true }
    }

    /// SwiftUI's nodes, by the lists that they hold themselves. To UIKit the node of a `ScrollView` names a view in place
    /// of its content, and in a test without an app that view names nothing. `close` fails when the lists cannot be read,
    /// because another SwiftUI can keep them elsewhere, and what a test does not want to see is not in an empty tree.
    private var elements: [NSObject] {
        func views(in view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        func elements(in node: NSObject) -> [NSObject] {
            guard !node.isAccessibilityElement else { return [node] }
            // The node of a lazy stack has its list from a superclass.
            let mirrors = sequence(first: Mirror(reflecting: node), next: \.superclassMirror)
            guard let children = mirrors.lazy.compactMap({ $0.descendant("children") as? [NSObject] }).first else {
                // A view is asked for its own nodes below.
                if !(node is UIView) { unreadNodes.insert("\(Swift.type(of: node))") }
                return []
            }
            hasReadTree = hasReadTree || !children.isEmpty
            return children.flatMap(elements)
        }
        window.layoutIfNeeded()
        hasAskedForElements = true
        return views(in: window).flatMap { $0.automationElements ?? [] }.compactMap { $0 as? NSObject }.flatMap(elements)
    }

    /// The window at one pixel a point.
    private var drawn: Pixels? {
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image {
            window.layer.render(in: $0.cgContext)
        }
        return image.cgImage.flatMap { try? Pixels($0) }
    }

    /// Whether the cover has something dark in its top right corner, as the cloud's ground is and a placeholder is not.
    func hasDarkCorner(_ tile: Tile) throws -> Bool {
        let pixels = try #require(drawn)
        let (right, top) = (Int(tile.frame.maxX), Int(tile.frame.minY))
        let dark = (top + 5..<top + 30).flatMap { y in (right - 30..<right - 5).map { (x: $0, y: y) } }.filter {
            let color = pixels.rgb($0.x, $0.y)
            return max(color.red, color.green, color.blue) < 150
        }
        return dark.count > 100
    }

    /// The row of the window in which the heading over the results begins, and nil while there are none.
    var resultsTop: Int? {
        guard let pixels = drawn else { return nil }
        // Below the chips, whose row the image leaves empty, only the heading is black at the left edge.
        return (285..<pixels.height).first { y in
            (16..<40).contains { x in
                let color = pixels.rgb(x, y)
                return max(color.red, color.green, color.blue) < 60
            }
        }
    }

    /// How wide a source's row is with this many cards of 132 pt, 14 pt apart.
    static func width(_ cards: Int) -> CGFloat {
        CGFloat(cards * 132 + (cards - 1) * 14)
    }

    /// Each source's row of results, which is a list inside Library's own.
    var rows: [UIScrollView] {
        // The chips above are such a list too.
        lists(depth: 1).filter { $0.bounds.height > 100 }
    }

    /// The lists of a live source that are in the window, seen or not. The first list comes before the answer to a
    /// search.
    var feedLists: [UICollectionView] {
        lists(depth: 0).compactMap { $0 as? UICollectionView }
    }

    /// Library's own list, with everything on its page.
    var page: UIScrollView? { lists(depth: 0).first }

    /// The lists that are in this many others.
    private func lists(depth wanted: Int) -> [UIScrollView] {
        func lists(in view: UIView, depth: Int) -> [UIScrollView] {
            let list = view as? UIScrollView
            let inside = view.subviews.flatMap { lists(in: $0, depth: depth + (list == nil ? 0 : 1)) }
            return (depth == wanted ? [list].compactMap { $0 } : []) + inside
        }
        window.layoutIfNeeded()
        return lists(in: window, depth: 0)
    }

    var field: UISearchTextField? {
        func find(in view: UIView) -> UISearchTextField? {
            (view as? UISearchTextField) ?? view.subviews.lazy.compactMap(find).first
        }
        window.layoutIfNeeded()
        return find(in: window)
    }

    /// Where the search field's loading indicator stands in the window, and nil while there is none.
    var spinner: CGRect? {
        field.flatMap { indicator(in: $0) }.map { $0.convert($0.bounds, to: window) }
    }

    /// The loading indicator on the page itself.
    var pageSpinner: UIView? {
        window.layoutIfNeeded()
        return indicator(in: window)
    }

    private func indicator(in view: UIView) -> UIView? {
        // SwiftUI keeps the view of an indicator that it no longer shows.
        guard !view.isHidden, view.alpha > 0.01 else { return nil }
        return (view as? UIActivityIndicatorView) ?? view.subviews.lazy
            .filter { view is UISearchTextField || !($0 is UISearchTextField) }
            .compactMap { self.indicator(in: $0) }.first
    }

    private func path(_ query: String) -> String {
        source.kind == .opds ? "/search?query=\(query)" : "/api/library/search?q=\(query)"
    }
}
#endif
