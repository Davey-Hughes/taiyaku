#if canImport(AppKit)
import AppKit
import CoreModels
import SwiftUI
import TestSupport
import Testing
@testable import AppUI

/// The button and its list in a window, as a person meets them. AppKit, because the package's tests run on macOS.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct LibraryRefreshButtonViewTests {
    @Test func withNothingBeingReadTheButtonOffersToRefreshAndATapReadsTheSourceOnScreenAlone() async throws {
        let shelf = try await Shelf()
        defer { shelf.close() }
        shelf.environment.selectedLibraryScope = .source(sourceID: shelf.opds.source.id)
        let button = try await shelf.button("Refresh Library")
        #expect(button.isEnabled)

        shelf.click(button)
        try await eventually("The library is not read") {
            shelf.opds.seriesTitles.contains("Forest") && !shelf.environment.isRefreshing
        }
        #expect(shelf.taiyaku.requests.isEmpty)
        #expect(!shelf.list.isOpen)
    }

    @Test func whereThereIsNothingToRefreshTheButtonIsDimmedAndATapReadsNothing() async throws {
        let shelf = try await Shelf(canRefreshScope: false)
        defer { shelf.close() }
        let button = try await shelf.button("Refresh Library")
        #expect(!button.isEnabled)

        shelf.click(button)
        // A refresh would begin in a task that the tap starts, so before this one.
        await Task {}.value
        #expect(!shelf.environment.isRefreshing)
    }

    @Test func aTapWhileTwoSourcesAreReadOpensAListWithALineForEachAndTheLastReadToEndClosesIt() async throws {
        let shelf = try await Shelf()
        defer { shelf.close() }
        let reads = try await shelf.beginReads()
        defer { reads.openGates() }
        shelf.click(try await shelf.button("2 sources are being read"))
        let lines = try await shelf.lines(2)
        #expect(lines[0].label.hasPrefix("Komga: reading the catalog"), "\(lines[0].label)")
        #expect(lines[1].label.hasPrefix("Taiyaku: reading the library"), "\(lines[1].label)")
        for line in lines { #expect(line.label.contains("Since "), "\(line.label)") }

        try await reads.taiyaku.finish()
        try await eventually("The line of a source stays after its read") { shelf.linesInList.count == 1 }
        #expect(shelf.linesInList.first?.label.hasPrefix("Komga: ") == true)
        #expect(shelf.list.isOpen)

        try await reads.opds.finish()
        try await eventually("The list stays open") { !shelf.list.isOpen && shelf.listWindow == nil }
        _ = try await shelf.button("Refresh Library")

        // The tap was for the list. Asked of the Taiyaku server, because a second refresh of an OPDS source joins the first.
        try await eventually("A refresh goes on") { !shelf.environment.isRefreshing }
        #expect(shelf.taiyaku.requestCount(for: "/api/library/series") == 1)
    }

    @Test func cancelStandsBesideTheLineOfAnOPDSSourceAloneAndEndsThatReadAndNoOther() async throws {
        let shelf = try await Shelf()
        defer { shelf.close() }
        let reads = try await shelf.beginReads()
        defer { reads.openGates() }
        shelf.click(try await shelf.button("2 sources are being read"))
        let line = try #require(try await shelf.lines(2).first)
        let cancels = shelf.elementsInList.filter { $0.label.hasPrefix("Cancel") }
        #expect(cancels.map(\.label) == ["Cancel refresh of Komga"])
        let cancel = try #require(cancels.first)
        #expect(cancel.frame.minX >= line.frame.maxX, "\(cancel.frame), \(line.frame)")

        shelf.click(cancel)
        try await eventually("The read goes on") { !shelf.environment.isRefreshing(shelf.opds.source) }
        _ = try await shelf.button("1 source is being read")
        #expect(shelf.environment.readsUnderWay.map(\.source.name) == ["Taiyaku"])

        try await reads.taiyaku.finish()
        #expect(shelf.environment.series.map(\.title) == ["Harbor"])
    }
}

/// The button in a window that nobody sees, above an OPDS source and a Taiyaku one.
@MainActor
private final class Shelf {
    @MainActor @Observable
    final class ListState {
        var isOpen = false
    }

    struct Read {
        let gate: CatalogServer.Gate
        let refresh: RefreshUnderWay

        @MainActor
        func finish() async throws {
            gate.open()
            try await refresh.end().get()
        }
    }

    struct Reads {
        let opds: Read
        let taiyaku: Read

        /// For a test that ends early. An answer held back keeps its thread for half a minute.
        func openGates() {
            opds.gate.open()
            taiyaku.gate.open()
        }
    }

    /// What VoiceOver finds: SwiftUI's own elements have the methods of `NSAccessibility` but not its protocol.
    struct Element {
        let label: String
        let isEnabled: Bool
        /// On the screen.
        let frame: CGRect

        @MainActor
        init(_ object: NSObject) {
            // A text has what it says as its value.
            label = ["accessibilityLabel", "accessibilityValue"].lazy
                .compactMap { object.value(forKey: $0) as? String }.first { !$0.isEmpty } ?? ""
            isEnabled = object.value(forKey: "accessibilityEnabled") as? Bool ?? false
            frame = object.value(forKey: "accessibilityFrame") as? CGRect ?? .zero
        }
    }

    private struct Root: View {
        @Bindable var list: ListState
        let canRefreshScope: Bool

        var body: some View {
            LibraryRefreshButton(canRefreshScope: canRefreshScope, isListOpen: $list.isOpen)
                .frame(width: 300, height: 200)
        }
    }

    let opds: OPDSLibrary
    let taiyaku: CatalogServer
    let list = ListState()
    private let window: NSWindow
    private let automation: AccessibilityAutomation

    var environment: AppEnvironment { opds.environment }

    init(canRefreshScope: Bool = true) async throws {
        opds = try await OPDSLibrary()
        taiyaku = try await opds.addTaiyakuSource().server
        opds.serveSeries(["Forest"])
        taiyaku.listTaiyakuSeries("Harbor")
        automation = AccessibilityAutomation()
        window = NSWindow(
            contentRect: CGRect(x: 100, y: 100, width: 300, height: 200), styleMask: .borderless, backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(
            rootView: Root(list: list, canRefreshScope: canRefreshScope).environment(opds.environment)
        )
        // A popover opens only over a window that is on the screen.
        window.orderFrontRegardless()
    }

    func close() {
        list.isOpen = false
        window.close()
        automation.end()
    }

    /// Begins to read the OPDS source and then the Taiyaku one. Each read lasts until its gate opens.
    func beginReads() async throws -> Reads {
        let taiyakuSource = try #require(environment.sources.first { $0.kind == .taiyaku })
        let first = try await beginRead(of: opds.source, gate: opds.server.hold("/opds"))
        return Reads(
            opds: first, taiyaku: try await beginRead(of: taiyakuSource, gate: taiyaku.hold("/api/library/series"))
        )
    }

    private func beginRead(of source: Source, gate: CatalogServer.Gate) async throws -> Read {
        let refresh = RefreshUnderWay { [environment] in try await environment.refreshSource(source) }
        _ = try await outcome(of: Task { await gate.reached() }, "\(source.name) had been asked")
        return Read(gate: gate, refresh: refresh)
    }

    /// The button once VoiceOver would say this of it.
    func button(_ label: String, sourceLocation: SourceLocation = #_sourceLocation) async throws -> Element {
        try await eventually("The button is not \(label)", sourceLocation: sourceLocation) {
            Self.elements(in: window).map(\.label) == [label]
        }
        return try #require(Self.elements(in: window).first)
    }

    var listWindow: NSWindow? {
        window.childWindows?.first { $0.isVisible }
    }

    var elementsInList: [Element] {
        listWindow.map(Self.elements) ?? []
    }

    var linesInList: [Element] {
        elementsInList.filter { $0.label.contains(": ") }
    }

    /// The lines of the open list, once there are this many.
    func lines(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws -> [Element] {
        try await eventually("The list has no \(count) lines", sourceLocation: sourceLocation) {
            // Whoever works at this Mac need not see it.
            listWindow?.alphaValue = 0
            return linesInList.count == count
        }
        return linesInList
    }

    func click(_ element: Element) {
        let place = CGPoint(x: element.frame.midX, y: element.frame.midY)
        let target = listWindow.flatMap { $0.frame.contains(place) ? $0 : nil } ?? window
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(
                with: type, location: target.convertPoint(fromScreen: place), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            )
            event.map(target.sendEvent)
        }
    }

    private static func elements(in window: NSWindow) -> [Element] {
        func leaves(of object: NSObject) -> [NSObject] {
            let children = object.value(forKey: "accessibilityChildren") as? [NSObject] ?? []
            return children.isEmpty ? [object] : children.flatMap(leaves)
        }
        return window.contentView.map { leaves(of: $0).map(Element.init) } ?? []
    }
}
#endif
