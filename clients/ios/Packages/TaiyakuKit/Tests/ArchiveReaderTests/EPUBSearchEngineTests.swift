import Foundation
import Testing
import ZIPFoundation
@testable import ArchiveReader

struct EPUBSearchEngineTests {
    @Test func testSearchesMultipleChaptersGroupsByTitleAndSkipsRubyReadings() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("multi-chapter.epub")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        try makeEPUB(
            at: epubURL,
            entries: [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8)),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Ruby &amp; Chapters</dc:title>
                    <dc:identifier id="uid">urn:uuid:search-1</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                    <item id="plate" href="Images/plate.png" media-type="image/png"/>
                    <item id="ch2" href="Text/ch2.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch3" href="Text/ch3.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="plate"/>
                    <itemref idref="ch2"/>
                    <itemref idref="ch3"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/nav.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
                  <body>
                    <nav epub:type="toc">
                      <ol>
                        <li><a href="Text/ch3.xhtml">Tokyo Notes</a></li>
                      </ol>
                    </nav>
                  </body>
                </html>
                """.utf8)),
                ("OEBPS/Images/plate.png", pngBytes),
                ("OEBPS/Text/ch2.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                  <body>
                    <p><ruby>
                      漢<rp>(</rp><rt>かん</rt><rp>)</rp>
                      字<rt>じ</rt>
                    </ruby>のテスト、そしてaaaaのテスト。</p>
                    <p>二度目の漢字。</p>
                  </body>
                </html>
                """.utf8)),
                ("OEBPS/Text/ch3.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                  <body>
                    <p>三度目の<ruby>漢字<rt>かんじ</rt></ruby>とaaaa。</p>
                  </body>
                </html>
                """.utf8)),
            ]
        )

        let archive = try EPUBArchive(fileURL: epubURL)
        let session = EPUBSearchSession(archive: archive)

        // Kanji search skips <rt> furigana, groups by chapter title / "Chapter 2" fallback, and skips image spine item.
        let kanjiResults = try await session.search(query: "漢字")
        #expect(kanjiResults.totalMatchCount == 3)
        #expect(kanjiResults.displayedMatches.count == 3)
        #expect(kanjiResults.allLocators.count == 3)
        #expect(kanjiResults.isTruncated == false)
        #expect(kanjiResults.hitMaxTotalCap == false)
        #expect(kanjiResults.groups.count == 2)

        #expect(kanjiResults.groups[0].id == 1)
        #expect(kanjiResults.groups[0].spineIndex == 1)
        #expect(kanjiResults.groups[0].chapterTitle == "Chapter 2")
        #expect(kanjiResults.groups[0].matches.count == 2)
        #expect(kanjiResults.groups[0].matches[0].id == "1:0")
        #expect(kanjiResults.groups[0].matches[0].occurrenceInChapter == 0)
        #expect(kanjiResults.groups[0].matches[1].id == "1:1")
        #expect(kanjiResults.groups[0].matches[1].occurrenceInChapter == 1)
        #expect(kanjiResults.groups[0].matches[1].chapterTitle == "Chapter 2")

        #expect(kanjiResults.groups[1].id == 2)
        #expect(kanjiResults.groups[1].spineIndex == 2)
        #expect(kanjiResults.groups[1].chapterTitle == "Tokyo Notes")
        #expect(kanjiResults.groups[1].matches.count == 1)
        #expect(kanjiResults.groups[1].matches[0].id == "2:0")
        #expect(kanjiResults.groups[1].matches[0].occurrenceInChapter == 0)

        // Reading inside <rt> must return zero hits.
        let readingResults = try await session.search(query: "かんじ")
        #expect(readingResults.totalMatchCount == 0)
        #expect(readingResults.groups.isEmpty)
        #expect(readingResults.allLocators.isEmpty)

        // Non-overlapping advancement: "aaaa" searching "aa" produces 2 hits per occurrence (4 total, not 6).
        let overlapResults = try await session.search(query: "aa")
        #expect(overlapResults.groups.count == 2)
        #expect(overlapResults.groups[0].matches.count == 2)
        #expect(overlapResults.groups[1].matches.count == 2)
        #expect(overlapResults.totalMatchCount == 4)
    }

    @Test func testSnippetsSliceOriginalTextAcrossLengthChangingFolds() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("folding-snippets.epub")
        let prefixText = String(repeating: "a", count: 40)
        let suffixText = String(repeating: "b", count: 40)

        try makeSingleChapterEPUB(
            at: epubURL,
            bodyHTML: """
            <p>\(prefixText) Die Straße in Berlin \(suffixText)</p>
            <p>彼女はｶﾞﾗｽの靴を履いた</p>
            """
        )

        let archive = try EPUBArchive(fileURL: epubURL)
        let session = EPUBSearchSession(archive: archive)

        let strasseResults = try await session.search(query: "strasse")
        #expect(strasseResults.totalMatchCount == 1)
        let strasseMatch = try #require(strasseResults.displayedMatches.first)
        #expect(strasseMatch.snippetMatch == "Straße")
        #expect(strasseMatch.snippetPrefix.count == 30)
        #expect(strasseMatch.snippetSuffix.count == 30)
        #expect(strasseMatch.hasLeadingEllipsis == true)
        #expect(strasseMatch.hasTrailingEllipsis == true)
        #expect(strasseMatch.snippetPrefix.hasSuffix(" Die "))
        #expect(strasseMatch.snippetSuffix.hasPrefix(" in Berlin "))

        let garasuResults = try await session.search(query: "ガラス")
        #expect(garasuResults.totalMatchCount == 1)
        let garasuMatch = try #require(garasuResults.displayedMatches.first)
        #expect(garasuMatch.snippetMatch == "ｶﾞﾗｽ")
        #expect(garasuMatch.hasLeadingEllipsis == true)
        #expect(garasuMatch.hasTrailingEllipsis == false)
    }

    @Test func testIncrementalCursorHandlesSharedLigatureClustersAndRepeatedNonASCIIMatches() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("ligatures.epub")
        let bodyText = "前置き \u{FB03}\u{FB03}\u{FB03} 𠮷野家の\u{FB00}\u{FB00}後書き の連続のテストの終わり"
        try makeSingleChapterEPUB(
            at: epubURL,
            bodyHTML: "<p>\(bodyText)</p>"
        )

        let archive = try EPUBArchive(fileURL: epubURL)
        let session = EPUBSearchSession(archive: archive)

        // "ﬃﬃﬃ" folds to "ffiffiffi"; searching "if" yields two hits sharing the middle "ﬃ" cluster.
        let ligatureShared = try await session.search(query: "if")
        #expect(ligatureShared.totalMatchCount == 2)
        #expect(ligatureShared.displayedMatches.count == 2)
        let hit0 = ligatureShared.displayedMatches[0]
        let hit1 = ligatureShared.displayedMatches[1]
        #expect(hit0.snippetMatch == "\u{FB03}\u{FB03}")
        #expect(hit1.snippetMatch == "\u{FB03}\u{FB03}")
        #expect(hit0.utf16Length == 2)
        #expect(hit1.utf16Length == 2)
        #expect(hit1.utf16Start == hit0.utf16Start + 1)

        // "ﬃﬃﬃ" and "ﬀﬀ" together produce 5 "ff" hits across adjacent 1-unit ligatures.
        let doubleFResults = try await session.search(query: "ff")
        #expect(doubleFResults.totalMatchCount == 5)
        #expect(doubleFResults.displayedMatches.map(\.snippetMatch) == [
            "\u{FB03}", "\u{FB03}", "\u{FB03}", "\u{FB00}", "\u{FB00}",
        ])
        #expect(doubleFResults.displayedMatches[1].utf16Start == doubleFResults.displayedMatches[0].utf16Start + 1)
        #expect(doubleFResults.displayedMatches[4].utf16Start == doubleFResults.displayedMatches[3].utf16Start + 1)

        // Repeated 1-character CJK search across astral & non-ASCII text on warm cache.
        let noResults = try await session.search(query: "の")
        #expect(noResults.totalMatchCount == 4)
        #expect(noResults.displayedMatches.map(\.snippetMatch) == ["の", "の", "の", "の"])
        let expectedUTF16Length = bodyText.utf16.count
        #expect(noResults.allLocators.allSatisfy {
            $0.utf16Length == 1 && $0.chapterUTF16Length == expectedUTF16Length
        })
    }

    @Test func testDisplayLimitTruncatesSnippetsWhileRetainingFullBookLocators() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("caps.epub")
        try makeEPUB(
            at: epubURL,
            entries: [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8)),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Caps Test</dc:title>
                    <dc:identifier id="uid">urn:uuid:caps-1</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c3" href="c3.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="c1"/>
                    <itemref idref="c2"/>
                    <itemref idref="c3"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/c1.xhtml", Data("<html><body><p>needle one needle two needle three needle four</p></body></html>".utf8)),
                ("OEBPS/c2.xhtml", Data("<html><body><p>needle five needle six needle seven needle eight</p></body></html>".utf8)),
                ("OEBPS/c3.xhtml", Data("<html><body><p>needle nine needle ten needle eleven needle twelve</p></body></html>".utf8)),
            ]
        )

        let archive = try EPUBArchive(fileURL: epubURL)
        let session = EPUBSearchSession(archive: archive)

        let displayCapped = try await session.search(query: "needle", displayLimit: 5, maxTotalMatches: 100)
        #expect(displayCapped.displayedMatches.count == 5)
        #expect(displayCapped.allLocators.count == 12)
        #expect(displayCapped.totalMatchCount == 12)
        #expect(displayCapped.isTruncated == true)
        #expect(displayCapped.hitMaxTotalCap == false)
        #expect(displayCapped.groups.count == 2)
        #expect(displayCapped.groups[0].matches.count == 4)
        #expect(displayCapped.groups[1].matches.count == 1)

        let totalCapped = try await session.search(query: "needle", displayLimit: 5, maxTotalMatches: 8)
        #expect(totalCapped.displayedMatches.count == 5)
        #expect(totalCapped.allLocators.count == 8)
        #expect(totalCapped.totalMatchCount == 8)
        #expect(totalCapped.isTruncated == true)
        #expect(totalCapped.hitMaxTotalCap == true)

        let exactCap = try await session.search(query: "needle", displayLimit: 12, maxTotalMatches: 12)
        #expect(exactCap.allLocators.count == 12)
        #expect(exactCap.hitMaxTotalCap == false)
        #expect(exactCap.isTruncated == false)
    }

    @Test func testSessionCachesExtractedChaptersAndRespectsCancellation() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("cache-cancel.epub")
        try makeEPUB(
            at: epubURL,
            entries: [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8)),
                ("content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Cache Test</dc:title>
                    <dc:identifier id="uid">urn:uuid:cache-1</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>
                    <item id="img" href="cover.png" media-type="image/png"/>
                  </manifest>
                  <spine>
                    <itemref idref="c1"/>
                    <itemref idref="img"/>
                    <itemref idref="c2"/>
                  </spine>
                </package>
                """.utf8)),
                ("c1.xhtml", Data("<html><body><p>Alpha beta gamma</p></body></html>".utf8)),
                ("c2.xhtml", Data("<html><body><p>Delta epsilon zeta</p></body></html>".utf8)),
                ("cover.png", Data([0x89, 0x50, 0x4E, 0x47])),
            ]
        )

        let archive = try EPUBArchive(fileURL: epubURL)
        let session = EPUBSearchSession(archive: archive)

        // Unsearchable query returns empty results without scanning.
        let unsearchable = try await session.search(query: " a ")
        #expect(unsearchable.allLocators.isEmpty)
        #expect(unsearchable.totalMatchCount == 0)
        #expect(await session.cachedChapterCount == 0)

        let first = try await session.search(query: "alpha")
        #expect(first.totalMatchCount == 1)
        #expect(await session.cachedChapterCount == 2)

        let second = try await session.search(query: "delta")
        #expect(second.totalMatchCount == 1)
        #expect(await session.cachedChapterCount == 2)

        let freshSession = EPUBSearchSession(archive: archive)
        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await freshSession.search(query: "alpha")
        }

        await #expect(throws: CancellationError.self) {
            _ = try await cancelledTask.value
        }
        #expect(await freshSession.cachedChapterCount == 0)
    }

    @Test func testSearchSkipsUnreadableCorruptChapterAndReturnsHealthyChapterMatches() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("corrupt-mid-chapter.epub")
        let corruptPayload = Data(
            ("<html><body><p>" + String(repeating: "compressible chapter text ", count: 40) + "</p></body></html>").utf8
        )
        let zipArchive = try Archive(url: epubURL, accessMode: .create)
        let entries: [(String, Data, CompressionMethod)] = [
            ("META-INF/container.xml", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="content.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """.utf8), .none),
            ("content.opf", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>Resilient Search</dc:title>
                <dc:identifier id="uid">urn:uuid:resilient-search</dc:identifier>
              </metadata>
              <manifest>
                <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
                <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>
                <item id="c3" href="c3.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine>
                <itemref idref="c1"/>
                <itemref idref="c2"/>
                <itemref idref="c3"/>
              </spine>
            </package>
            """.utf8), .none),
            ("c1.xhtml", Data("<html><body><p>First lantern shines brightly.</p></body></html>".utf8), .none),
            ("c2.xhtml", corruptPayload, .deflate),
            ("c3.xhtml", Data("<html><body><p>Final lantern glows softly.</p></body></html>".utf8), .none),
        ]
        for (path, data, method) in entries {
            try zipArchive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                compressionMethod: method,
                provider: { position, size in
                    let start = Int(position)
                    return data.subdata(in: start..<(start + size))
                }
            )
        }

        // Corrupt the deflated stream bytes of c2.xhtml (leaving its local file header intact) so
        // EPUBArchive.init indexes all 3 spine chapters while extracting c2.xhtml throws a zlib error.
        var zipBytes = try Data(contentsOf: epubURL)
        let localHeaderSig = Data([0x50, 0x4B, 0x03, 0x04])
        let nameBytes = Data("c2.xhtml".utf8)
        var searchStart = zipBytes.startIndex
        var payloadOffset: Int?
        while let range = zipBytes.range(of: nameBytes, in: searchStart..<zipBytes.endIndex) {
            let candidate = range.lowerBound - 30
            if candidate >= zipBytes.startIndex, zipBytes[candidate..<(candidate + 4)] == localHeaderSig {
                let extraLen = Int(zipBytes[candidate + 28]) | (Int(zipBytes[candidate + 29]) << 8)
                payloadOffset = range.upperBound + extraLen
                break
            }
            searchStart = range.upperBound
        }
        let targetOffset = try #require(payloadOffset)
        for i in 0..<8 {
            zipBytes[targetOffset + i] ^= 0xFF
        }
        try zipBytes.write(to: epubURL, options: .atomic)

        let archive = try EPUBArchive(fileURL: epubURL)
        #expect(archive.spine.count == 3)
        await #expect(throws: Error.self) {
            _ = try await archive.resourceData(forPath: "c2.xhtml")
        }

        let session = EPUBSearchSession(archive: archive)
        let results = try await session.search(query: "lantern")
        #expect(results.totalMatchCount == 2)
        #expect(results.allLocators.map(\.spineIndex) == [0, 2])
        #expect(results.groups.map(\.spineIndex) == [0, 2])
        #expect(await session.cachedChapterCount == 2)
    }

    @Test func testInitialMatchIndexAndSteppedIndexWrapAround() {
        let locators = [
            EPUBSearchLocator(
                spineIndex: 0,
                occurrenceInChapter: 0,
                chapterTitle: "Chapter 1",
                utf16Start: 100,
                utf16Length: 4,
                chapterUTF16Length: 1000
            ),
            EPUBSearchLocator(
                spineIndex: 0,
                occurrenceInChapter: 1,
                chapterTitle: "Chapter 1",
                utf16Start: 500,
                utf16Length: 4,
                chapterUTF16Length: 1000
            ),
            EPUBSearchLocator(
                spineIndex: 2,
                occurrenceInChapter: 0,
                chapterTitle: "Chapter 3",
                utf16Start: 200,
                utf16Length: 4,
                chapterUTF16Length: 1000
            ),
            EPUBSearchLocator(
                spineIndex: 2,
                occurrenceInChapter: 1,
                chapterTitle: "Chapter 3",
                utf16Start: 800,
                utf16Length: 4,
                chapterUTF16Length: 1000
            ),
        ]

        let results = EPUBSearchResults(
            query: "test",
            groups: [],
            displayedMatches: [],
            allLocators: locators,
            totalMatchCount: locators.count,
            hitMaxTotalCap: false
        )

        // Forward: picks first hit at/after (chapter, progress - 0.02)
        #expect(results.initialMatchIndex(nearChapter: 0, chapterProgress: 0.0, backwards: false) == 0)
        #expect(results.initialMatchIndex(nearChapter: 0, chapterProgress: 0.11, backwards: false) == 0)
        #expect(results.initialMatchIndex(nearChapter: 0, chapterProgress: 0.15, backwards: false) == 1)
        #expect(results.initialMatchIndex(nearChapter: 1, chapterProgress: 0.5, backwards: false) == 2)
        // Past final hit wraps to 0
        #expect(results.initialMatchIndex(nearChapter: 2, chapterProgress: 0.90, backwards: false) == 0)
        #expect(results.initialMatchIndex(nearChapter: 5, chapterProgress: 0.0, backwards: false) == 0)

        // Backward: picks last hit at/before (chapter, progress + 0.02)
        #expect(results.initialMatchIndex(nearChapter: 0, chapterProgress: 0.09, backwards: true) == 0)
        #expect(results.initialMatchIndex(nearChapter: 0, chapterProgress: 0.0, backwards: true) == 3)
        #expect(results.initialMatchIndex(nearChapter: 1, chapterProgress: 0.5, backwards: true) == 1)
        #expect(results.initialMatchIndex(nearChapter: 2, chapterProgress: 0.79, backwards: true) == 3)
        #expect(results.initialMatchIndex(nearChapter: 2, chapterProgress: 0.15, backwards: true) == 1)

        // Stepping from nil uses initialMatchIndex
        #expect(results.steppedIndex(from: nil, delta: 1, fallbackChapter: 1, fallbackProgress: 0.0) == 2)
        #expect(results.steppedIndex(from: nil, delta: -1, fallbackChapter: 1, fallbackProgress: 0.0) == 1)

        // Stepping wraps cleanly at both ends and handles extreme delta values without overflow.
        #expect(results.steppedIndex(from: 0, delta: 1, fallbackChapter: 0, fallbackProgress: 0.0) == 1)
        #expect(results.steppedIndex(from: 3, delta: 1, fallbackChapter: 0, fallbackProgress: 0.0) == 0)
        #expect(results.steppedIndex(from: 0, delta: -1, fallbackChapter: 0, fallbackProgress: 0.0) == 3)
        #expect(results.steppedIndex(from: 2, delta: -1, fallbackChapter: 0, fallbackProgress: 0.0) == 1)
        #expect(results.steppedIndex(from: 1, delta: Int.max, fallbackChapter: 0, fallbackProgress: 0.0) == 0)
        #expect(results.steppedIndex(from: 2, delta: Int.min, fallbackChapter: 0, fallbackProgress: 0.0) == 2)

        let threeResults = EPUBSearchResults(
            query: "test",
            groups: [],
            displayedMatches: [],
            allLocators: Array(locators.prefix(3)),
            totalMatchCount: 3,
            hitMaxTotalCap: false
        )
        #expect(threeResults.steppedIndex(from: 2, delta: Int.max, fallbackChapter: 0, fallbackProgress: 0.0) == 0)
        #expect(threeResults.steppedIndex(from: 0, delta: Int.min, fallbackChapter: 0, fallbackProgress: 0.0) == 1)

        // Non-finite progress (falls back to 0.0) and zero-length chapter locators stay safe and deterministic.
        #expect(results.initialMatchIndex(nearChapter: 0, chapterProgress: .nan, backwards: false) == 0)
        #expect(results.initialMatchIndex(nearChapter: 0, chapterProgress: .infinity, backwards: false) == 0)
        #expect(results.initialMatchIndex(nearChapter: 0, chapterProgress: -.infinity, backwards: true) == 3)

        let zeroLengthLocator = EPUBSearchLocator(
            spineIndex: 0,
            occurrenceInChapter: 0,
            chapterTitle: "Ch 1",
            utf16Start: 0,
            utf16Length: 0,
            chapterUTF16Length: 0
        )
        let zeroLengthResults = EPUBSearchResults(
            query: "test",
            groups: [],
            displayedMatches: [],
            allLocators: [zeroLengthLocator],
            totalMatchCount: 1,
            hitMaxTotalCap: false
        )
        #expect(zeroLengthResults.initialMatchIndex(nearChapter: 0, chapterProgress: 0.0, backwards: false) == 0)
        #expect(zeroLengthResults.initialMatchIndex(nearChapter: 0, chapterProgress: 0.5, backwards: true) == 0)

        // Empty results return nil
        let empty = EPUBSearchResults(
            query: "test",
            groups: [],
            displayedMatches: [],
            allLocators: [],
            totalMatchCount: 0,
            hitMaxTotalCap: false
        )
        #expect(empty.initialMatchIndex(nearChapter: 0, chapterProgress: 0.0, backwards: false) == nil)
        #expect(empty.steppedIndex(from: nil, delta: 1, fallbackChapter: 0, fallbackProgress: 0.0) == nil)
    }

    // MARK: - Helpers

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-epub-search-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSingleChapterEPUB(at url: URL, bodyHTML: String) throws {
        try makeEPUB(
            at: url,
            entries: [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8)),
                ("content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Single Chapter</dc:title>
                    <dc:identifier id="uid">urn:uuid:single-1</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="c1"/>
                  </spine>
                </package>
                """.utf8)),
                ("c1.xhtml", Data("<html><body>\(bodyHTML)</body></html>".utf8)),
            ]
        )
    }

    private func makeEPUB(at url: URL, entries: [(String, Data)]) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                provider: { position, size in
                    let start = Int(position)
                    return data.subdata(in: start..<(start + size))
                }
            )
        }
    }
}
