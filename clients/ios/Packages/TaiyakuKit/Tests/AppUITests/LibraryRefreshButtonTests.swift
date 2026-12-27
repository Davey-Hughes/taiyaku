import CoreModels
import Foundation
import Storage
import Testing
@testable import AppUI

/// The button in the corner of the Library: to refresh, or to see how far the sources are that are being read.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct LibraryRefreshButtonTests {
    @Test("The button shows the list while a source is read, whichever library is on screen, and refreshes otherwise")
    func state() {
        typealias State = LibraryRefreshButtonState
        #expect(State(readCount: 0, isRefreshing: false, canRefreshScope: true) == .refresh(isEnabled: true))
        #expect(State(readCount: 0, isRefreshing: true, canRefreshScope: true) == .refresh(isEnabled: false))
        #expect(State(readCount: 0, isRefreshing: false, canRefreshScope: false) == .refresh(isEnabled: false))
        #expect(State(readCount: 2, isRefreshing: true, canRefreshScope: false) == .reading(count: 2))
    }

    @Test("A tap that began on the spinner does not refresh when the last read has just ended")
    func taps() {
        let now = ContinuousClock.now
        func tap(_ state: LibraryRefreshButtonState, after pause: Duration?) -> LibraryRefreshButtonState.TapResult {
            state.tapResult(at: now, lastReadEnd: pause.map { now - $0 })
        }
        let refresh = LibraryRefreshButtonState.refresh(isEnabled: true)
        #expect(tap(refresh, after: .zero) == .nothing)
        #expect(tap(refresh, after: .milliseconds(499)) == .nothing)
        #expect(tap(refresh, after: .milliseconds(500)) == .refresh)
        #expect(tap(refresh, after: nil) == .refresh)
        for pause in [nil, .zero, .milliseconds(499), .seconds(1)] as [Duration?] {
            #expect(tap(.reading(count: 1), after: pause) == .openList)
        }
    }

    @Test("VoiceOver says what the button does, and how many sources are being read")
    func accessibility() {
        let (refresh, reading) = (LibraryRefreshButtonState.refresh(isEnabled: true), LibraryRefreshButtonState.reading)
        #expect(refresh.accessibilityLabel == "Refresh Library")
        #expect(refresh.accessibilityHint.isEmpty)
        #expect(reading(1).accessibilityLabel == "1 source is being read")
        #expect(reading(2).accessibilityLabel == "2 sources are being read")
        #expect(reading(2).accessibilityHint == "Shows how far each one is")
    }

    @Test("The list says since when a source is read, with the day unless that is today")
    func startTexts() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        func date(day: Int, hour: Int, minute: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute)))
        }
        let start = try date(day: 22, hour: 20, minute: 14)
        func text(now: Date) -> String {
            startText(start, now: now, calendar: calendar, locale: Locale(identifier: "en_GB"))
        }
        #expect(try text(now: date(day: 22, hour: 23, minute: 59)) == "Since 20:14")
        #expect(try text(now: date(day: 23, hour: 0, minute: 0)) == "Since 22 Dec at 20:14")
    }

    @Test("What is told while an alert is up comes after it, and does not change its text")
    func messageWaitsForTheOpenAlert() async throws {
        let defaults = InMemoryUserDefaults(suiteName: "taiyaku.test.\(UUID().uuidString)")
        let environment = AppEnvironment(database: try DatabaseManager.inMemory(), userDefaults: defaults)
        environment.rootAlertDismissDelay = .zero
        environment.tell("The first.")
        #expect(environment.lastErrorMessage == "The first.")
        environment.tell("The second.")
        environment.tell("The third.")
        #expect(environment.lastErrorMessage == "The first.")

        environment.lastErrorMessage = nil
        #expect(environment.lastErrorMessage == nil)
        try await eventually("The others are lost") { environment.canPresentRootAlert }
        #expect(environment.lastErrorMessage == "The second.\nThe third.")
    }

    @Test("An alert that comes while the list is open waits until the list has closed, and is not lost")
    func alertWaitsForTheList() throws {
        let defaults = InMemoryUserDefaults(suiteName: "taiyaku.test.\(UUID().uuidString)")
        let environment = AppEnvironment(database: try DatabaseManager.inMemory(), userDefaults: defaults)
        var listID: UUID?
        environment.registerChildModal(into: &listID)
        environment.lastErrorMessage = "The server is offline."
        #expect(!environment.canPresentRootAlert)

        environment.unregisterChildModal(from: &listID)
        #expect(environment.canPresentRootAlert)
        #expect(environment.lastErrorMessage == "The server is offline.")
    }
}
