import ArchiveReader
import Foundation
import Testing

/// What a comic gives when its source has each page in one size only.
@Suite(.timeLimit(.minutes(1)))
struct PageProviderDefaultsTests {
    private struct OneSize: PageProvider {
        struct NoPage: Error {}

        let pages = ["cover", "first", "second"]
        var pageCount: Int { pages.count }

        func pageData(at index: Int) async throws -> Data {
            guard pages.indices.contains(index) else { throw NoPage() }
            return Data(pages[index].utf8)
        }

        func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { nil }
    }

    @Test func theOriginalTheThumbnailAndThePageToMeasureAreThePageItselfAndPagesCountAsUnfitted() async throws {
        // Through the protocol, as the readers hold it.
        let provider: any PageProvider = OneSize()
        #expect(provider.fittedLongEdge == nil)
        for (index, page) in ["cover", "first", "second"].enumerated() {
            #expect(try await provider.originalPageData(at: index) == Data(page.utf8))
            #expect(try await provider.thumbnailData(at: index) == Data(page.utf8))
            #expect(try await provider.smallPageData(at: index) == Data(page.utf8))
        }
    }

    @Test func aPageThatCannotBeReadFailsInEveryRendition() async throws {
        let provider: any PageProvider = OneSize()
        await #expect(throws: OneSize.NoPage.self) { try await provider.originalPageData(at: 3) }
        await #expect(throws: OneSize.NoPage.self) { try await provider.thumbnailData(at: 3) }
        await #expect(throws: OneSize.NoPage.self) { try await provider.smallPageData(at: 3) }
    }
}
