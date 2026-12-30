#if canImport(AppKit)
import AppKit
import SwiftUI
import Testing
@testable import ReaderEngine

/// What a click on guarded glass does, with SwiftUI's own search for what it falls on. A finger on iOS also presses
/// controls near it, which only a real touch shows (O1014).
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct TapGuardViewTests {
    @Test func onGuardedGlassAControlAnswersAndAClickBesideItOrOnADisabledOneDoesNotReachThePage() {
        let bar = Bar(isGuarded: true)
        defer { bar.close() }
        for place in [Bar.gap, Bar.disabledControl, Bar.text] { bar.click(place) }
        #expect(bar.answers.isEmpty)
        bar.click(Bar.control)
        #expect(bar.answers == ["control"])
    }

    @Test func aClickPastTheRoundEndOfTheGlassIsThePages() {
        let bar = Bar(isGuarded: true)
        defer { bar.close() }
        for place in Bar.corners { bar.click(place) }
        #expect(bar.answers == Array(repeating: "page", count: 4))
    }

    @Test func withItsGuardOffTheGlassLetsClicksBesideItsControlsThroughToThePage() {
        let bar = Bar(isGuarded: false)
        defer { bar.close() }
        bar.click(Bar.gap)
        bar.click(Bar.control)
        #expect(bar.answers == ["page", "control"])
    }
}

/// A capsule of glass over a page, in a window that nobody sees.
@MainActor
private final class Bar {
    static let size = CGSize(width: 240, height: 44)
    static let control = CGPoint(x: 50, y: 22)
    static let gap = CGPoint(x: 80, y: 22)
    static let disabledControl = CGPoint(x: 110, y: 22)
    static let text = CGPoint(x: 170, y: 22)
    static let corners = [CGPoint(x: 2, y: 2), CGPoint(x: 238, y: 2), CGPoint(x: 2, y: 42), CGPoint(x: 238, y: 42)]

    private final class Log {
        var answers: [String] = []
    }

    private struct Root: View {
        let log: Log
        let isGuarded: Bool

        var body: some View {
            HStack(spacing: 20) {
                button("control").takesTaps()
                button("disabled control").takesTaps().disabled(true)
                Text("12 of 48").frame(width: 60, height: 44)
            }
            .padding(.leading, 30)
            .frame(width: Bar.size.width, height: Bar.size.height, alignment: .leading)
            .keepsTaps(in: Capsule(), isOn: isGuarded)
            // Around the glass and not behind it. From a view behind, macOS keeps every click that is on the shape of the
            // glass, with the guard or without.
            .contentShape(.rect)
            .onTapGesture { log.answers.append("page") }
        }

        private func button(_ name: String) -> some View {
            Button { log.answers.append(name) } label: {
                Color.blue.frame(width: 40, height: 44).contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }

    private let log = Log()
    private let window: NSWindow

    var answers: [String] { log.answers }

    init(isGuarded: Bool) {
        _ = NSApplication.shared
        window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: 100, y: 100), size: Self.size), styleMask: .borderless,
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        let host = NSHostingView(rootView: Root(log: log, isGuarded: isGuarded))
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
    }

    func close() {
        window.close()
    }

    func click(_ place: CGPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(
                with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )
            event.map(window.sendEvent)
        }
    }
}
#endif
