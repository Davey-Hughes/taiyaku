#if canImport(UIKit)
import CoreModels
import OPDSClient
import Storage
import SwiftUI
import TaiyakuDesign
import Testing
import TestSupport
import UIKit
@testable import AppUI

/// The reading line and the caption on a Continue card, which only UIKit builds.
@MainActor
struct ContinueReadLineLayoutTests {
    @Test("Lines in Continue lie at one height, the foot of their covers, whatever shape the images are")
    func continueLinesShareOneHeight() throws {
        let stage = try Stage()
        let tall = stage.cover("tall", size: CGSize(width: 200, height: 300), color: .blue)
        let wide = stage.cover("wide", size: CGSize(width: 300, height: 200), color: .green)
        func row(showsProgress: Bool) throws -> Pixels {
            try stage.draw(HStack(alignment: .top, spacing: 12) {
                Stage.card(Stage.read(page: 12, of: 48), cover: tall, showsProgress: showsProgress)
                Stage.card(Stage.read(page: 24, of: 48), cover: wide, showsProgress: showsProgress)
            })
        }
        let covers = try row(showsProgress: false)
        let lines = try row(showsProgress: true)
        let isBlue = { (c: (red: Int, green: Int, blue: Int)) in c.blue > 200 && c.red < 60 && c.green < 60 }
        let isGreen = { (c: (red: Int, green: Int, blue: Int)) in c.green > 200 && c.red < 60 && c.blue < 60 }
        var feet: [Int] = []
        for (index, isCover) in [isBlue, isGreen].enumerated() {
            // 20 pt into each card: past the rounded corner, and inside the shorter fill.
            let column = (index * (112 + 12) + 20) * Stage.scale
            let cover = (0..<covers.height).filter { isCover(covers.rgb(column, $0)) }
            let line = (0..<lines.height).filter { lines.isAccent(x: column, y: $0) }
            #expect(cover.count == 168 * Stage.scale)
            #expect(line.count == 2 * Stage.scale)
            #expect(line.last == cover.last)
            try feet.append(#require(line.last))
        }
        #expect(feet[0] == feet[1])
    }

    @Test("The line's track is the page's colour", arguments: [UIUserInterfaceStyle.light, .dark])
    func trackIsThePagesColour(style: UIUserInterfaceStyle) throws {
        let stage = try Stage()
        let blue = stage.cover("blue", size: CGSize(width: 200, height: 300), color: .blue)
        let pixels = try stage.draw(
            Stage.card(Stage.read(page: 12, of: 48), cover: blue, showsProgress: true),
            style: style
        )
        let page = pixels.rgb(200 * Stage.scale, 20 * Stage.scale)
        // Beyond the fill, between the cover's border and the edge above the line.
        let track = pixels.rgb(90 * Stage.scale, 166 * Stage.scale)
        #expect(style == .dark ? page.red < 30 : page.red > 225)
        let mix = Double(TaiyakuTheme.readLineTrackMix) / 100
        for (drawn, page, cover) in [(track.red, page.red, 0), (track.green, page.green, 0), (track.blue, page.blue, 255)] {
            let expected = Double(page) * mix + Double(cover) * (1 - mix)
            #expect(abs(Double(drawn) - expected) <= 3, "drawn \(drawn), expected \(expected)")
        }
    }

    @Test("A card is as tall with progress as without, whatever its caption says", arguments: DynamicTypeSize.allCases)
    func cardsAreEquallyTall(textSize: DynamicTypeSize) throws {
        let stage = try Stage()
        let volumes = [
            Stage.read(number: 1, end: 3, page: 188, of: 400),
            Stage.read(number: nil, page: 188, of: 400),
            // With no place to give, these say the volume alone and nothing.
            Stage.volume(number: 1, end: 3),
            Stage.volume(number: nil),
        ]
        let heights = volumes.flatMap { volume in
            [true, false].map { stage.height(of: Stage.card(volume, showsProgress: $0), textSize: textSize) }
        }
        #expect(Set(heights).count == 1, "\(heights)")
    }

    @Test("A Continue caption never cuts off a number", arguments: DynamicTypeSize.allCases)
    func captionsKeepTheirNumbers(textSize: DynamicTypeSize) throws {
        let stage = try Stage()
        /// With no page count there is no line, so two cards differ in their captions alone.
        func image(_ number: Double?, _ end: Double? = nil, page: Int, showsProgress: Bool = true) throws -> Data {
            let volume = Stage.read(number: number, end: end, page: page, of: 0)
            return try stage.image(Stage.card(volume, showsProgress: showsProgress), textSize: textSize)
        }
        // With its last digit cut off, a number would draw the same as the next.
        #expect(try image(100, 112, page: 1888) != image(100, 112, page: 1889))
        #expect(try image(100, 112, page: 1, showsProgress: false) != image(100, 113, page: 1, showsProgress: false))

        // The volume shows where the caption fits, and is gone whole where it does not.
        if textSize <= .large {
            #expect(try image(3, page: 19) != image(nil, page: 19))
        }
        #expect(try image(100, 112, page: 1888) == image(nil, page: 1888))
    }

    @Test("Continue names the volume of a server's book, and not of an import, whose number the app gave it")
    func importsGoByTheirPlaceAlone() async throws {
        func screen(from kind: SourceKind, number: Double?) async throws -> Pixels {
            let stage = try Stage()
            let series = Series(id: "tale", sourceID: "s", title: "Tale", volumeCount: 1, unreadCount: 1)
            try stage.store([series], volumes: [Stage.volume("t", in: "tale", number: number)], from: kind)
            try stage.environment.progressStore.saveProgress(
                ReadingProgress(volumeID: "t", editionKey: "raw", pageIndex: 11, totalPages: 48)
            )
            stage.environment.reloadFromStore()
            await stage.environment.loadLibraryMetadataIfNeeded()
            let screen = try stage.draw(LibraryView(), height: 1200)
            // The card's line and none on the series, so Continue is on the screen.
            try #require(screen.lines.count == 1)
            return screen
        }
        #expect(try await screen(from: .opds, number: 3) != screen(from: .opds, number: nil))
        #expect(try await screen(from: .local, number: 3) == screen(from: .local, number: nil))
    }

    /// A long press enlarges the card where it lies, by a few points on each side, before its menu opens.
    @Test("The Continue row has room for a pressed card to grow, and takes no more of the page for it")
    func pressedCardsHaveRoomToGrow() async throws {
        let stage = try Stage()
        let series = Series(id: "tale", sourceID: "s", title: "Tale", volumeCount: 1, unreadCount: 1)
        try stage.store([series], volumes: [Stage.volume("t", in: "tale")])
        try stage.environment.progressStore.saveProgress(
            ReadingProgress(volumeID: "t", editionKey: "raw", pageIndex: 11, totalPages: 48)
        )
        stage.environment.reloadFromStore()
        await stage.environment.loadLibraryMetadataIfNeeded()
        let (page, row) = try await stage.pageWithContinueRow()
        // The line lies at the foot of the cover, which is 168 pt tall.
        let line = try #require(page.lines.first)
        let top = CGFloat(line / Stage.scale) + TaiyakuTheme.readLineHeight - 168
        let foot = top + stage.height(of: Stage.card(Stage.read(page: 12, of: 48), showsProgress: true), textSize: .large)
        #expect(top - row.minY >= 12, "row \(row), card \(top)–\(foot)")
        #expect(row.maxY - foot >= 12, "row \(row), card \(top)–\(foot)")

        // The headings above and below stay 10 and 22 pt away, and a little more to the letters in them.
        let isInk = { (y: Int) in
            (16..<100).contains { x in
                let c = page.rgb(x * Stage.scale, y * Stage.scale)
                return max(c.red, c.green, c.blue) < 60
            }
        }
        let above = try #require((0..<Int(top)).last(where: isInk))
        let below = try #require((Int(foot.rounded(.up))..<page.height / Stage.scale).first(where: isInk))
        #expect((10..<18).contains(top - CGFloat(above)), "heading \(above), card \(top)")
        #expect((22..<32).contains(CGFloat(below) - foot), "card \(foot), heading \(below)")
    }

    @Test("VoiceOver finds a grid's line as an image, and a Continue card's not at all")
    func onlyASpokenLineIsInTheAccessibilityTree() throws {
        let stage = try Stage()
        let book = Stage.read(page: 12, of: 48)
        let elements = try stage.elements(in: VStack {
            Stage.card(Stage.read(number: 1, end: 3, page: 188, of: 400), showsProgress: true)
            Stage.tile(book)
        })
        let lines = elements.filter { $0.label.contains("% read") }
        #expect(lines.map(\.label) == ["25% read"])
        #expect(lines.first?.traits.contains(.image) == true)
        // The whole caption is heard, whatever of it fits.
        #expect(elements.contains { $0.label.contains("Vol. 1–3 · page 188") })

        // The library's tiles are buttons, which speak for all they hold.
        let button = try stage.elements(in: Button {} label: { Stage.tile(book) }.buttonStyle(.plain))
        #expect(button.count == 1)
        #expect(button.first?.label.contains("25% read") == true)
    }
}

/// The captions under covers in the grids and in a series page's list, which only UIKit builds.
@MainActor
struct CoverCaptionLayoutTests {
    /// The narrowest tile of a series page and of the library's grid, and a tile in a row of search results.
    nonisolated static let widths: [CGFloat] = [112, 122, 132]

    @Test("A caption under a cover shows its last letter and its last digit", arguments: DynamicTypeSize.allCases, widths)
    func captionsAreWhole(textSize: DynamicTypeSize, width: CGFloat) throws {
        let stage = try Stage()
        // With its end cut off, a caption would draw the same as one that ends otherwise.
        for (caption, other) in [
            ("12 volumes · 10 read", "12 volumes · 10 reab"),
            ("112 volumes · 108 read", "112 volumes · 109 read"),
            ("page 1888", "page 1889"),
            ("Completed", "Completeb"),
        ] {
            let images = try [caption, other].map {
                try stage.image(CoverCaption(text: $0).font(.caption).frame(width: width), textSize: textSize)
            }
            #expect(images[0] != images[1], "\(caption)")
        }
    }

    @Test("A caption that fits on one line looks like any line of text", arguments: ["12 volumes · 10 read", "page 1888", "Completed"])
    func shortCaptionsStayAsTheyAre(caption: String) throws {
        let stage = try Stage()
        let plain = Text(caption).font(.caption).lineLimit(1).frame(width: 122)
        let drawn = CoverCaption(text: caption).font(.caption).frame(width: 122)
        #expect(try stage.image(drawn, textSize: .large) == stage.image(plain, textSize: .large))
    }

    @Test("A caption too long for its line breaks after the dot, and a word never breaks")
    func captionsBreakBetweenPhrases() throws {
        let caption = CoverCaption(text: "99 volumes · 88 read").font(.caption).frame(width: 122, alignment: .leading)
        let pixels = try Pixels(of: caption.environment(\.dynamicTypeSize, .accessibility5), scale: 2)
        let lower = (pixels.height / 2)..<pixels.height
        let start = try #require((0..<pixels.width).first { x in lower.contains { pixels.alpha(x: x, y: $0) > 128 } })
        // The lower line starts with a digit, which is several times as tall as the dot.
        let ink = lower.filter { y in (start..<start + 8).contains { pixels.alpha(x: $0, y: y) > 128 } }
        #expect(ink.count > pixels.height / 8)

        let stage = try Stage()
        let word = CoverCaption(text: "Completed").font(.caption).frame(width: 122)
        let line = Text(verbatim: "1").font(.caption)
        #expect(stage.height(of: word, textSize: .accessibility5) <= stage.height(of: line, textSize: .accessibility5))
    }

    @Test("A library tile's count of finished volumes is never cut off", arguments: DynamicTypeSize.allCases, [122, 132])
    func tilesKeepTheirCounts(textSize: DynamicTypeSize, width: CGFloat) throws {
        let stage = try Stage()
        func image(read: Int) throws -> Data {
            try stage.image(Stage.seriesTile(volumes: 12, read: read).frame(width: width), textSize: textSize)
        }
        #expect(try image(read: 10) != image(read: 11))
    }

    @Test("The name of a book's series is cut off after two lines, and does not shrink", arguments: DynamicTypeSize.allCases)
    func longSeriesNamesAreCutOff(textSize: DynamicTypeSize) throws {
        let stage = try Stage()
        let book = Series(id: "book", sourceID: "s", title: "Volume 12", volumeCount: 1, unreadCount: 1, itemKind: .book)
        // A name that shrank, or took a third line, would draw its end too.
        let images = try ["", " Again"].map {
            try stage.image(Stage.seriesTile(book, seriesName: Stage.longName + $0).frame(width: 132), textSize: textSize)
        }
        #expect(images[0] == images[1])
    }

    @Test("Covers in one row of a grid stay level, however tall the captions under them", arguments: DynamicTypeSize.allCases)
    func coversStayLevel(textSize: DynamicTypeSize) throws {
        let stage = try Stage()
        let blue = stage.cover("blue", size: CGSize(width: 200, height: 300), color: .blue)
        let grid = LazyVGrid(columns: [GridItem(.adaptive(minimum: 122), spacing: 14, alignment: .top)]) {
            Stage.seriesTile(volumes: 12, read: 10, cover: blue)
            Stage.seriesTile(volumes: 1, read: 0, cover: blue)
        }
        let pixels = try stage.draw(grid.environment(\.dynamicTypeSize, textSize), height: 600)
        // The first tile and the second, 60 pt into each.
        let covers = [60, 200].map { x in
            (0..<pixels.height).filter {
                let c = pixels.rgb(x * Stage.scale, $0)
                return c.blue > 200 && c.red < 60 && c.green < 60
            }
        }
        #expect(covers[0].count > 150 * Stage.scale)
        #expect(covers[0] == covers[1])
    }

    @Test(
        "Every tile and every cover in a row of search results is as large, whatever its caption",
        arguments: DynamicTypeSize.allCases, [
            (own: [5, 112, 0], onServer: []), ([0, 112, 5], []), ([112], [5, 0, 112]), ([0], [112, 5, 0]), ([], [0, 112, 5]),
        ]
    )
    func searchRowTilesAreEqual(textSize: DynamicTypeSize, volumeCounts: (own: [Int], onServer: [Int])) throws {
        let stage = try Stage()
        let blue = stage.cover("blue", size: CGSize(width: 200, height: 300), color: .blue)
        // In the library's scroll view the row is as tall as its first tile: one with a short caption, or with none, as
        // a series without volumes has. "112 volumes · 108 read" takes two lines from the default size up, and the
        // "112 volumes" of a server's series from a larger one. The name of a book's series can be longer still.
        let items = volumeCounts.own.map {
            Series(id: "\($0)", sourceID: "s", title: "Tale", volumeCount: $0, unreadCount: $0 == 112 ? 4 : $0)
        }
        let address = try #require(URL(string: "https://books.local"))
        let hits = volumeCounts.onServer.map {
            ServerHit(
                id: "hit \($0)", sourceID: "s", title: "Tale", author: nil, coverURL: nil,
                content: .series(OPDSLink(href: address, title: "Tale", numberOfItems: $0))
            )
        } + [ServerHit(
            id: "book", sourceID: "s", title: "Volume 12", author: nil, coverURL: nil,
            content: .book(OPDSPublication(id: "book", title: "Volume 12", series: .init(name: Stage.longName)))
        )]
        let source = Source(id: "s", kind: .opds, name: "Server", baseURL: address)
        let red = Color(red: 1, green: 0, blue: 0)
        let row = SourceSearchRow(row: .init(source: source, items: items, serverHits: hits), columns: []) {
            Stage.seriesTile($0, cover: blue).background(red)
        } hitTile: {
            Stage.seriesTile($0.shownAsSeries, seriesName: $0.seriesName, cover: blue).background(red)
        }
        let page = ScrollView { row }.environment(\.dynamicTypeSize, textSize)
        // Tiles 132 pt wide and 14 pt apart, the first 16 pt from the window's side.
        let lefts = (0..<items.count + hits.count).map { 16 + $0 * 146 }
        let pixels = try stage.draw(page, width: CGFloat(lefts.count * 146 + 42), height: 700)
        func isBlue(_ x: Int, _ y: Int) -> Bool {
            let c = pixels.rgb(x, y)
            return c.blue > 200 && c.red < 60 && c.green < 60
        }
        func isRed(_ x: Int, _ y: Int) -> Bool {
            let c = pixels.rgb(x, y)
            return c.red > 200 && c.green < 60 && c.blue < 60
        }
        let tiles = try lefts.map { left in
            let rows = (0..<pixels.height).filter { isBlue((left + 66) * Stage.scale, $0) }
            let middle = try #require(rows.first) + rows.count / 2
            let columns = ((left - 7) * Stage.scale..<(left + 139) * Stage.scale).filter { isBlue($0, middle) }
            let inTile = left * Stage.scale..<(left + 132) * Stage.scale
            let foot = try #require((0..<pixels.height).last { y in inTile.contains { isRed($0, y) } })
            return (top: rows[0], width: columns.count, height: rows.count, foot: foot)
        }
        for tile in tiles {
            #expect(tile == tiles[0])
        }
        // An edge that lies between two pixels blends one away.
        #expect(abs(tiles[0].width - 132 * Stage.scale) <= 1)
        #expect(abs(tiles[0].height - 198 * Stage.scale) <= 1)
    }

    /// A server's answer can add a digit to the number beside the name, and the button for the grid.
    @Test("A source's name has the same lines before its server's results and after", arguments: [
        DynamicTypeSize.large, .accessibility1,
    ])
    func searchRowNamesKeepTheirLines(textSize: DynamicTypeSize) async throws {
        let stage = try Stage()
        let text = "Reading Room on the Second Floor of the Old Library by the Harbour Wall"
        let names = (1...text.count).map { String(text.prefix($0)) }
        func heights(kind: SourceKind, items: Int = 1, hits: Int = 0) async throws -> [CGFloat] {
            let hits = (0..<hits).map { number in
                ServerHit(
                    id: "\(number)", sourceID: "s", title: "Tale", author: nil, coverURL: nil,
                    content: .book(OPDSPublication(id: "\(number)", title: "Tale"))
                )
            }
            let items = (0..<items).map { Series(id: "own \($0)", sourceID: "s", title: "Tale") }
            return try await stage.heightsInWindow(names, textSize: textSize) { name in
                let source = Source(id: "s", kind: kind, name: name)
                SourceSearchRow(row: .init(source: source, items: items, serverHits: hits), columns: []) { _ in
                    Color.clear.frame(height: 10)
                } hitTile: { _ in
                    Color.clear.frame(height: 10)
                }
            }
        }
        let before = try await heights(kind: .opds)
        let after = try await heights(kind: .opds, hits: 11)
        for (name, (old, new)) in zip(names, zip(before, after)) {
            #expect(old == new, "\(name)")
        }
        // No server adds to the files on the device, so without the button their name has the whole line.
        let (alone, many) = try await (heights(kind: .local), heights(kind: .local, items: 12))
        #expect(zip(alone, many).contains { $0 < $1 })
    }

    @Test("A tile outside a row of search results is only as tall as its own caption needs")
    func tilesTakeOnlyTheLinesTheyNeed() throws {
        let stage = try Stage()
        let heights = [(0, 0), (5, 0), (112, 108)].map { volumes, read in
            stage.height(of: Stage.seriesTile(volumes: volumes, read: read).frame(width: 132), textSize: .large)
        }
        #expect(heights[0] < heights[1])
        #expect(heights[1] < heights[2])
    }

    @Test(
        "A series page's page numbers are never cut off, in its grid and its list",
        arguments: [DynamicTypeSize.large, .accessibility1, .accessibility5], [false, true]
    )
    func seriesPagesKeepTheirPageNumbers(textSize: DynamicTypeSize, asList: Bool) async throws {
        func volumes(page: Int) async throws -> Pixels {
            let stage = try Stage()
            let series = Series(id: "tale", sourceID: "s", title: "Tale", volumeCount: 1, unreadCount: 1)
            var volume = Stage.volume("t", in: "tale")
            // The list says how many editions there are beside the page, which leaves it the least room.
            volume.editions.append(
                Edition(id: "t2", key: "second", label: "Second", pageCount: 48, isDefault: false, mediaKind: .comic, volumeID: "t")
            )
            try stage.store([series], volumes: [volume])
            try stage.environment.progressStore.saveProgress(
                ReadingProgress(volumeID: "t", editionKey: "raw", pageIndex: page - 1, totalPages: 0)
            )
            stage.environment.reloadFromStore()
            // Wide enough for the narrowest tile, three to a row; the list has least room in the narrowest window.
            return try await stage.drawVolumes(of: series, asList: asList, textSize: textSize, width: asList ? 320 : 402)
        }
        #expect(try await volumes(page: 1888) != volumes(page: 1889))
    }

    @Test(
        "A book's percent has room in a series page's list beside both labels",
        arguments: [DynamicTypeSize.large, .accessibility1, .accessibility5]
    )
    func listsKeepABooksPercent(textSize: DynamicTypeSize) async throws {
        func volumes(percent: Int) async throws -> Pixels {
            let stage = try Stage()
            let series = Series(id: "tale", sourceID: "s", title: "Tale", volumeCount: 1, unreadCount: 1)
            var volume = Stage.volume("t", in: "tale")
            volume.mediaKind = .epub
            volume.editions = ["raw", "second"].map {
                Edition(id: $0, key: $0, label: $0, pageCount: 0, isDefault: $0 == "raw", mediaKind: .epub, volumeID: "t")
            }
            try stage.store([series], volumes: [volume])
            let place = BookLocator(chapterIndex: 1, chapterProgress: 0, bookProgress: Double(percent) / 100)
            try stage.environment.progressStore.saveProgress(
                ReadingProgress(volumeID: "t", editionKey: "raw", pageIndex: 0, totalPages: 0, bookLocator: place)
            )
            stage.environment.reloadFromStore()
            return try await stage.drawVolumes(of: series, asList: true, textSize: textSize, width: 320)
        }
        let (one, other) = try await (volumes(percent: 45), volumes(percent: 46))
        // The line on the cover differs as well, so only what is beside the cover counts.
        let beside = (90 * Stage.scale)..<one.width
        #expect((0..<one.height).contains { y in beside.contains { one.rgb($0, y) != other.rgb($0, y) } })
    }
}

/// What the two settings turn off, on the screens themselves.
@MainActor
struct ReadingProgressSettingTests {
    @Test("Continue's setting and Reading Progress each reach their own part of the library")
    func library() async throws {
        /// `read` is whether the grid's book is part-read and two volumes of its series are finished.
        func screen(_ strip: ContinueStripMode, marks: Bool, read: Bool = true) async throws -> Pixels {
            let stage = try Stage()
            try stage.store(
                [
                    Series(
                        id: "book", sourceID: "s", title: "Book", volumeCount: 1, unreadCount: 1,
                        itemKind: .book, standaloneVolumeID: "b"
                    ),
                    Series(id: "tale", sourceID: "s", title: "Tale", volumeCount: 5, unreadCount: read ? 3 : 5),
                ],
                volumes: [
                    Stage.volume("b", in: "book", number: nil, state: read ? .inProgress : .unread, percent: 62),
                    Stage.volume("t", in: "tale"),
                ]
            )
            try stage.environment.progressStore.saveProgress(
                ReadingProgress(volumeID: "t", editionKey: "raw", pageIndex: 11, totalPages: 48)
            )
            stage.environment.preferences.continueStrip = strip
            stage.environment.preferences.readingProgress = marks
            stage.environment.reloadFromStore()
            await stage.environment.loadLibraryMetadataIfNeeded()
            return try stage.draw(LibraryView(), height: 1200)
        }

        let both = try await screen(.progress, marks: true).lines
        try #require(both.count == 2)
        #expect(try await screen(.progress, marks: false).lines == [both[0]])
        #expect(try await screen(.covers, marks: true).lines == [both[1]])
        #expect(try await screen(.covers, marks: false).lines == [])
        // Without the row the grid moves up.
        let gridAlone = try await screen(.off, marks: true).lines
        #expect(gridAlone.count == 1 && gridAlone[0] < both[1])

        // Off, the grid tells nothing of what is read: no line, no count under a series and none on its cover.
        #expect(try await screen(.covers, marks: false) == screen(.covers, marks: false, read: false))
        #expect(try await screen(.covers, marks: true) != screen(.covers, marks: true, read: false))
    }

    @Test("Reading Progress hides the marks of a series page, in its grid and its list", arguments: [false, true])
    func seriesPage(asList: Bool) async throws {
        func volumes(_ state: ServerReadState, marks: Bool) async throws -> Pixels {
            let stage = try Stage()
            let series = Series(id: "tale", sourceID: "s", title: "Tale", volumeCount: 1, unreadCount: 1)
            try stage.store([series], volumes: [Stage.volume("t", in: "tale", state: state, percent: 40)])
            stage.environment.preferences.readingProgress = marks
            return try await stage.drawVolumes(of: series, asList: asList)
        }

        let unread = try await volumes(.unread, marks: true)
        #expect(!unread.hasAccent)
        #expect(try await volumes(.inProgress, marks: true).hasAccent)
        #expect(try await volumes(.finished, marks: true).hasAccent)
        // Off, a part-read volume looks like an unread one, page count and all.
        #expect(try await volumes(.inProgress, marks: false) == unread)
        #expect(try await !volumes(.finished, marks: false).hasAccent)
    }

    @Test("A tile keeps the arrow of a book that is offline, with and without marks", arguments: [true, false])
    func offlineArrowStays(marks: Bool) throws {
        let stage = try Stage()
        /// The area of the arrow's disc, in square points, on a tile as wide as the grid's.
        func green(isOffline: Bool) throws -> Int {
            let tile = Stage.tile(Stage.volume(), showsProgress: marks, isOffline: isOffline)
            return try stage.draw(tile.frame(width: 170)).greenCount / (Stage.scale * Stage.scale)
        }
        #expect(try green(isOffline: false) == 0)
        let disc = try green(isOffline: true)
        #expect(disc > 50, "\(disc)")
    }
}

private extension Pixels {
    var hasAccent: Bool {
        (0..<height).contains { y in (0..<width).contains { isAccent(x: $0, y: y) } }
    }

    /// How many pixels are the system green, which marks what is offline.
    var greenCount: Int {
        (0..<height).reduce(0) { count, y in
            count + (0..<width).count {
                let c = rgb($0, y)
                return c.green > 170 && c.red < 110 && c.blue < 140
            }
        }
    }

    /// The first row of each reading line's fill, from the top: a band of accent as tall as a line, give or take
    /// the row that a line between two pixels blends away.
    var lines: [Int] {
        let rows = (0..<height).filter { y in (0..<width).contains { isAccent(x: $0, y: y) } }
        let tall = Int(TaiyakuTheme.readLineHeight) * Stage.scale
        return rows.filter { !rows.contains($0 - 1) }.filter { start in
            let end = (start...).first { !rows.contains($0) } ?? start
            return abs(end - start - tall) <= 1
        }
    }
}

/// Shows and draws library views in a window, with covers taken from memory.
@MainActor
final class Stage {
    nonisolated static let scale = 2

    struct Element {
        let label: String
        /// What Voice Control takes for it. Empty when that is the label.
        let inputLabels: [String]
        let traits: UIAccessibilityTraits
        /// In the screen's coordinates.
        let frame: CGRect
    }

    let environment: AppEnvironment
    private let covers = CoverImageCache()
    private let defaults = EphemeralUserDefaults()

    init() throws {
        environment = try AppEnvironment(
            database: .inMemory(),
            coverCache: covers,
            userDefaults: defaults.defaults
        )
    }

    // MARK: - Fixtures

    static func volume(
        _ id: String = "v",
        in series: String = "series",
        number: Double? = 3,
        end: Double? = nil,
        state: ServerReadState? = nil,
        percent: Int = 0
    ) -> Volume {
        Volume(
            id: id,
            sourceID: "s",
            seriesID: series,
            title: "Title",
            volumeNumber: number,
            volumeEnd: end,
            editions: [Edition(id: id, key: "raw", label: "Japanese Edition", pageCount: 48, isDefault: true, mediaKind: .comic, volumeID: id)],
            serverReadState: state,
            serverPlace: state == .inProgress ? ServerPlace(page: 19, percent: percent) : nil
        )
    }

    /// A comic at `page`, counted from 1, on this device.
    static func read(number: Double? = 3, end: Double? = nil, page: Int, of pages: Int) -> Volume {
        var volume = volume(number: number, end: end)
        volume.progress = ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: page - 1, totalPages: pages)
        return volume
    }

    static func card(_ volume: Volume, cover: URL? = nil, showsProgress: Bool) -> ContinueReadingCard {
        ContinueReadingCard(
            volume: volume,
            coverURL: cover,
            fallbackCoverURL: nil,
            authHeader: nil,
            sourceKind: .taiyaku,
            isOffline: false,
            showsProgress: showsProgress,
            onTap: {}
        )
    }

    static func tile(_ book: Volume, showsProgress: Bool = true, isOffline: Bool = false) -> SeriesGridTile {
        SeriesGridTile(
            series: Series(id: "book", sourceID: "s", title: "Book", volumeCount: 1, unreadCount: 1, itemKind: .book),
            coverURL: nil,
            fallbackCoverURL: nil,
            authHeader: nil,
            source: nil,
            standaloneVolume: book,
            isOffline: isOffline,
            showsProgress: showsProgress
        )
    }

    static func seriesTile(volumes: Int, read: Int, cover: URL? = nil) -> SeriesGridTile {
        seriesTile(
            Series(id: "tale", sourceID: "s", title: "Tale", volumeCount: volumes, unreadCount: volumes - read),
            cover: cover
        )
    }

    static let longName = "The Harbour Master Who Was Reborn as a Lighthouse and Kept the Whole Fleet Waiting"

    static func seriesTile(_ series: Series, seriesName: String? = nil, cover: URL? = nil) -> SeriesGridTile {
        SeriesGridTile(
            series: series,
            coverURL: cover,
            fallbackCoverURL: nil,
            authHeader: nil,
            source: nil,
            standaloneVolume: nil,
            isOffline: false,
            showsProgress: true,
            seriesName: seriesName
        )
    }

    func cover(_ name: String, size: CGSize, color: UIColor) -> URL {
        let url = URL(fileURLWithPath: "/unused-\(name).png")
        let image = UIGraphicsImageRenderer(size: size).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        if let key = CoverImageCacheKey.cacheKey(url: url, authHeader: nil) {
            covers.store(image, forKey: key)
        }
        return url
    }

    func store(_ series: [Series], volumes: [Volume], from kind: SourceKind = .opds) throws {
        let source = Source(id: "s", kind: kind, name: "Server", baseURL: URL(string: "https://books.local"))
        try environment.catalogStore.upsertSources([source])
        try environment.catalogStore.upsertCatalog(sourceID: source.id, series: series, volumes: volumes)
        environment.reloadFromStore()
    }

    // MARK: - Measuring and drawing

    func height(of view: some View, textSize: DynamicTypeSize) -> CGFloat {
        UIHostingController(rootView: view.environment(environment).environment(\.dynamicTypeSize, textSize))
            .sizeThatFits(in: CGSize(width: 402, height: CGFloat.infinity)).height
    }

    private final class Heights {
        var byName: [String: CGFloat] = [:]
    }

    /// How tall each view is in a window, where one can also know its own width.
    func heightsInWindow(
        _ names: [String],
        textSize: DynamicTypeSize,
        @ViewBuilder view: @escaping (String) -> some View
    ) async throws -> [CGFloat] {
        let heights = Heights()
        let page = ScrollView {
            VStack(spacing: 0) {
                ForEach(names, id: \.self) { name in
                    view(name).onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights.byName[name] = $0 }
                }
            }
        }
        let window = show(page.environment(\.dynamicTypeSize, textSize), height: 874)
        defer { window.isHidden = true }
        // A view that learns its width is laid out once more.
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(20))
            window.layoutIfNeeded()
        }
        return try names.map { try #require(heights.byName[$0]) }
    }

    func image(_ view: some View, textSize: DynamicTypeSize) throws -> Data {
        let renderer = ImageRenderer(content: view.environment(environment).environment(\.dynamicTypeSize, textSize))
        renderer.scale = CGFloat(Self.scale)
        return try #require(renderer.uiImage?.pngData())
    }

    /// `view` as a window shows it on the library's background, its top left corner at the image's.
    func draw(
        _ view: some View,
        width: CGFloat = 402,
        height: CGFloat = 400,
        style: UIUserInterfaceStyle = .light
    ) throws -> Pixels {
        let page = view
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(TaiyakuTheme.surfaceGrouped)
            .ignoresSafeArea()
        let window = show(page, width: width, height: height, style: style)
        defer { window.isHidden = true }
        return try draw(window, from: 0)
    }

    /// The part of a series' page that lists its volumes, below the control that switches between grid and list.
    func drawVolumes(
        of series: Series,
        asList: Bool,
        textSize: DynamicTypeSize = .large,
        width: CGFloat = 402
    ) async throws -> Pixels {
        let page = SeriesDetailView(series: series).environment(\.dynamicTypeSize, textSize)
        let window = show(page, width: width, height: 1200)
        defer { window.isHidden = true }
        var control: UISegmentedControl?
        for _ in 0..<500 where control == nil {
            try await Task.sleep(for: .milliseconds(10))
            window.layoutIfNeeded()
            control = Self.segmentedControl(in: window)
        }
        let layout = try #require(control)
        let top = layout.convert(layout.bounds, to: window).maxY
        let grid = try draw(window, from: top)
        guard asList else { return grid }
        layout.selectedSegmentIndex = 1
        // A control sends its actions through the app, and a package's tests have none.
        for target in layout.allTargets {
            for action in layout.actions(forTarget: target, forControlEvent: .valueChanged) ?? [] {
                _ = (target as NSObject).perform(Selector(action), with: layout)
            }
        }
        for _ in 0..<500 {
            try await Task.sleep(for: .milliseconds(10))
            window.layoutIfNeeded()
            let list = try draw(window, from: top)
            if list != grid { return list }
        }
        throw StillAGrid()
    }

    private struct StillAGrid: Error {}

    /// What VoiceOver can reach in `view`.
    func elements(in view: some View) throws -> [Element] {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let window = show(view, height: 874)
        defer { window.isHidden = true }
        return AccessibilityAutomation.elements(in: window).map {
            Element(
                label: $0.accessibilityLabel ?? "", inputLabels: $0.accessibilityUserInputLabels ?? [],
                traits: $0.accessibilityTraits, frame: $0.accessibilityFrame
            )
        }
    }

    /// The library's page as drawn, and where the Continue row lies in it.
    func pageWithContinueRow() async throws -> (page: Pixels, row: CGRect) {
        let window = show(LibraryView().background(TaiyakuTheme.surfaceGrouped).ignoresSafeArea(), height: 1200)
        defer { window.isHidden = true }
        // The row is a list in the page's own.
        func rows(in view: UIView, isInList: Bool = false) -> [UIView] {
            let isList = view is UIScrollView
            return (isList && isInList && view.bounds.height > 100 ? [view] : [])
                + view.subviews.flatMap { rows(in: $0, isInList: isInList || isList) }
        }
        for _ in 0..<500 where rows(in: window).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
            window.layoutIfNeeded()
        }
        let row = try #require(rows(in: window).first)
        return try (draw(window, from: 0), row.convert(row.bounds, to: window))
    }

    private func show(
        _ view: some View,
        width: CGFloat = 402,
        height: CGFloat,
        style: UIUserInterfaceStyle = .light
    ) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: height))
        window.overrideUserInterfaceStyle = style
        window.rootViewController = UIHostingController(rootView: view.environment(environment))
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    private func draw(_ window: UIWindow, from top: CGFloat) throws -> Pixels {
        let format = UIGraphicsImageRendererFormat()
        format.scale = CGFloat(Self.scale)
        format.preferredRange = .standard
        let bounds = CGRect(x: 0, y: top, width: window.bounds.width, height: window.bounds.height - top)
        let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image {
            window.layer.render(in: $0.cgContext)
        }
        return try Pixels(#require(image.cgImage))
    }

    private static func segmentedControl(in view: UIView) -> UISegmentedControl? {
        (view as? UISegmentedControl) ?? view.subviews.lazy.compactMap(segmentedControl).first
    }
}
#endif
