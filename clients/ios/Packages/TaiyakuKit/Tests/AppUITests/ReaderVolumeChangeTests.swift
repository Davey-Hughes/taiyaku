#if canImport(UIKit)
import Testing
import TestSupport
@testable import ReaderEngine

/// What a reader sees at the two ends of a volume, in the app's own reader over the app's root view.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ReaderVolumeChangeTests {
    @Test("A volume opens at the page asked for")
    func volumeOpens() async throws {
        let shelf = try await ComicShelf(pageCounts: [3])
        defer { shelf.close() }
        try await shelf.reader.open(shelf.volumes[0], page: 1)
        await shelf.reader.expectComic("Volume 1, page 2 of 3")
    }

    @Test("Going on at the end of a volume opens the next one and finishes the first")
    func goingOnOpensTheNextVolume() async throws {
        let shelf = try await ComicShelf(pageCounts: [3, 4])
        defer { shelf.close() }
        // Opened at its last page, because a turn to that page finishes a volume by itself.
        try await shelf.reader.open(shelf.volumes[0], page: 2)
        await shelf.reader.expectComic("Volume 1, page 3 of 3")
        try #require(try shelf.isFinished(shelf.volumes[0]) == false)

        try await shelf.goOnToSecondVolume()
        await shelf.reader.expectComic("Volume 2, page 1 of 4")
        #expect(try shelf.isFinished(shelf.volumes[0]))
    }

    @Test("Going back from the first page opens the volume before at its last page")
    func goingBackOpensTheVolumeBefore() async throws {
        let shelf = try await ComicShelf(pageCounts: [3, 4])
        defer { shelf.close() }
        try await shelf.reader.open(shelf.volumes[1])
        await shelf.reader.expectComic("Volume 2, page 1 of 4")

        try await shelf.reader.comic().stepBackward(animated: false)
        try await shelf.reader.screen.press("Start of Vol. 2. Previous volume: Volume 1")
        await shelf.reader.expectComic("Volume 1, page 3 of 3")
        #expect(try !shelf.isFinished(shelf.volumes[1]))
    }

    @Test("A slow next volume can be cancelled, and asked for again")
    func slowVolumeCanBeCancelled() async throws {
        let shelf = try await ComicShelf(pageCounts: [3, 4], onServer: [2])
        let gate = shelf.holdServer(for: 2)
        defer {
            gate.open()
            shelf.close()
        }
        try await shelf.reader.open(shelf.volumes[0], page: 2)
        await shelf.reader.expectComic("Volume 1, page 3 of 3")
        try await shelf.goOnToSecondVolume()
        try await shelf.reader.screen.waitFor("Opening Vol. 2…")
        // The volume that loads has a Cancel of its own, which nobody sees before the volume is opened.
        #expect(shelf.reader.screen.labels().filter { $0 == "Cancel" }.count == 1)
        try await shelf.reader.screen.press("Cancel")

        let comic = try await shelf.reader.comic()
        #expect(try !shelf.isFinished(shelf.volumes[0]))
        // The bars, as a tap in the middle of the page shows them. Their page number tells when the whole screen has taken
        // a turn in, which takes back an offer made before that.
        comic.onToggleHUD?()
        comic.stepBackward(animated: false)
        await shelf.reader.expectComic("Volume 1, page 2 of 3")
        try await shelf.reader.screen.waitFor("2 / 3")
        comic.stepForward(animated: false)
        await shelf.reader.expectComic("Volume 1, page 3 of 3")
        try await shelf.reader.screen.waitFor("3 / 3")

        gate.open()
        comic.stepForward(animated: false)
        // The offer shows that the page is read, so that the message is known to be gone.
        await shelf.reader.screen.expectGone("Opening Vol. 2…", beside: ComicShelf.offerOfSecondVolume)
        try await shelf.reader.screen.press(ComicShelf.offerOfSecondVolume)
        await shelf.reader.expectComic("Volume 2, page 1 of 4")
    }

    @Test("Going on past the last volume leaves the reader where it is")
    func lastVolumeStaysOpen() async throws {
        let shelf = try await ComicShelf(pageCounts: [3, 4])
        defer { shelf.close() }
        try await shelf.reader.open(shelf.volumes[1], page: 3)
        await shelf.reader.expectComic("Volume 2, page 4 of 4")
        let comic = try await shelf.reader.comic()
        comic.onToggleHUD?()

        comic.stepForward(animated: false)
        #expect(await comes { shelf.reader.screen.labels().contains("End of series") })
        comic.stepForward(animated: false)
        await shelf.reader.expectComic("Volume 2, page 4 of 4")
        comic.stepBackward(animated: false)
        await shelf.reader.expectComic("Volume 2, page 3 of 4")
        // The bars show the page once the whole screen has taken in what was done, and with it a volume that was opened by
        // mistake.
        #expect(await comes { shelf.reader.screen.labels().contains("3 / 4") })
        #expect(shelf.reader.comicInFront === comic)
    }
}
#endif
