#if canImport(UIKit)
import CoreModels
import Foundation
import QuartzCore
import TaiyakuAPI
import Testing
import UIKit
@testable import ReaderEngine

/// What counts as painted, and how long the clock waits for it. The times it measures are only as good as this.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct PaintClockTests {
    private nonisolated static let page = CGSize(width: 80, height: 120)
    /// In milliseconds, at the simulator's 60 Hz.
    private nonisolated static let frame = 1000.0 / 60

    private func makeReader(
        heldPages: Set<Int> = [],
        heldOtherPages: Set<Int> = [],
        failedPages: [Int: any Error] = [:],
        layoutMode: PageLayoutMode = .single
    ) async throws -> Reader {
        try await Reader(
            pages: Array(repeating: Self.page, count: 4),
            otherEditionPages: Array(repeating: Self.page, count: 4),
            initialPage: 0,
            heldPages: heldPages,
            heldOtherPages: heldOtherPages,
            failedPages: failedPages,
            viewport: CGSize(width: 1024, height: 768),
            layoutMode: layoutMode,
            workDetail: TaiyakuWorkDetail(
                work: TaiyakuWorkInfo(title: "Vol 1", reading: .ltr),
                editions: ["raw": Self.edition("Raw"), "en": Self.edition("English")],
                hub: "raw",
                alignments: [TaiyakuAlignment(from: "raw", to: "en", runs: [TaiyakuRunEntry(a: "0-3", b: "0-3")])]
            )
        )
    }

    private static func edition(_ label: String) -> TaiyakuSidecarEdition {
        TaiyakuSidecarEdition(
            label: label,
            members: [TaiyakuMember(path: "\(label).cbz", sha256: "abc", pages: 4)],
            spreads: [],
            credits: [],
            book: false
        )
    }

    // MARK: - What counts as painted

    /// Page 0 is held too, so that no cover goes over page 1 and only its loading can tell.
    @Test func aHeldPageIsNotPaintedUntilItLoads() async throws {
        let reader = try await makeReader(heldPages: [0, 1])
        reader.step(.forward)
        try #require(reader.page == 1)
        try #require(reader.controller.turnCover == nil)
        #expect(!reader.controller.hasPainted(editionKey: "raw", page: 1))

        reader.release([1])
        try await reader.wait("page 1 had loaded") { $0.display(of: 1) == .image }
        #expect(reader.controller.hasPainted(editionKey: "raw", page: 1))
        #expect(!reader.controller.hasPainted(editionKey: "raw", page: 0))
        #expect(!reader.controller.hasPainted(editionKey: "en", page: 1))
    }

    /// The page is put in its cell behind the controller's back, which leaves the cover where it is.
    @Test func aPageUnderTheTurnCoverIsNotPainted() async throws {
        let reader = try await makeReader(heldPages: [1])
        try await reader.wait("page 0 had loaded") { $0.display(of: 0) == .image }
        reader.step(.forward)
        let cell = try #require(reader.cell(of: 1) as? MangaPageCell)
        cell.applyImage(UIImage(), forPage: 1, expectedToken: cell.configurationToken)
        try #require(reader.controller.turnCover != nil)
        try #require(reader.display(of: 1) == .image)
        #expect(!reader.controller.hasPainted(editionKey: "raw", page: 1))

        reader.release([1])
        try await reader.wait("the cover was gone") { $0.controller.turnCover == nil }
        #expect(reader.controller.hasPainted(editionKey: "raw", page: 1))
    }

    /// The reader goes on without waiting for the companion, so its page alone would pass for the pair.
    @Test func aPageIsNotPaintedBeforeItsCompanion() async throws {
        let reader = try await makeReader(heldOtherPages: [0], layoutMode: .compare)
        try #require(reader.controller.currentSnapshot.layoutMode == .compare)
        let cell = try #require(reader.cell(of: 0) as? MangaPageCell)
        try await reader.wait("the read page had loaded") { _ in cell.image(forPage: 0) != nil }
        #expect(!reader.controller.hasPainted(editionKey: "raw", page: 0))

        reader.otherProvider.release([0])
        try await reader.wait("both had painted") { $0.controller.hasPainted(editionKey: "raw", page: 0) }
    }

    @Test func aPageThatFailedIsNotPainted() async throws {
        let reader = try await makeReader(failedPages: [0: URLError(.timedOut)])
        try await reader.wait("page 0 had failed") { $0.display(of: 0) == .error }
        #expect(!reader.controller.hasPainted(editionKey: "raw", page: 0))
    }

    // MARK: - The clock

    @Test func theClockTimesFromThePressToThePaint() async throws {
        var isPainted = false
        let before = CACurrentMediaTime()
        let paint = await PaintClock().time(
            press: {
                Thread.sleep(forTimeInterval: 0.1)
                Task {
                    try? await Task.sleep(for: .milliseconds(100))
                    isPainted = true
                }
            },
            isPainted: { isPainted }
        )
        let elapsed = (CACurrentMediaTime() - before) * 1000
        let milliseconds = try #require(paint).milliseconds
        #expect(milliseconds >= 200)
        #expect(milliseconds <= elapsed + Self.frame)
    }

    /// The tick is held up past the frame it is for, which then cannot show what it found.
    @Test func aPaintFoundTooLateForItsFrameHasNoLead() async throws {
        let before = CACurrentMediaTime()
        let paint = try #require(await PaintClock().time(
            press: {},
            isPainted: {
                Thread.sleep(forTimeInterval: 0.1)
                return true
            }
        ))
        let elapsed = (CACurrentMediaTime() - before) * 1000
        #expect(paint.lead < 0)
        let found = paint.milliseconds - paint.lead
        #expect(found >= 100)
        #expect(found <= elapsed)
    }

    @Test func theClockGivesUpAtItsLimit() async {
        let paint = await PaintClock().time(limit: .milliseconds(100), press: {}, isPainted: { false })
        #expect(paint == nil)
    }
}
#endif
