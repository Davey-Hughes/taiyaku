#if canImport(UIKit)
import Testing
import TestSupport
@testable import ReaderEngine

extension ReaderOnScreenTests {
    /// Turning on past either end of a volume, in both ebook readers.
    @Suite(.timeLimit(.minutes(2)))
    @MainActor
    struct BookVolumeEndTests {
        @Test(
            "The first turn past an end of a volume names the volume there, and the second opens it",
            arguments: HostedBook.Reader.allCases, HostedBook.Side.allCases
        )
        func twoTurnsLeadToTheVolumeBeside(_ reader: HostedBook.Reader, _ side: HostedBook.Side) async throws {
            let book = try await HostedBook.open(reader, atEnd: side == .next)
            defer { book.close() }
            let page = await book.restingPlace()
            let expected = switch (reader, side) {
            case (.book, .previous): "The Harbour"
            case (.book, .next): "The Storm, paragraph 12."
            case (.epub, .previous): "1: Chapter 1"
            case (.epub, .next): "The boats are home."
            }
            try #require(page.contains(expected), "\(page)")

            book.turn(to: side)
            let name = side == .next
                ? "End of Vol. 2. Next volume: The Thaw" : "Start of Vol. 2. Previous volume: The Calm"
            let isNamed = await comes { book.screen.labels().contains(name) }
            #expect(isNamed, "\(book.screen.labels())")
            // The page at rest for 300 ms is also what sets the turns apart: the reader takes a second one within 250 ms
            // for an echo of the first. It takes the offer back after five seconds, so a Mac that stands still for that
            // long between the turns makes this fail.
            let stillThere = await book.restingPlace()
            #expect(stillThere == page)
            #expect(book.reports.askedForVolumes.isEmpty)

            book.turn(to: side)
            _ = await comes { !book.reports.askedForVolumes.isEmpty }
            let end = await book.restingPlace()
            #expect(end == page)
            #expect(book.reports.askedForVolumes == [side])
        }
    }
}
#endif
