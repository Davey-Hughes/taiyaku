#if canImport(UIKit)
import CoreModels
import Storage
import SwiftUI
import TaiyakuAPI
import Testing
import UIKit
@testable import AppUI

/// The strip of chips above the library's covers, which only UIKit builds.
@Suite(.serialized)
@MainActor
struct ChipStripTests {
    private static let margin: CGFloat = 16

    @Test(arguments: [LayoutDirection.leftToRight, .rightToLeft])
    func theStripAppearsWithTheLitChipInView(direction: LayoutDirection) async throws {
        let stage = StripStage(lit: 9, direction: direction)
        defer { stage.close() }

        try await stage.waitForScroll(to: 9)
    }

    @Test(arguments: [LayoutDirection.leftToRight, .rightToLeft])
    func anotherLitChipComesIntoViewAndThePageStays(direction: LayoutDirection) async throws {
        let stage = StripStage(direction: direction)
        defer { stage.close() }
        try await stage.waitForScroll(to: 0)
        // Leaves less than half of the strip on the screen.
        stage.page.contentOffset.y = 25

        for lit in [3, 9, 2, 11, 0] {
            stage.model.lit = lit
            try await stage.waitForScroll(to: lit)
            let place = try #require(stage.places[lit])
            #expect(min(place.lowerBound, stage.width - place.upperBound) == Self.margin, "\(lit)")
            #expect(stage.page.contentOffset.y == 25)
        }
    }

    @Test func aChipWhollyInViewDoesNotMoveTheStrip() async throws {
        let stage = StripStage()
        defer { stage.close() }
        try await stage.waitForScroll(to: 0)
        // Chip 3 ends 6 points before the strip's edge, closer than a chip that the strip scrolls to.
        stage.strip.contentOffset.x = 14
        try await stage.settle()
        try #require(stage.places[3] == 296...396)

        for lit in [3, 2, 3] {
            stage.model.lit = lit
            try await stage.settle()
            #expect(stage.strip.contentOffset.x == 14, "\(lit)")
        }
    }

    @Test func aChipThatGetsWiderForItsPageStaysInView() async throws {
        let stage = StripStage(lit: 3)
        defer { stage.close() }
        try await stage.waitForScroll(to: 3)

        // As a group's chip when a library in the group is opened.
        stage.model.widths[3] += 90
        stage.model.library = 1
        try await eventually("The chip is not wider") { stage.places[3].map { $0.upperBound - $0.lowerBound } == 190 }

        try await stage.waitForScroll(to: 3)
    }

    @Test func theLitChipStaysInViewAsASearchMovesItAlong() async throws {
        let stage = StripStage(lit: 11)
        defer { stage.close() }
        try await stage.waitForScroll(to: 11)

        // As when All becomes All Libraries, which pushes a chip at the strip's end out of view.
        stage.model.widths[0] += 80
        stage.model.namesAllLibraries = true
        try await eventually("The first chip is not wider") { stage.width(of: 0) == 140 }
        try await stage.waitForScroll(to: 11)

        // Coming from the end, the strip puts chip 3 at its start, and All pulls that out of view as the search ends.
        stage.model.lit = 3
        try await stage.waitForScroll(to: 3)
        stage.model.widths[0] -= 80
        stage.model.namesAllLibraries = false
        try await eventually("The first chip is not narrower") { stage.width(of: 0) == 60 }
        try await stage.waitForScroll(to: 3)
    }

    @Test func aStripScrolledAwayStaysThereThroughASearch() async throws {
        let stage = StripStage(lit: 11)
        defer { stage.close() }
        try await stage.waitForScroll(to: 11)
        stage.strip.contentOffset.x = 0
        try await stage.settle()
        try #require(!stage.isInView(11))

        for (isSearch, width) in [(true, 140), (false, 60)] as [(Bool, CGFloat)] {
            stage.model.widths[0] = width
            stage.model.namesAllLibraries = isSearch
            try await eventually("The first chip is not \(width) wide") { stage.width(of: 0) == width }
            try await stage.settle()
            #expect(stage.strip.contentOffset.x == 0, "search: \(isSearch)")
        }
    }

    @Test(arguments: [LayoutDirection.leftToRight, .rightToLeft])
    func aChipWiderThanTheStripKeepsItsStartInViewThroughASearch(direction: LayoutDirection) async throws {
        let stage = StripStage(direction: direction)
        defer { stage.close() }
        func setSearch(_ isSearch: Bool) async throws {
            let width: CGFloat = isSearch ? 140 : 60
            stage.model.widths[0] = width
            stage.model.namesAllLibraries = isSearch
            try await eventually("The first chip is not \(width) wide") { stage.width(of: 0) == width }
            try await stage.settle()
        }
        stage.model.widths[5] = 700
        stage.model.lit = 5
        try await eventually("Chip 5 does not begin in view") { stage.start(of: 5) == Self.margin }
        try await stage.settle()

        for isSearch in [true, false] {
            try await setSearch(isSearch)
            #expect(stage.start(of: 5) == Self.margin, "search: \(isSearch)")
        }

        // The person reads on to the name's end, which is in view then.
        stage.strip.contentOffset.x += direction == .leftToRight ? 320 : -320
        try await stage.settle()
        try #require(stage.start(of: 5) == Self.margin - 320)
        for isSearch in [true, false] {
            try await setSearch(isSearch)
            #expect(try #require(stage.start(of: 5)) < 0, "scrolled away, search: \(isSearch)")
        }
    }

    @Test func aStripStaysWhereThePersonScrolledIt() async throws {
        let stage = StripStage(lit: 9)
        defer { stage.close() }
        try await stage.waitForScroll(to: 9)

        for offset in [500, 100, 0] as [CGFloat] {
            stage.strip.contentOffset.x = offset
            try await stage.settle()
            #expect(stage.strip.contentOffset.x == offset)
        }
        // As after a refresh that finds a library renamed.
        stage.model.widths[4] += 10
        try await stage.settle()
        #expect(stage.strip.contentOffset.x == 0)
    }

    @Test func theLitChipIsInViewOnTheWayBackFromASeries() async throws {
        let stage = StripStage(lit: 9)
        defer { stage.close() }
        try await stage.waitForScroll(to: 9)
        stage.strip.contentOffset.x = 100
        try await stage.settle()
        try #require(!stage.isInView(9))

        stage.model.path = [1]
        try await eventually("The series is not open") { stage.places.isEmpty }
        stage.model.path = []

        try await stage.waitForScroll(to: 9)
    }

    @Test func aWindowMadeNarrowerKeepsTheLitChipInView() async throws {
        let stage = StripStage(lit: 5, width: 700)
        defer { stage.close() }
        try await stage.waitForScroll(to: 5)
        try #require(stage.places[5]?.upperBound == 646)

        stage.window.frame.size.width = 402

        try await stage.waitForScroll(to: 5)
    }

    @Test func aLargerTextKeepsTheLitChipInView() async throws {
        let stage = StripStage(lit: 5)
        defer { stage.close() }
        try await stage.waitForScroll(to: 5)

        stage.window.traitOverrides.preferredContentSizeCategory = .accessibilityLarge
        try await eventually("The chips are not wider") {
            stage.places[5].map { $0.upperBound - $0.lowerBound > 200 } == true
        }

        try await stage.waitForScroll(to: 5)
    }

    @Test(arguments: [LayoutDirection.leftToRight, .rightToLeft])
    func aChipWithNoRoomBesideItIsShownWholeAndAWiderOneFromItsStart(direction: LayoutDirection) async throws {
        let stage = StripStage(direction: direction)
        defer { stage.close() }
        for width in [369, 371, 390, 402] as [CGFloat] {
            stage.model.widths[7] = width
            for other in [0, 11] {
                stage.model.lit = other
                try await stage.waitForScroll(to: other)
                stage.model.lit = 7
                try await stage.waitForScroll(to: 7)
            }
        }

        stage.model.widths[5] = 700
        for other in [0, 11] {
            stage.model.lit = other
            try await stage.waitForScroll(to: other)
            stage.model.lit = 5
            try await eventually("From \(other), chip 5 does not begin in view") { stage.start(of: 5) == Self.margin }
        }
    }

    /// A window of a package's tests runs no scroll animation, so one that has begun does not end.
    @available(iOS 17.4, *)
    @Test(arguments: [0, 9])
    func onlyAChoiceIsAnimated(chosen: Int) async throws {
        let stage = StripStage()
        defer { stage.close() }
        try await stage.waitForScroll(to: 0)

        stage.model.lit = 9
        try await stage.waitForScroll(to: 9)
        #expect(!stage.strip.isScrollAnimating)

        // The person's own scrolling cuts the open page's chip, which can be chosen again.
        stage.strip.contentOffset.x = 600
        try await stage.settle()
        try #require(!stage.isInView(9) && !stage.strip.isScrollAnimating)
        stage.model.lit = chosen
        stage.model.choice += 1
        try await eventually("The strip does not scroll to \(chosen)") { stage.strip.isScrollAnimating }
    }

    @available(iOS 17.4, *)
    @Test func aChoiceIsNotAnimatedWithReduceMotion() async throws {
        let stage = StripStage(reducesMotion: true)
        defer { stage.close() }
        try await stage.waitForScroll(to: 0)

        stage.model.lit = 9
        stage.model.choice += 1

        try await stage.waitForScroll(to: 9)
        #expect(!stage.strip.isScrollAnimating)
    }

    @Test func theLibrarysStripFollowsTheOpenPage() async throws {
        let library = try NarrowLibrary()
        defer { library.close() }
        func open(_ scope: LibraryScope) async throws -> UIScrollView {
            library.environment.selectedLibraryScope = scope
            return try await library.settledStrip()
        }

        // Made narrow on the page of the last chip. A strip scrolled to its last chip is at its end.
        var strip = try await library.madeNarrow(on: library.lastGroup)
        #expect(library.isAtEnd(strip))
        let width = strip.contentSize.width

        strip = try await open(.all)
        #expect(strip.contentOffset.x == 0)

        // The group's chip gets the library's name too.
        strip = try await open(library.lastLibrary)
        #expect(strip.contentSize.width > width)
        #expect(library.isAtEnd(strip))
    }

    @Test func theLibrarysStripFollowsItsLitChipIntoASearch() async throws {
        let library = try NarrowLibrary()
        defer { library.close() }
        var strip = try await library.madeNarrow(on: library.lastGroup)
        let width = strip.contentSize.width

        // Turns All into All Libraries.
        library.environment.librarySearchText = "a"
        strip = try await library.settledStrip()

        #expect(strip.contentSize.width > width)
        #expect(library.isAtEnd(strip))
    }

    /// The app with two servers, whose chips take more room than an iPhone has. The last is the group Manga of the
    /// second, with Volumes and Raw.
    @MainActor
    private final class NarrowLibrary {
        let environment: AppEnvironment
        let lastGroup: LibraryScope
        let lastLibrary: LibraryScope
        private let stage: Stage
        private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))

        init() throws {
            stage = try Stage()
            environment = stage.environment
            let sources = ["home", "office"].map { id in
                // Without an address, so that a search asks no server.
                Source(id: id, kind: .taiyaku, name: id.capitalized)
            }
            try environment.catalogStore.upsertSources(sources)
            for source in sources {
                try environment.catalogStore.upsertTaiyakuLibraries(
                    sourceID: source.id,
                    libraries: [(11, "Volumes"), (12, "Raw"), (13, "Literature"), (14, "Poetry")].map { id, name in
                        TaiyakuLibrary(
                            id: TaiyakuClient.libraryID(sourceID: source.id, remoteID: id),
                            sourceID: source.id, remoteID: id, name: name
                        )
                    },
                    seriesMemberships: [],
                    volumeMemberships: []
                )
                _ = try environment.catalogStore.storeLibraryArrangement(
                    [
                        .library(13), .library(14),
                        .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11, 12])),
                    ],
                    sourceID: source.id
                )
            }
            environment.reloadFromStore()
            let group = try #require(environment.taiyakuLibraryGroups.first { $0.sourceID == "office" })
            lastGroup = .taiyakuGroup(sourceID: group.sourceID, groupID: group.id)
            lastLibrary = .taiyakuLibrary(
                sourceID: group.sourceID, libraryID: TaiyakuClient.libraryID(sourceID: group.sourceID, remoteID: 11)
            )

            window.traitOverrides.horizontalSizeClass = .regular
            window.traitOverrides.verticalSizeClass = .regular
            // The simulator can be set to another, at which a chip has no room for a longer name.
            window.traitOverrides.preferredContentSizeCategory = .large
            window.rootViewController = UIHostingController(rootView: RootNavigationView(environment: environment))
            window.makeKeyAndVisible()
        }

        func close() {
            window.isHidden = true
        }

        /// Within a pixel, as thirds of a point do not add up to the last digit.
        func isAtEnd(_ strip: UIScrollView) -> Bool {
            let end = strip.contentSize.width - strip.bounds.width
            return abs(strip.contentOffset.x - end) <= 1 / window.traitCollection.displayScale
        }

        func madeNarrow(on scope: LibraryScope) async throws -> UIScrollView {
            environment.selectedLibraryScope = scope
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            window.frame.size.width = 402
            window.traitOverrides.horizontalSizeClass = .compact
            return try await settledStrip()
        }

        func settledStrip() async throws -> UIScrollView {
            func found() -> UIScrollView? {
                window.layoutIfNeeded()
                return StripStage.views(UIScrollView.self, in: window).first {
                    $0.bounds.height < 100 && $0.contentSize.width > $0.bounds.width
                }
            }
            try await eventually("There is no strip") { found() != nil }
            try await Task.sleep(for: .milliseconds(300))
            return try #require(found())
        }
    }
}

/// A strip of twelve chips at the top of a page, in a window as wide as an iPhone.
@MainActor
final class StripStage {
    @Observable
    final class Model {
        var lit: Int
        /// The open library of those that the lit chip stands for.
        var library = 0
        var choice = 0
        var namesAllLibraries = false
        var widths: [CGFloat] = [60, 90, 120, 100, 80, 140, 70, 110, 90, 130, 75, 95]
        var path: [Int] = []

        init(lit: Int) {
            self.lit = lit
        }
    }

    struct Chip: Identifiable {
        let id: Int
        let width: CGFloat
    }

    let model: Model
    let window: UIWindow

    init(
        lit: Int = 0, width: CGFloat = 402, direction: LayoutDirection = .leftToRight, reducesMotion: Bool = false
    ) {
        model = Model(lit: lit)
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 874))
        window.traitOverrides.layoutDirection = direction == .rightToLeft ? .rightToLeft : .leftToRight
        // The simulator can be set to another.
        window.traitOverrides.preferredContentSizeCategory = .large
        window.rootViewController = UIHostingController(
            // The setting itself can only be read.
            rootView: Page(model: model).environment(\._accessibilityReduceMotion, reducesMotion)
        )
        window.makeKeyAndVisible()
    }

    func close() {
        window.isHidden = true
    }

    var width: CGFloat { window.bounds.width }

    /// Waits until the strip has drawn a change, and would have scrolled for it.
    func settle() async throws {
        for _ in 0..<20 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func waitForScroll(to chip: Int) async throws {
        try await eventually("Chip \(chip) is not in view") { isInView(chip) }
        try await settle()
        #expect(isInView(chip), "\(chip) in \(places)")
    }

    var strip: UIScrollView {
        Self.views(UIScrollView.self, in: window).first { $0.bounds.height < 100 }!
    }

    var page: UIScrollView {
        Self.views(UIScrollView.self, in: window).first { $0.bounds.height > 100 }!
    }

    /// From where to where each chip lies in the window. Empty while another page covers the strip.
    var places: [Int: ClosedRange<CGFloat>] {
        window.layoutIfNeeded()
        return Self.views(Marker.self, in: window).reduce(into: [:]) { places, marker in
            let frame = marker.convert(marker.bounds, to: nil)
            places[marker.id] = frame.minX...frame.maxX
        }
    }

    func width(of chip: Int) -> CGFloat? {
        places[chip].map { $0.upperBound - $0.lowerBound }
    }

    /// How far a chip's start is from the strip's, less than 0 where it is cut off.
    func start(of chip: Int) -> CGFloat? {
        let isRightToLeft = window.traitCollection.layoutDirection == .rightToLeft
        return places[chip].map { isRightToLeft ? width - $0.upperBound : $0.lowerBound }
    }

    func isInView(_ chip: Int) -> Bool {
        places[chip].map { $0.lowerBound >= 0 && $0.upperBound <= width } ?? false
    }

    static func views<Found: UIView>(_ type: Found.Type, in view: UIView) -> [Found] {
        ((view as? Found).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private struct Page: View {
        @Bindable var model: Model

        var body: some View {
            NavigationStack(path: $model.path) {
                ScrollView {
                    LazyVStack {
                        ChipStrip(
                            chips: model.widths.enumerated().map { Chip(id: $0.offset, width: $0.element) },
                            litChipID: model.lit,
                            page: .taiyakuLibrary(sourceID: "\(model.lit)", libraryID: "\(model.library)"),
                            choice: model.choice,
                            namesAllLibraries: model.namesAllLibraries
                        ) { chip in
                            ChipLabel(chip: chip)
                        }
                        ForEach(0..<40, id: \.self) { Text("\($0)").frame(height: 60) }
                    }
                }
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: Int.self) { Text("\($0)") }
            }
        }
    }

    private struct ChipLabel: View {
        let chip: Chip
        @ScaledMetric private var scale = 1.0

        var body: some View {
            MarkerView(id: chip.id).frame(width: chip.width * scale, height: 34)
        }
    }

    private final class Marker: UIView {
        var id = 0
    }

    private struct MarkerView: UIViewRepresentable {
        let id: Int

        func makeUIView(context: Context) -> Marker {
            let marker = Marker()
            marker.id = id
            return marker
        }

        func updateUIView(_ marker: Marker, context: Context) {}
    }
}
#endif
