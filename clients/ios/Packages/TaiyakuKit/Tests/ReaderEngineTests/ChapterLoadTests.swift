import Foundation
import Testing
@testable import ReaderEngine

struct ChapterLoadTests {
    @Test("A load is known by its address", arguments: [
        "taiyaku-epub://abc/OEBPS/ch1.xhtml",
        "taiyaku-epub://abc/OEBPS/cover.svg?taiyaku_spine=1",
        "taiyaku-epub://abc/OEBPS/%E7%AC%AC1%E7%AB%A0%20%26.xhtml",
    ])
    func numberInTheAddress(chapter: String) throws {
        let chapter = try #require(URL(string: chapter))
        #expect(ChapterLoad.number(in: chapter.absoluteString) == nil)
        for load: UInt64 in [1, 2, .max] {
            let address = ChapterLoad.address(of: chapter, load: load)
            #expect(ChapterLoad.number(in: address.absoluteString) == load)
            #expect(address.path == chapter.path)
            #expect(address.absoluteString.hasPrefix(chapter.absoluteString))
        }
    }

    @Test("What is not an address has no load", arguments: [nil, "", "undefined", "taiyaku-epub://abc/c.xhtml?taiyaku_load=x"])
    func notAnAddress(address: String?) {
        #expect(ChapterLoad.number(in: address) == nil)
    }

    @Test("Ready counts once, and only for the load the reader waits for")
    func ready() {
        var readiness = ChapterReadiness()
        func takes(_ load: UInt64?, currentLoad: UInt64) -> Bool { readiness.takes(load, currentLoad: currentLoad) }
        #expect(!takes(nil, currentLoad: 1))
        #expect(!takes(1, currentLoad: 2), "Sent by the chapter that load 2 replaces")
        #expect(takes(2, currentLoad: 2))
        #expect(!takes(2, currentLoad: 2), "Sent after the reader has gone on without it")
        #expect(!takes(2, currentLoad: 3))
        #expect(takes(3, currentLoad: 3))
    }
}
