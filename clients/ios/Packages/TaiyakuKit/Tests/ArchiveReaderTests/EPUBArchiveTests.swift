import Foundation
import Testing
import ZIPFoundation
@testable import ArchiveReader

private struct BookJapaneseDetectionContract: Decodable {
    struct LanguageTagVector: Decodable {
        let tag: String?
        let expected: Bool?
    }

    struct TextSampleVector: Decodable {
        let name: String
        let sample: String
        let expected: Bool
    }

    let languageTags: [LanguageTagVector]
    let textSamples: [TextSampleVector]
}

func loadArchiveContract<T: Decodable>(
    _ name: String,
    as type: T.Type,
    filePath: StaticString = #filePath
) throws -> T {
    var cursor = URL(fileURLWithPath: "\(filePath)").deletingLastPathComponent()
    var foundURL: URL?
    for _ in 0..<12 {
        let candidate = cursor.appendingPathComponent("docs/contracts/\(name).json")
        if FileManager.default.fileExists(atPath: candidate.path) {
            foundURL = candidate
            break
        }
        let parent = cursor.deletingLastPathComponent()
        if parent.path == cursor.path {
            break
        }
        cursor = parent
    }
    let contractURL = try #require(
        foundURL,
        "Missing cross-client contract file docs/contracts/\(name).json"
    )
    let data = try Data(contentsOf: contractURL)
    return try JSONDecoder().decode(T.self, from: data)
}

struct EPUBArchiveTests {
    @Test func testParsesEPUB3MetadataSpineNavTOCCoverAndResources() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("sample-epub3.epub")
        let coverBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let ch1HTML = "<html><head><title>Ch 1</title></head><body><p>\(String(repeating: "a", count: 100))</p></body></html>"
        let ch2HTML = "<html><head><title>Ch 2</title></head><body><p>\(String(repeating: "b", count: 300))</p></body></html>"

        try makeEPUB(
            at: epubURL,
            entries: [
                ("mimetype", Data("application/epub+zip".utf8)),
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
                    <dc:title>Botchan</dc:title>
                    <dc:creator>Natsume Soseki</dc:creator>
                    <dc:language>ja</dc:language>
                    <dc:identifier id="uid">urn:uuid:1234</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                    <item id="cover-img" href="Images/cover.png" media-type="image/png" properties="cover-image"/>
                    <item id="css" href="Styles/main.css" media-type="text/css"/>
                    <item id="ch1" href="Text/chapter%201.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch2" href="Text/chapter2.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine page-progression-direction="rtl">
                    <itemref idref="ch1"/>
                    <itemref idref="ch2"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/nav.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
                  <body>
                    <nav epub:type="toc">
                      <ol>
                        <li>
                          <a href="Text/chapter%201.xhtml">Chapter One</a>
                          <ol>
                            <li><a href="Text/chapter%201.xhtml#sec-1">Section 1.1</a></li>
                          </ol>
                        </li>
                        <li><a href="Text/chapter2.xhtml#top">Chapter Two</a></li>
                      </ol>
                    </nav>
                  </body>
                </html>
                """.utf8)),
                ("OEBPS/Images/cover.png", coverBytes),
                ("OEBPS/Styles/main.css", Data("body { margin: 0; }".utf8)),
                ("OEBPS/Text/chapter 1.xhtml", Data(ch1HTML.utf8)),
                ("OEBPS/Text/chapter2.xhtml", Data(ch2HTML.utf8)),
            ]
        )

        #expect(EPUBArchive.isEPUBArchive(at: epubURL) == true)

        let epub = try EPUBArchive(fileURL: epubURL)
        #expect(epub.metadata.title == "Botchan")
        #expect(epub.metadata.authors == ["Natsume Soseki"])
        #expect(epub.metadata.language == "ja")
        #expect(epub.metadata.pageProgressionDirection == .rtl)
        #expect(epub.metadataJapaneseHint == true)
        #expect(await epub.detectIsJapanese() == true)

        #expect(epub.spine.count == 2)
        #expect(epub.spine[0].path == "OEBPS/Text/chapter 1.xhtml")
        #expect(epub.spine[1].path == "OEBPS/Text/chapter2.xhtml")

        #expect(epub.tableOfContents.count == 3)
        #expect(epub.tableOfContents[0].title == "Chapter One")
        #expect(epub.tableOfContents[0].spineIndex == 0)
        #expect(epub.tableOfContents[0].level == 0)
        #expect(epub.tableOfContents[1].title == "Section 1.1")
        #expect(epub.tableOfContents[1].fragment == "sec-1")
        #expect(epub.tableOfContents[1].spineIndex == 0)
        #expect(epub.tableOfContents[1].level == 1)
        #expect(epub.tableOfContents[2].title == "Chapter Two")
        #expect(epub.tableOfContents[2].spineIndex == 1)
        #expect(epub.tableOfContents[2].fragment == "top")

        let extractedCover = try await epub.coverImageData()
        #expect(extractedCover == coverBytes)

        let extractedCh1 = try await epub.resourceData(forPath: "OEBPS/Text/chapter 1.xhtml")
        #expect(String(data: extractedCh1, encoding: .utf8) == ch1HTML)

        // Relative path resolution from chapter inside OEBPS/Text/
        let resolvedCSS = epub.resolveRelativePath("../Styles/main.css", relativeTo: "OEBPS/Text/chapter2.xhtml")
        #expect(resolvedCSS.path == "OEBPS/Styles/main.css")
        #expect(resolvedCSS.fragment == nil)

        let resolvedNote = epub.resolveRelativePath("chapter%201.xhtml#fn-3", relativeTo: "OEBPS/Text/chapter2.xhtml")
        #expect(resolvedNote.path == "OEBPS/Text/chapter 1.xhtml")
        #expect(resolvedNote.fragment == "fn-3")
        #expect(epub.spineIndex(forPath: resolvedNote.path) == 0)

        // Book progress weighting reflects relative chapter sizes.
        let midCh1 = epub.bookProgress(chapterIndex: 0, chapterProgress: 0.5)
        let startCh2 = epub.bookProgress(chapterIndex: 1, chapterProgress: 0.0)
        #expect(midCh1 > 0.0 && midCh1 < startCh2)
        #expect(startCh2 > 0.1 && startCh2 < 0.5)

        let roundTripped = epub.location(forBookProgress: startCh2 + 0.25)
        #expect(roundTripped.chapterIndex == 1)
        #expect(roundTripped.chapterProgress > 0.0 && roundTripped.chapterProgress < 1.0)
    }

    @Test func testParsesEPUB2NCXAndMetaCover() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("sample-epub2.epub")
        let coverBytes = Data([0xFF, 0xD8, 0xFF, 0xE0])

        try makeEPUB(
            at: epubURL,
            entries: [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8)),
                ("content.opf", Data("""
                <?xml version="1.0"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Kokoro</dc:title>
                    <dc:creator>Natsume Soseki</dc:creator>
                    <meta name="cover" content="img-cover"/>
                  </metadata>
                  <manifest>
                    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                    <item id="img-cover" href="cover.jpg" media-type="image/jpeg"/>
                    <item id="p1" href="part1.html" media-type="application/xhtml+xml"/>
                    <item id="p2" href="part2.html" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine toc="ncx">
                    <itemref idref="p1"/>
                    <itemref idref="p2"/>
                  </spine>
                </package>
                """.utf8)),
                ("toc.ncx", Data("""
                <?xml version="1.0"?>
                <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
                  <navMap>
                    <navPoint id="np-1" playOrder="1">
                      <navLabel><text>Part I: Sensei and I</text></navLabel>
                      <content src="part1.html"/>
                    </navPoint>
                    <navPoint id="np-2" playOrder="2">
                      <navLabel><text>Part II: My Parents and I</text></navLabel>
                      <content src="part2.html#start"/>
                    </navPoint>
                  </navMap>
                </ncx>
                """.utf8)),
                ("cover.jpg", coverBytes),
                ("part1.html", Data("<html><body>Part 1</body></html>".utf8)),
                ("part2.html", Data("<html><body>Part 2</body></html>".utf8)),
            ]
        )

        let epub = try EPUBArchive(fileURL: epubURL)
        #expect(epub.metadata.title == "Kokoro")
        #expect(epub.metadata.pageProgressionDirection == .default)
        #expect(epub.tableOfContents.count == 2)
        #expect(epub.tableOfContents[0].title == "Part I: Sensei and I")
        #expect(epub.tableOfContents[1].title == "Part II: My Parents and I")
        #expect(epub.tableOfContents[1].fragment == "start")
        #expect(epub.chapterTitle(forSpineIndex: 1) == "Part II: My Parents and I")
        #expect(try await epub.coverImageData() == coverBytes)
        #expect(EPUBArchive.mimeType(forPath: "part1.html") == "text/html")
        #expect(EPUBArchive.mimeType(forPath: "ch1.xhtml") == "application/xhtml+xml")
        #expect(EPUBArchive.mimeType(forPath: "font.woff2") == "font/woff2")
    }

    @Test func testResolvesNonASCIIEntryNamesWithoutTheUTF8Flag() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("unflagged.epub")
        try makeEPUB(
            at: epubURL,
            entries: [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles><rootfile full-path="OPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
                </container>
                """.utf8)),
                ("OPS/content.opf", Data("""
                <?xml version="1.0"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>T</dc:title></metadata>
                  <manifest>
                    <item id="t" href="title.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c1" href="第1章.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine><itemref idref="t"/><itemref idref="c1"/></spine>
                </package>
                """.utf8)),
                ("OPS/title.xhtml", Data("<html><body>Title</body></html>".utf8)),
                ("OPS/第1章.xhtml", Data("<html><body>Chapter</body></html>".utf8)),
            ]
        )
        try clearUTF8Flags(at: epubURL)

        let epub = try EPUBArchive(fileURL: epubURL)
        #expect(epub.spine.count == 2)
        let data = try await epub.resourceData(forPath: "OPS/第1章.xhtml")
        #expect(String(decoding: data, as: UTF8.self).contains("Chapter"))
    }

    @Test func testResolvesAChapterNamedByTheUnicodePathField() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let legacy: [UInt8] = "OPS/".utf8 + [0x91, 0xE6, 0x31, 0x8F, 0xCD] + ".xhtml".utf8
        let epubURL = tempDir.appendingPathComponent("unicode-path.epub")
        try RawZIP(items: [
            .init("META-INF/container.xml".utf8, data: """
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles><rootfile full-path="OPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
            </container>
            """),
            .init("OPS/content.opf".utf8, data: """
            <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
              <manifest><item id="c1" href="第1章.xhtml" media-type="application/xhtml+xml"/></manifest>
              <spine><itemref idref="c1"/></spine>
            </package>
            """),
            .init(
                legacy,
                data: "<html><body>Chapter</body></html>",
                extra: RawZIP.unicodePath("OPS/第1章.xhtml".utf8, for: legacy)
            ),
        ]).write(to: epubURL)

        let epub = try EPUBArchive(fileURL: epubURL)
        #expect(epub.spine.map(\.path) == ["OPS/第1章.xhtml"])
        let data = try await epub.resourceData(forPath: "OPS/第1章.xhtml")
        #expect(String(decoding: data, as: UTF8.self).contains("Chapter"))
    }

    /// Clears general-purpose bit 11 in every local and central header, as `zip` and `ditto`
    /// write UTF-8 names without it.
    private func clearUTF8Flags(at url: URL) throws {
        var bytes = [UInt8](try Data(contentsOf: url))
        var i = 0
        while i + 10 < bytes.count {
            let local = bytes[i] == 0x50 && bytes[i + 1] == 0x4B && bytes[i + 2] == 0x03 && bytes[i + 3] == 0x04
            let central = bytes[i] == 0x50 && bytes[i + 1] == 0x4B && bytes[i + 2] == 0x01 && bytes[i + 3] == 0x02
            if local || central {
                bytes[i + (local ? 7 : 9)] &= ~0x08
            }
            i += 1
        }
        try Data(bytes).write(to: url)
    }

    @Test func testRejectsNonEPUBZipArchive() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cbzURL = tempDir.appendingPathComponent("comic.cbz")
        try makeEPUB(at: cbzURL, entries: [("001.jpg", Data("jpeg".utf8))])

        #expect(EPUBArchive.isEPUBArchive(at: cbzURL) == false)
        #expect(throws: Error.self) {
            _ = try EPUBArchive(fileURL: cbzURL)
        }
    }

    @Test func testHandlesDuplicateManifestIDsWithoutCrashing() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("duplicate-ids.epub")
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
                    <dc:title>Duplicate IDs</dc:title>
                    <dc:identifier id="uid">urn:uuid:dup-1</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="Text/first.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch1" href="Text/second.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch2" href="Text/third.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                    <itemref idref="ch2"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/Text/first.xhtml", Data("<html><body><p>First</p></body></html>".utf8)),
                ("OEBPS/Text/second.xhtml", Data("<html><body><p>Second</p></body></html>".utf8)),
                ("OEBPS/Text/third.xhtml", Data("<html><body><p>Third</p></body></html>".utf8)),
            ]
        )

        let epub = try EPUBArchive(fileURL: epubURL)
        #expect(epub.spine.count == 2)
        #expect(epub.spine[0].path == "OEBPS/Text/first.xhtml")
        #expect(epub.spine[1].path == "OEBPS/Text/third.xhtml")
    }

    @Test func testBookProgressAndLocationClampNonFiniteInputs() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("nan-guard.epub")
        try makeEPUB(
            at: epubURL,
            entries: [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles>
                </container>
                """.utf8)),
                ("content.opf", Data("""
                <?xml version="1.0"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>NaN Guard</dc:title></metadata>
                  <manifest>
                    <item id="p1" href="p1.xhtml" media-type="application/xhtml+xml"/>
                    <item id="p2" href="p2.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine><itemref idref="p1"/><itemref idref="p2"/></spine>
                </package>
                """.utf8)),
                ("p1.xhtml", Data("<html><body><p>One</p></body></html>".utf8)),
                ("p2.xhtml", Data("<html><body><p>Two</p></body></html>".utf8)),
            ]
        )

        let epub = try EPUBArchive(fileURL: epubURL)
        for bad in [Double.nan, .infinity, -.infinity] {
            let bp = epub.bookProgress(chapterIndex: 0, chapterProgress: bad)
            #expect(bp.isFinite)
            #expect(bp == 0.0)

            let loc = epub.location(forBookProgress: bad)
            #expect(loc.chapterIndex == 0)
            #expect(loc.chapterProgress.isFinite)
            #expect(loc.chapterProgress == 0.0)
        }
    }

    @Test func testJapaneseMetadataHintAndTextHeuristic() {
        #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "ja") == true)
        #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "JA-JP") == true)
        #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "jpn_JP") == true)
        #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "en-US") == false)
        #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "jav") == false)
        #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "jam") == false)
        #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "zh-Hans") == false)
        #expect(EPUBJapaneseDetector.metadataHint(forLanguage: nil) == nil)
        #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "  ") == nil)
        #expect(EPUBJapaneseDetector.metadataHint(forLanguage: "und") == nil)

        #expect(EPUBJapaneseDetector.isJapaneseText("吾輩は猫である。名前はまだ無い。") == true)
        #expect(EPUBJapaneseDetector.isJapaneseText("日本語カタカナテスト") == true)
        // Pure-kanji Chinese has zero kana -> false.
        #expect(EPUBJapaneseDetector.isJapaneseText("天地玄黃宇宙洪荒日月盈昃辰宿列張") == false)
        #expect(EPUBJapaneseDetector.isJapaneseText("Hello world, this is English text.") == false)
        #expect(EPUBJapaneseDetector.isJapaneseText("・・・") == false)
        #expect(EPUBJapaneseDetector.isJapaneseText("") == false)
    }

    @Test func testDetectIsJapaneseFromMetadataAndSampledSpine() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coverBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        // 1. Metadata "ja" (Botchan) fast-paths to true.
        let botchanURL = tempDir.appendingPathComponent("botchan.epub")
        try makeEPUB(
            at: botchanURL,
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
                    <dc:title>Botchan</dc:title>
                    <dc:language>ja</dc:language>
                    <dc:identifier id="uid">urn:uuid:botchan</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/ch1.xhtml", Data("<html><body><p>English fallback body</p></body></html>".utf8)),
            ]
        )
        let botchan = try EPUBArchive(fileURL: botchanURL)
        #expect(botchan.metadataJapaneseHint == true)
        #expect(await botchan.detectIsJapanese() == true)

        // 2. Metadata "und" with image cover at spine 0 and Japanese XHTML at spine 1.
        let undJapaneseURL = tempDir.appendingPathComponent("und-ja.epub")
        try makeEPUB(
            at: undJapaneseURL,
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
                    <dc:title>Undetermined Japanese</dc:title>
                    <dc:language>und</dc:language>
                    <dc:identifier id="uid">urn:uuid:und-ja</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="cover" href="cover.png" media-type="image/png"/>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="cover"/>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("cover.png", coverBytes),
                ("ch1.xhtml", Data("<html><body><p>親譲りの無鉄砲で小供の時から損ばかりしている。</p></body></html>".utf8)),
            ]
        )
        let undJapanese = try EPUBArchive(fileURL: undJapaneseURL)
        #expect(undJapanese.metadataJapaneseHint == nil)
        #expect(await undJapanese.detectIsJapanese() == true)

        // 3. Metadata "und" with image cover at spine 0 and pure-kanji Chinese XHTML at spine 1.
        let undChineseURL = tempDir.appendingPathComponent("und-zh.epub")
        try makeEPUB(
            at: undChineseURL,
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
                    <dc:title>Undetermined Chinese</dc:title>
                    <dc:language>und</dc:language>
                    <dc:identifier id="uid">urn:uuid:und-zh</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="cover" href="cover.png" media-type="image/png"/>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="cover"/>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("cover.png", coverBytes),
                ("ch1.xhtml", Data("<html><body><p>天地玄黃宇宙洪荒日月盈昃辰宿列張寒來暑往秋收冬藏</p></body></html>".utf8)),
            ]
        )
        let undChinese = try EPUBArchive(fileURL: undChineseURL)
        #expect(undChinese.metadataJapaneseHint == nil)
        #expect(await undChinese.detectIsJapanese() == false)
    }

    @Test func testDetectIsJapaneseRespectsLinearAndSamplingLimits() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Non-linear Japanese frontmatter + 5 English linear chapters + 6th Japanese chapter -> false
        // because non-linear is skipped and sampling stops after 5 searchable linear items.
        let fiveItemLimitURL = tempDir.appendingPathComponent("limit-5.epub")
        try makeEPUB(
            at: fiveItemLimitURL,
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
                    <dc:title>Sampling Cap</dc:title>
                    <dc:identifier id="uid">urn:uuid:cap-5</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="nl" href="nl.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c3" href="c3.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c4" href="c4.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c5" href="c5.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c6" href="c6.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="nl" linear="no"/>
                    <itemref idref="c1"/>
                    <itemref idref="c2"/>
                    <itemref idref="c3"/>
                    <itemref idref="c4"/>
                    <itemref idref="c5"/>
                    <itemref idref="c6"/>
                  </spine>
                </package>
                """.utf8)),
                ("nl.xhtml", Data("<html><body><p>日本語の非線形ページです。</p></body></html>".utf8)),
                ("c1.xhtml", Data("<html><body><p>English chapter one.</p></body></html>".utf8)),
                ("c2.xhtml", Data("<html><body><p>English chapter two.</p></body></html>".utf8)),
                ("c3.xhtml", Data("<html><body><p>English chapter three.</p></body></html>".utf8)),
                ("c4.xhtml", Data("<html><body><p>English chapter four.</p></body></html>".utf8)),
                ("c5.xhtml", Data("<html><body><p>English chapter five.</p></body></html>".utf8)),
                ("c6.xhtml", Data("<html><body><p>\(String(repeating: "あいうえお", count: 200))</p></body></html>".utf8)),
            ]
        )
        let limited = try EPUBArchive(fileURL: fiveItemLimitURL)
        #expect(limited.metadataJapaneseHint == nil)
        #expect(await limited.detectIsJapanese() == false)

        // 4,000-letter budget in chapter 1 stops sampling before Japanese chapter 2.
        let letterBudgetURL = tempDir.appendingPathComponent("limit-letters.epub")
        try makeEPUB(
            at: letterBudgetURL,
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
                    <dc:title>Letter Budget</dc:title>
                    <dc:identifier id="uid">urn:uuid:cap-letters</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="c1"/>
                    <itemref idref="c2"/>
                  </spine>
                </package>
                """.utf8)),
                ("c1.xhtml", Data("<html><body><p>\(String(repeating: "a", count: 4_000))</p></body></html>".utf8)),
                ("c2.xhtml", Data("<html><body><p>\(String(repeating: "あいうえお", count: 1_000))</p></body></html>".utf8)),
            ]
        )
        let budgetLimited = try EPUBArchive(fileURL: letterBudgetURL)
        #expect(await budgetLimited.detectIsJapanese() == false)
    }

    @Test func testDetectIsJapaneseSkipsIllustrationFrontmatterUpToInspectionCap() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func makeIllustrationBook(
            name: String,
            illustrationCount: Int
        ) throws -> EPUBArchive {
            let url = tempDir.appendingPathComponent(name)
            var manifestItems = [String]()
            var spineItems = [String]()
            var entries: [(String, Data)] = [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8)),
            ]

            for i in 1...illustrationCount {
                let id = "illus\(i)"
                let href = "illus\(i).xhtml"
                manifestItems.append(#"<item id="\#(id)" href="\#(href)" media-type="application/xhtml+xml"/>"#)
                spineItems.append(#"<itemref idref="\#(id)"/>"#)
                let body = i.isMultiple(of: 2)
                    ? #"<html><body><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><image href="p.jpg" width="100" height="100"/></svg></body></html>"#
                    : #"<html><body><div class="cover"><img src="p.jpg" alt=""/></div></body></html>"#
                entries.append((href, Data(body.utf8)))
            }

            manifestItems.append(#"<item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>"#)
            spineItems.append(#"<itemref idref="ch1"/>"#)
            entries.append(("ch1.xhtml", Data("<html><body><p>親譲りの無鉄砲で小供の時から損ばかりしている。</p></body></html>".utf8)))

            let opf = """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>Illustration Frontmatter</dc:title>
                <dc:language>und</dc:language>
                <dc:identifier id="uid">urn:uuid:\(name)</dc:identifier>
              </metadata>
              <manifest>
                \(manifestItems.joined(separator: "\n    "))
              </manifest>
              <spine>
                \(spineItems.joined(separator: "\n    "))
              </spine>
            </package>
            """
            entries.append(("content.opf", Data(opf.utf8)))

            try makeEPUB(at: url, entries: entries)
            return try EPUBArchive(fileURL: url)
        }

        // 6 illustration-only XHTML frontmatter items should not exhaust the 5-item text sampling cap.
        let sixIllustrations = try makeIllustrationBook(name: "illus-6.epub", illustrationCount: 6)
        #expect(sixIllustrations.metadataJapaneseHint == nil)
        #expect(await sixIllustrations.detectIsJapanese() == true)

        // 20 illustration-only XHTML items hit the bounded inspection safety cap before reaching spine item 21.
        let twentyIllustrations = try makeIllustrationBook(name: "illus-20.epub", illustrationCount: 20)
        #expect(twentyIllustrations.metadataJapaneseHint == nil)
        #expect(await twentyIllustrations.detectIsJapanese() == false)
    }

    @Test func testVerticalWritingMetadataHintAndCSSRuleDetection() {
        #expect(EPUBJapaneseDetector.metadataVerticalHint(pageProgression: .rtl, primaryWritingMode: nil) == true)
        #expect(EPUBJapaneseDetector.metadataVerticalHint(pageProgression: .ltr, primaryWritingMode: "vertical-rl") == false)
        #expect(EPUBJapaneseDetector.metadataVerticalHint(pageProgression: .default, primaryWritingMode: "vertical-rl") == true)
        #expect(EPUBJapaneseDetector.metadataVerticalHint(pageProgression: .default, primaryWritingMode: "horizontal-tb") == false)
        #expect(EPUBJapaneseDetector.metadataVerticalHint(pageProgression: .default, primaryWritingMode: nil) == nil)

        // Direct html/body CSS declarations (standard, -epub-, -webkit-)
        #expect(EPUBJapaneseDetector.declaresVerticalWriting(cssTexts: ["html { writing-mode: vertical-rl; }"], htmlSamples: []) == true)
        #expect(EPUBJapaneseDetector.declaresVerticalWriting(cssTexts: ["body { -epub-writing-mode: vertical-rl; }"], htmlSamples: []) == true)
        #expect(EPUBJapaneseDetector.declaresVerticalWriting(cssTexts: [":root { -webkit-writing-mode: vertical-rl; }"], htmlSamples: []) == true)

        // EBPAJ-style shared template stylesheet with both .vrtl and .hltr classes
        let sharedTemplateCSS = """
        .vrtl { -epub-writing-mode: vertical-rl; writing-mode: vertical-rl; }
        .hltr { -epub-writing-mode: horizontal-tb; writing-mode: horizontal-tb; }
        """
        #expect(
            EPUBJapaneseDetector.declaresVerticalWriting(
                cssTexts: [sharedTemplateCSS],
                htmlSamples: ["<html class=\"vrtl\"><body><p>縦書き</p></body></html>"]
            ) == true
        )
        #expect(
            EPUBJapaneseDetector.declaresVerticalWriting(
                cssTexts: [sharedTemplateCSS],
                htmlSamples: ["<html class=\"hltr\"><body><p>横書き</p></body></html>"]
            ) == false
        )

        // Commented-out CSS and non-root component classes must not trigger vertical mode
        #expect(
            EPUBJapaneseDetector.declaresVerticalWriting(
                cssTexts: ["/* html { writing-mode: vertical-rl; } */\n.side-note { writing-mode: vertical-rl; }"],
                htmlSamples: ["<html><body><p>横書き</p></body></html>"]
            ) == false
        )

        // Inline style on <html> or <body> and inline <style> tag
        #expect(
            EPUBJapaneseDetector.declaresVerticalWriting(
                cssTexts: [],
                htmlSamples: ["<html><body style=\"-webkit-writing-mode: vertical-rl;\"><p>縦書き</p></body></html>"]
            ) == true
        )
        #expect(
            EPUBJapaneseDetector.declaresVerticalWriting(
                cssTexts: [],
                htmlSamples: ["<html><head><style>body { writing-mode: vertical-rl; }</style></head><body><p>縦書き</p></body></html>"]
            ) == true
        )
    }

    @Test func testDetectPrefersVerticalWritingAcrossOPFMetaCSSAndExplicitLTR() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func makeStyledBook(
            name: String,
            spineAttr: String = "",
            extraMeta: String = "",
            css: String? = nil,
            htmlTag: String = "<html>"
        ) throws -> EPUBArchive {
            let url = tempDir.appendingPathComponent(name)
            let cssManifest = css != nil ? #"<item id="css" href="Styles/style.css" media-type="text/css"/>"# : ""
            let spineOpen = spineAttr.isEmpty ? "<spine>" : "<spine \(spineAttr)>"
            let opf = """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>\(name)</dc:title>
                <dc:language>ja</dc:language>
                <dc:identifier id="uid">urn:uuid:\(name)</dc:identifier>
                \(extraMeta)
              </metadata>
              <manifest>
                \(cssManifest)
                <item id="ch1" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              \(spineOpen)
                <itemref idref="ch1"/>
              </spine>
            </package>
            """
            var entries: [(String, Data)] = [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8)),
                ("OEBPS/content.opf", Data(opf.utf8)),
                ("OEBPS/Text/ch1.xhtml", Data("\(htmlTag)<body><p>吾輩は猫である。</p></body></html>".utf8)),
            ]
            if let css {
                entries.append(("OEBPS/Styles/style.css", Data(css.utf8)))
            }
            try makeEPUB(at: url, entries: entries)
            return try EPUBArchive(fileURL: url)
        }

        // 1. EPUB 2 / Kindle <meta name="primary-writing-mode" content="vertical-rl"/> without spine rtl
        let metaAttrBook = try makeStyledBook(
            name: "meta-attr.epub",
            extraMeta: #"<meta name="primary-writing-mode" content="vertical-rl"/>"#
        )
        #expect(metaAttrBook.metadata.primaryWritingMode == "vertical-rl")
        #expect(metaAttrBook.metadataVerticalHint == true)
        #expect(await metaAttrBook.detectPrefersVerticalWriting() == true)

        // 2. EPUB 3 <meta property="primary-writing-mode">vertical-rl</meta>
        let metaPropBook = try makeStyledBook(
            name: "meta-prop.epub",
            extraMeta: #"<meta property="primary-writing-mode">vertical-rl</meta>"#
        )
        #expect(metaPropBook.metadataVerticalHint == true)
        #expect(await metaPropBook.detectPrefersVerticalWriting() == true)

        // 3. CSS-only vertical-rl with omitted page-progression-direction
        let cssOnlyBook = try makeStyledBook(
            name: "css-only.epub",
            css: "html { -epub-writing-mode: vertical-rl; writing-mode: vertical-rl; }"
        )
        #expect(cssOnlyBook.metadataVerticalHint == nil)
        #expect(await cssOnlyBook.detectPrefersVerticalWriting() == true)

        // 4. Shared EBPAJ template CSS with <html class="hltr"> stays horizontal
        let sharedHorizontalBook = try makeStyledBook(
            name: "shared-hltr.epub",
            css: ".vrtl { writing-mode: vertical-rl; } .hltr { writing-mode: horizontal-tb; }",
            htmlTag: #"<html class="hltr">"#
        )
        #expect(sharedHorizontalBook.metadataVerticalHint == nil)
        #expect(await sharedHorizontalBook.detectPrefersVerticalWriting() == false)

        // 5. Explicit page-progression-direction="ltr" overrides vertical CSS
        let explicitLTRBook = try makeStyledBook(
            name: "explicit-ltr.epub",
            spineAttr: #"page-progression-direction="ltr""#,
            css: "html { writing-mode: vertical-rl; }"
        )
        #expect(explicitLTRBook.metadataVerticalHint == false)
        #expect(await explicitLTRBook.detectPrefersVerticalWriting() == false)

        // 6. <meta refines="#cover" property="rendition:writing-mode"> must not hijack package primaryWritingMode
        let refinedMetaBook = try makeStyledBook(
            name: "refined-meta.epub",
            extraMeta: """
            <meta refines="#cover" property="rendition:writing-mode">horizontal-tb</meta>
            <meta property="primary-writing-mode">vertical-rl</meta>
            """
        )
        #expect(refinedMetaBook.metadata.primaryWritingMode == "vertical-rl")
        #expect(refinedMetaBook.metadataVerticalHint == true)

        // 7. Linked stylesheet & @import take precedence over unlinked manifest CSS
        let linkedURL = tempDir.appendingPathComponent("linked-vs-unlinked.epub")
        try makeEPUB(
            at: linkedURL,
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
                    <dc:title>Linked CSS</dc:title>
                    <dc:language>ja</dc:language>
                    <dc:identifier id="uid">urn:uuid:linked</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="css-v" href="Styles/unused-vertical.css" media-type="text/css"/>
                    <item id="css-h" href="Styles/horizontal.css" media-type="text/css; charset=utf-8"/>
                    <item id="ch1" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/Styles/unused-vertical.css", Data("html { writing-mode: vertical-rl; }".utf8)),
                ("OEBPS/Styles/horizontal.css", Data("html { writing-mode: horizontal-tb; }".utf8)),
                ("OEBPS/Text/ch1.xhtml", Data("""
                <html><head><link rel="stylesheet" href="../Styles/horizontal.css"/></head><body><p>横書きの本文です。</p></body></html>
                """.utf8)),
            ]
        )
        let linkedHorizontalBook = try EPUBArchive(fileURL: linkedURL)
        #expect(await linkedHorizontalBook.detectPrefersVerticalWriting() == false)

        // 8. @import from linked stylesheet resolves vertical-rl (even with BOM)
        let importedURL = tempDir.appendingPathComponent("imported-vertical.epub")
        try makeEPUB(
            at: importedURL,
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
                    <dc:title>Imported Vertical</dc:title>
                    <dc:language>ja</dc:language>
                    <dc:identifier id="uid">urn:uuid:imported</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="css-main" href="Styles/main.css" media-type="text/css"/>
                    <item id="ch1" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/Styles/main.css", Data("\u{FEFF}@import url(\"vertical.css\");".utf8)),
                ("OEBPS/Styles/vertical.css", Data("\u{FEFF}html { writing-mode: tb-rl; }".utf8)),
                ("OEBPS/Text/ch1.xhtml", Data("""
                <html><head><link rel="stylesheet" href="../Styles/main.css"/></head><body><p>縦書きの本文です。</p></body></html>
                """.utf8)),
            ]
        )
        let importedVerticalBook = try EPUBArchive(fileURL: importedURL)
        #expect(await importedVerticalBook.detectPrefersVerticalWriting() == true)
    }

    @Test func testVerticalCSSDetectorEdgeCasesUnicodeStringsOverridesAndMedia() {
        // Unicode characters whose .lowercased() changes UTF-8 byte length (İ, ẞ, K, Ω) must never crash or corrupt slicing
        let trickyHTML = """
        <!-- İẞKΩ <html class="vrtl"> -->
        <html lang="ja" data-note="İẞKΩ" class="vrtl"><head><title>İẞKΩ</title><style>/* İ */ html.vrtl { writing-mode: vertical-rl; }</style></head><body><p>縦書き</p></body></html>
        """
        #expect(EPUBJapaneseDetector.declaresVerticalWriting(cssTexts: [], htmlSamples: [trickyHTML]) == true)

        // Quoted braces inside CSS content strings, stray closing brace, and leading BOM
        let quotedBraceCSS = """
        \u{FEFF}.ornament::before { content: "{"; }
        .other::after { content: "}"; }
        }
        html { writing-mode: vertical-rl; }
        """
        #expect(EPUBJapaneseDetector.declaresVerticalWriting(cssTexts: [quotedBraceCSS], htmlSamples: ["<html><body></body></html>"]) == true)

        // Later horizontal-tb override (in same block, later rule, or inline style) wins over earlier vertical-rl
        #expect(
            EPUBJapaneseDetector.declaresVerticalWriting(
                cssTexts: ["html { writing-mode: vertical-rl; writing-mode: horizontal-tb; }"],
                htmlSamples: ["<html><body></body></html>"]
            ) == false
        )
        #expect(
            EPUBJapaneseDetector.declaresVerticalWriting(
                cssTexts: ["body { writing-mode: vertical-rl; } body.hltr { writing-mode: horizontal-tb; }"],
                htmlSamples: ["<html><body class=\"hltr\"></body></html>"]
            ) == false
        )
        #expect(
            EPUBJapaneseDetector.declaresVerticalWriting(
                cssTexts: ["html { writing-mode: vertical-rl; }"],
                htmlSamples: ["<html><body style=\"writing-mode: horizontal-tb;\"></body></html>"]
            ) == false
        )

        // @media print is ignored; CSS nesting on html still detects top-level vertical-rl
        #expect(
            EPUBJapaneseDetector.declaresVerticalWriting(
                cssTexts: ["@media print { html { writing-mode: vertical-rl; } }"],
                htmlSamples: ["<html><body></body></html>"]
            ) == false
        )
        #expect(
            EPUBJapaneseDetector.declaresVerticalWriting(
                cssTexts: ["html { writing-mode: vertical-rl; & p { margin: 0; } }"],
                htmlSamples: ["<html><body></body></html>"]
            ) == true
        )

        // htmlClasses and bodyClasses stay distinct (body class does not match html.cls)
        #expect(
            EPUBJapaneseDetector.declaresVerticalWriting(
                cssTexts: ["html.vrtl { writing-mode: vertical-rl; }"],
                htmlSamples: ["<html><body class=\"vrtl\"></body></html>"]
            ) == false
        )
    }

    @Test("Japanese detection matches docs/contracts/book-japanese.json")
    func japaneseDetectionMatchesContract() throws {
        let contract = try loadArchiveContract("book-japanese", as: BookJapaneseDetectionContract.self)

        for vector in contract.languageTags {
            let actual = EPUBJapaneseDetector.metadataHint(forLanguage: vector.tag)
            #expect(
                actual == vector.expected,
                "language tag=\(vector.tag.map { "\"\($0)\"" } ?? "nil")"
            )
        }

        for vector in contract.textSamples {
            let actual = EPUBJapaneseDetector.isJapaneseText(vector.sample)
            #expect(
                actual == vector.expected,
                "text sample=\(vector.name)"
            )
        }
    }

    @Test func testPrimaryAuthorPrefersEPUB2AutRoleOverEarlierIllustrator() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let prefixedURL = tempDir.appendingPathComponent("epub2-prefixed-aut.epub")
        try makeEPUB(
            at: prefixedURL,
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
                <package xmlns="http://www.idpf.org/2007/opf" xmlns:opf="http://www.idpf.org/2007/opf" version="2.0">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Swann's Way</dc:title>
                    <dc:creator opf:role="ill">Illustrator Name</dc:creator>
                    <dc:creator opf:role="aut">  Marcel
                  Proust  </dc:creator>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/ch1.xhtml", Data("<html><body><p>For a long time I used to go to bed early.</p></body></html>".utf8)),
            ]
        )

        let prefixedEPUB = try EPUBArchive(fileURL: prefixedURL)
        #expect(prefixedEPUB.metadata.primaryAuthor == "Marcel Proust")
        #expect(prefixedEPUB.metadata.authors == ["Illustrator Name", "Marcel Proust"])

        let unprefixedURL = tempDir.appendingPathComponent("epub2-unprefixed-aut.epub")
        try makeEPUB(
            at: unprefixedURL,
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
                <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Unprefixed Role</dc:title>
                    <dc:creator role="trl">Translator Name</dc:creator>
                    <dc:creator role="AUT">  Primary\tAuthor  </dc:creator>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("ch1.xhtml", Data("<html><body><p>Body</p></body></html>".utf8)),
            ]
        )

        let unprefixedEPUB = try EPUBArchive(fileURL: unprefixedURL)
        #expect(unprefixedEPUB.metadata.primaryAuthor == "Primary Author")
        #expect(unprefixedEPUB.metadata.authors == ["Translator Name", "Primary Author"])
    }

    @Test func testPrimaryAuthorPrefersEPUB3RefinesAutRole() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epub3URL = tempDir.appendingPathComponent("epub3-refines-aut.epub")
        try makeEPUB(
            at: epub3URL,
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
                    <dc:title>EPUB 3 Refines</dc:title>
                    <dc:identifier id="uid">urn:uuid:refines-1</dc:identifier>
                    <dc:creator id="c1">Translator Name</dc:creator>
                    <dc:creator id="c2">Author Name</dc:creator>
                    <meta refines="#c1" property="role">trl</meta>
                    <meta refines="#c2" property="role">AUT</meta>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/ch1.xhtml", Data("<html><body><p>Chapter</p></body></html>".utf8)),
            ]
        )

        let epub3 = try EPUBArchive(fileURL: epub3URL)
        #expect(epub3.metadata.primaryAuthor == "Author Name")
        #expect(epub3.metadata.authors == ["Translator Name", "Author Name"])

        let metaBeforeURL = tempDir.appendingPathComponent("epub3-refines-before.epub")
        try makeEPUB(
            at: metaBeforeURL,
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
                    <dc:title>Meta Before Creator</dc:title>
                    <dc:identifier id="uid">urn:uuid:refines-2</dc:identifier>
                    <meta refines=" #c1 " property="ROLE">trl</meta>
                    <meta refines="#c2" property="ROLE"><![CDATA[  aut  ]]></meta>
                    <dc:creator id="c1">Translator Name</dc:creator>
                    <dc:creator id="c2">Before<![CDATA[ & 共同著者 ]]>Author</dc:creator>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("ch1.xhtml", Data("<html><body><p>Chapter</p></body></html>".utf8)),
            ]
        )

        let metaBefore = try EPUBArchive(fileURL: metaBeforeURL)
        #expect(metaBefore.metadata.primaryAuthor == "Before & 共同著者 Author")
        #expect(metaBefore.metadata.authors == ["Translator Name", "Before & 共同著者 Author"])
    }

    @Test func testPrimaryAuthorFallsBackToFirstCreatorOrNil() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let plainURL = tempDir.appendingPathComponent("plain-creator.epub")
        try makeEPUB(
            at: plainURL,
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
                <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Plain Creators</dc:title>
                    <dc:creator>   </dc:creator>
                    <dc:creator>  First\n  Creator  </dc:creator>
                    <dc:creator>Second Creator</dc:creator>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("ch1.xhtml", Data("<html><body><p>Chapter</p></body></html>".utf8)),
            ]
        )

        let plain = try EPUBArchive(fileURL: plainURL)
        #expect(plain.metadata.primaryAuthor == "First Creator")
        #expect(plain.metadata.authors == ["First Creator", "Second Creator"])

        let nonAutOnlyURL = tempDir.appendingPathComponent("non-aut-only.epub")
        try makeEPUB(
            at: nonAutOnlyURL,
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
                <package xmlns="http://www.idpf.org/2007/opf" xmlns:opf="http://www.idpf.org/2007/opf" version="2.0">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Non-Aut Only</dc:title>
                    <dc:creator opf:role="ill">Illustrator Only</dc:creator>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("ch1.xhtml", Data("<html><body><p>Chapter</p></body></html>".utf8)),
            ]
        )

        let nonAutOnly = try EPUBArchive(fileURL: nonAutOnlyURL)
        #expect(nonAutOnly.metadata.primaryAuthor == "Illustrator Only")

        let noCreatorURL = tempDir.appendingPathComponent("no-creator.epub")
        try makeEPUB(
            at: noCreatorURL,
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
                <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Anonymous Book</dc:title>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("ch1.xhtml", Data("<html><body><p>Chapter</p></body></html>".utf8)),
            ]
        )

        let noCreator = try EPUBArchive(fileURL: noCreatorURL)
        #expect(noCreator.metadata.primaryAuthor == nil)
        #expect(noCreator.metadata.authors.isEmpty)

        // Direct EPUBMetadata initialization without explicit primaryAuthor falls back to authors.first.
        let fallbackMeta = EPUBMetadata(title: "Direct", authors: ["Fallback Author", "Second"])
        #expect(fallbackMeta.primaryAuthor == "Fallback Author")
        let emptyMeta = EPUBMetadata(title: "Empty")
        #expect(emptyMeta.primaryAuthor == nil)
    }

    @Test func testJapaneseDetectorDecodesLatin1WithoutUTF16GibberishAndPreservesUTF16BOM() async throws {
        // Even-length Latin-1 bytes whose UTF-16BE pairs include Hiragana (0x30, 0x41 -> U+3041 'ぁ').
        let repeatedPairs = String(repeating: "0A0B0C0D0E0F0G0H", count: 4)
        let latin1HTML = "<html><head><link rel=\"stylesheet\" href=\"style.css\"/></head><body><p>Caf\u{00E9}  \(repeatedPairs)</p></body></html>"
        var latin1Data = try #require(latin1HTML.data(using: .isoLatin1))
        if latin1Data.count % 2 != 0 {
            latin1Data.append(0x20)
        }
        #expect(String(data: latin1Data, encoding: .utf8) == nil)

        let decoded = try #require(EPUBJapaneseDetector.decodeDocumentText(latin1Data))
        #expect(decoded.contains("Café"))
        #expect(!EPUBJapaneseDetector.isJapaneseText(decoded))

        // Even-length Latin-1 CSS must decode cleanly so vertical writing-mode detection works.
        var latin1CSS = try #require("/* Caf\u{00E9} */\nhtml { writing-mode: vertical-rl; }".data(using: .isoLatin1))
        if latin1CSS.count % 2 != 0 {
            latin1CSS.append(0x20)
        }
        #expect(String(data: latin1CSS, encoding: .utf8) == nil)

        // Full EPUB archive with Latin-1 chapter + CSS and no dc:language.
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let latin1EPUBURL = tempDir.appendingPathComponent("latin1.epub")
        try makeEPUB(
            at: latin1EPUBURL,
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
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Latin-1 Sample</dc:title>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                    <item id="css1" href="style.css" media-type="text/css"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/ch1.xhtml", latin1Data),
                ("OEBPS/style.css", latin1CSS),
            ]
        )
        let archive = try EPUBArchive(fileURL: latin1EPUBURL)
        #expect(await archive.detectIsJapanese() == false)
        #expect(await archive.detectPrefersVerticalWriting() == true)

        // UTF-16BE and UTF-16LE with BOM still decode properly.
        let japanese = "<p>吾輩は猫である</p>"
        let utf16BE = Data([0xFE, 0xFF]) + (japanese.data(using: .utf16BigEndian) ?? Data())
        let utf16LE = Data([0xFF, 0xFE]) + (japanese.data(using: .utf16LittleEndian) ?? Data())
        #expect(EPUBJapaneseDetector.decodeDocumentText(utf16BE) == japanese)
        #expect(EPUBJapaneseDetector.decodeDocumentText(utf16LE) == japanese)

        // UTF-32LE BOM prefix [0xFF, 0xFE, 0x00, 0x00] must not be misread as UTF-16LE.
        let utf32Prefix = Data([0xFF, 0xFE, 0x00, 0x00, 0x41, 0x00, 0x00, 0x00])
        #expect(EPUBJapaneseDetector.decodeDocumentText(utf32Prefix) == String(data: utf32Prefix, encoding: .isoLatin1))
    }

    @Test func testEPUB2MetaCoverPointingToHTMLCoverExtractsImageOrFallsBack() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01])
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x02, 0x03])
        let containerXML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """.utf8)

        // 1. XHTML cover document containing <img src="../Images/art.png"> (not named "cover").
        let imgCoverURL = tempDir.appendingPathComponent("html-img-cover.epub")
        try makeEPUB(
            at: imgCoverURL,
            entries: [
                ("META-INF/container.xml", containerXML),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>HTML Cover Img</dc:title>
                    <dc:identifier id="uid">urn:uuid:html-img</dc:identifier>
                    <meta name="cover" content="cover-page"/>
                  </metadata>
                  <manifest>
                    <item id="cover-page" href="Text/cover.xhtml" media-type="application/xhtml+xml"/>
                    <item id="art" href="Images/art.png" media-type="image/png"/>
                    <item id="ch1" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine><itemref idref="ch1"/></spine>
                </package>
                """.utf8)),
                ("OEBPS/Text/cover.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                  <body><div><img src="../Images/art.png" alt="Cover"/></div></body>
                </html>
                """.utf8)),
                ("OEBPS/Images/art.png", pngBytes),
                ("OEBPS/Text/ch1.xhtml", Data("<html><body><p>Body</p></body></html>".utf8)),
            ]
        )
        let imgCoverEPUB = try EPUBArchive(fileURL: imgCoverURL)
        #expect(imgCoverEPUB.coverImagePath == "OEBPS/Images/art.png")
        #expect(try await imgCoverEPUB.coverImageData() == pngBytes)

        // 2. HTML cover document with loose HTML4 <meta> + SVG <image xlink:href="...">.
        let svgCoverURL = tempDir.appendingPathComponent("html-svg-cover.epub")
        try makeEPUB(
            at: svgCoverURL,
            entries: [
                ("META-INF/container.xml", containerXML),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>HTML Cover SVG</dc:title>
                    <dc:identifier id="uid">urn:uuid:html-svg</dc:identifier>
                    <meta name="cover" content="cover-page"/>
                  </metadata>
                  <manifest>
                    <item id="cover-page" href="cover.html" media-type="text/html"/>
                    <item id="poster" href="media/poster.jpg" media-type="image/jpeg"/>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine><itemref idref="ch1"/></spine>
                </package>
                """.utf8)),
                ("OEBPS/cover.html", Data("""
                <html>
                  <head><meta charset="utf-8"><title>Cover</title></head>
                  <body>
                    <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">
                      <image width="600" height="800" xlink:href="media/poster.jpg"/>
                    </svg>
                  </body>
                </html>
                """.utf8)),
                ("OEBPS/media/poster.jpg", jpegBytes),
                ("OEBPS/ch1.xhtml", Data("<html><body><p>Body</p></body></html>".utf8)),
            ]
        )
        let svgCoverEPUB = try EPUBArchive(fileURL: svgCoverURL)
        #expect(svgCoverEPUB.coverImagePath == "OEBPS/media/poster.jpg")
        #expect(try await svgCoverEPUB.coverImageData() == jpegBytes)

        // 3. HTML cover with no embedded image falls through to image manifest heuristic.
        let fallbackCoverURL = tempDir.appendingPathComponent("html-fallback-cover.epub")
        try makeEPUB(
            at: fallbackCoverURL,
            entries: [
                ("META-INF/container.xml", containerXML),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>HTML Cover Fallback</dc:title>
                    <dc:identifier id="uid">urn:uuid:html-fallback</dc:identifier>
                    <meta name="cover" content="cover-page"/>
                  </metadata>
                  <manifest>
                    <item id="cover-page" href="cover.xhtml" media-type="application/xhtml+xml"/>
                    <item id="img-cover" href="cover-art.jpg" media-type="image/jpeg"/>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine><itemref idref="ch1"/></spine>
                </package>
                """.utf8)),
                ("OEBPS/cover.xhtml", Data("<html><body><h1>Text-only title page</h1></body></html>".utf8)),
                ("OEBPS/cover-art.jpg", jpegBytes),
                ("OEBPS/ch1.xhtml", Data("<html><body><p>Body</p></body></html>".utf8)),
            ]
        )
        let fallbackCoverEPUB = try EPUBArchive(fileURL: fallbackCoverURL)
        #expect(fallbackCoverEPUB.coverImagePath == "OEBPS/cover-art.jpg")
        #expect(try await fallbackCoverEPUB.coverImageData() == jpegBytes)

        // 4. HTML cover with no image anywhere returns nil rather than XHTML bytes.
        let noImageCoverURL = tempDir.appendingPathComponent("html-no-image-cover.epub")
        try makeEPUB(
            at: noImageCoverURL,
            entries: [
                ("META-INF/container.xml", containerXML),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>HTML Cover None</dc:title>
                    <dc:identifier id="uid">urn:uuid:html-none</dc:identifier>
                    <meta name="cover" content="cover-page"/>
                  </metadata>
                  <manifest>
                    <item id="cover-page" href="cover.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine><itemref idref="ch1"/></spine>
                </package>
                """.utf8)),
                ("OEBPS/cover.xhtml", Data("<html><body><h1>Title only</h1></body></html>".utf8)),
                ("OEBPS/ch1.xhtml", Data("<html><body><p>Body</p></body></html>".utf8)),
            ]
        )
        let noImageCoverEPUB = try EPUBArchive(fileURL: noImageCoverURL)
        #expect(noImageCoverEPUB.coverImagePath == nil)
        #expect(try await noImageCoverEPUB.coverImageData() == nil)
    }

    @Test func testMalformedTOCXMLDiscardsPartialEntriesAndFallsBackCleanly() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let containerXML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """.utf8)

        // 1. Malformed EPUB 3 nav (valid first entry then XML error) falls back to complete EPUB 2 NCX.
        let navFallbackURL = tempDir.appendingPathComponent("malformed-nav-ncx-fallback.epub")
        try makeEPUB(
            at: navFallbackURL,
            entries: [
                ("META-INF/container.xml", containerXML),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Nav Fallback</dc:title>
                    <dc:identifier id="uid">urn:uuid:nav-fallback</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch3" href="ch3.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine toc="ncx">
                    <itemref idref="ch1"/>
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
                        <li><a href="ch1.xhtml">Truncated Nav Only</a></li>
                        <li><a href="ch2.xhtml">Unclosed &amp
                """.utf8)),
                ("OEBPS/toc.ncx", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
                  <navMap>
                    <navPoint id="np-1" playOrder="1"><navLabel><text>NCX One</text></navLabel><content src="ch1.xhtml"/></navPoint>
                    <navPoint id="np-2" playOrder="2"><navLabel><text>NCX Two</text></navLabel><content src="ch2.xhtml"/></navPoint>
                    <navPoint id="np-3" playOrder="3"><navLabel><text>NCX Three</text></navLabel><content src="ch3.xhtml"/></navPoint>
                  </navMap>
                </ncx>
                """.utf8)),
                ("OEBPS/ch1.xhtml", Data("<html><body><p>1</p></body></html>".utf8)),
                ("OEBPS/ch2.xhtml", Data("<html><body><p>2</p></body></html>".utf8)),
                ("OEBPS/ch3.xhtml", Data("<html><body><p>3</p></body></html>".utf8)),
            ]
        )
        let navFallbackEPUB = try EPUBArchive(fileURL: navFallbackURL)
        #expect(navFallbackEPUB.tableOfContents.map(\.title) == ["NCX One", "NCX Two", "NCX Three"])

        // 2. Malformed EPUB 2 NCX (valid first entry then XML error) falls back to full spine TOC.
        let ncxFallbackURL = tempDir.appendingPathComponent("malformed-ncx-spine-fallback.epub")
        try makeEPUB(
            at: ncxFallbackURL,
            entries: [
                ("META-INF/container.xml", containerXML),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>NCX Fallback</dc:title>
                    <dc:identifier id="uid">urn:uuid:ncx-fallback</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch3" href="ch3.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine toc="ncx">
                    <itemref idref="ch1"/>
                    <itemref idref="ch2"/>
                    <itemref idref="ch3"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/toc.ncx", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
                  <navMap>
                    <navPoint id="np-1" playOrder="1"><navLabel><text>Truncated NCX Only</text></navLabel><content src="ch1.xhtml"/></navPoint>
                    <navPoint id="np-2" playOrder="2"><navLabel><text>Broken &amp
                """.utf8)),
                ("OEBPS/ch1.xhtml", Data("<html><body><p>1</p></body></html>".utf8)),
                ("OEBPS/ch2.xhtml", Data("<html><body><p>2</p></body></html>".utf8)),
                ("OEBPS/ch3.xhtml", Data("<html><body><p>3</p></body></html>".utf8)),
            ]
        )
        let ncxFallbackEPUB = try EPUBArchive(fileURL: ncxFallbackURL)
        #expect(ncxFallbackEPUB.tableOfContents.map(\.title) == ["Chapter 1", "Chapter 2", "Chapter 3"])
        #expect(ncxFallbackEPUB.tableOfContents.map(\.spineIndex) == [0, 1, 2])
    }

    @Test func testLocationForBookProgressMapsExactChapterStartsToChapterStart() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("chapter-boundaries.epub")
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
                    <dc:title>Boundary Test</dc:title>
                    <dc:identifier id="uid">urn:uuid:boundary-test</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="ch0" href="ch0.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch3" href="ch3.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch0"/>
                    <itemref idref="ch1"/>
                    <itemref idref="ch2"/>
                    <itemref idref="ch3"/>
                  </spine>
                </package>
                """.utf8)),
                // Distinct prime-ish lengths so cumulative weights exercise IEEE 754 division rounding.
                ("OEBPS/ch0.xhtml", Data(("<html><body><p>" + String(repeating: "a", count: 31) + "</p></body></html>").utf8)),
                ("OEBPS/ch1.xhtml", Data(("<html><body><p>" + String(repeating: "b", count: 97) + "</p></body></html>").utf8)),
                ("OEBPS/ch2.xhtml", Data(("<html><body><p>" + String(repeating: "c", count: 173) + "</p></body></html>").utf8)),
                ("OEBPS/ch3.xhtml", Data(("<html><body><p>" + String(repeating: "d", count: 67) + "</p></body></html>").utf8)),
            ]
        )

        let epub = try EPUBArchive(fileURL: epubURL)
        #expect(epub.spine.count == 4)
        for k in 0..<epub.spine.count {
            let startProgress = epub.bookProgress(chapterIndex: k, chapterProgress: 0.0)
            let loc = epub.location(forBookProgress: startProgress)
            #expect(loc.chapterIndex == k, "Chapter \(k) start mapped to chapter \(loc.chapterIndex)")
            #expect(loc.chapterProgress == 0.0, "Chapter \(k) start mapped to progress \(loc.chapterProgress)")
        }

        let endLoc = epub.location(forBookProgress: 1.0)
        #expect(endLoc.chapterIndex == epub.spine.count - 1)
        #expect(endLoc.chapterProgress == 1.0)
    }

    @Test("A book whose package document is over the limit is refused, by what it holds as well as by its stated size", arguments: [
        (bytes: 33 << 20, stated: nil), (bytes: 33 << 20, stated: 100), (bytes: 0, stated: 100_000_000),
    ] as [(bytes: Int, stated: UInt32?)])
    func testOversizedPackageDocumentIsRefused(bytes: Int, stated: UInt32?) throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let url = tempDir.appendingPathComponent("package.epub")
        try writeDeflatedZIP(at: url, entries: Self.paddedBook(package: bytes, navigation: 0))
        if let stated { try stateSize(stated, of: "content.opf", in: url) }

        #expect {
            _ = try EPUBArchive(fileURL: url)
        } throws: { error in
            guard case .invalidEPUB = error as? EPUBArchiveError else { return false }
            return true
        }
    }

    /// The navigation document can be a page of the book, with its pictures written into it.
    @Test func testLargeNavigationDocumentIsRead() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let url = tempDir.appendingPathComponent("navigation.epub")
        try writeDeflatedZIP(at: url, entries: Self.paddedBook(package: 0, navigation: 33 << 20))

        #expect(try EPUBArchive(fileURL: url).tableOfContents.map(\.title) == ["The First"])
    }

    @Test("A contents file over its limit leaves the book to the next one, or to its reading order", arguments: [
        (ncxBytes: 0, stated: ["nav.xhtml": 300_000_000], title: "By NCX"),
        (ncxBytes: 0, stated: ["nav.xhtml": 300_000_000, "toc.ncx": 100_000_000], title: "Chapter 1"),
        (ncxBytes: 33 << 20, stated: ["nav.xhtml": 300_000_000, "toc.ncx": 100], title: "Chapter 1"),
    ] as [(ncxBytes: Int, stated: [String: UInt32], title: String)])
    func testOversizedContentsFileIsPassedOver(ncxBytes: Int, stated: [String: UInt32], title: String) throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let url = tempDir.appendingPathComponent("contents.epub")
        try writeDeflatedZIP(at: url, entries: Self.paddedBook(package: 0, navigation: 0, ncx: ncxBytes))
        for (path, size) in stated { try stateSize(size, of: path, in: url) }

        #expect(try EPUBArchive(fileURL: url).tableOfContents.map(\.title) == [title])
    }

    /// Only the size of a contents file is passed over: one whose compressed bytes are damaged still refuses the book.
    @Test func testDamagedContentsFileRefusesTheBook() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let url = tempDir.appendingPathComponent("damaged.epub")
        try writeDeflatedZIP(at: url, entries: Self.paddedBook(package: 0, navigation: 0, ncx: 0))
        var bytes = try Data(contentsOf: url)
        // The entry's data follows its name in the header before it. No compressed block begins with these bits.
        let name = try #require(bytes.range(of: Data("nav.xhtml".utf8)))
        bytes[name.upperBound] = 0xFF
        try bytes.write(to: url)

        #expect(throws: (any Error).self) { try EPUBArchive(fileURL: url) }
    }

    /// A book of one chapter whose package and navigation documents, and its NCX if it has one, end in that many
    /// spaces.
    private static func paddedBook(package: Int, navigation: Int, ncx: Int? = nil) -> [(String, Data)] {
        let ncxItem = ncx == nil ? "" : #"<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>"#
        let ncxEntry = ncx.map { size in
            ("toc.ncx", Data("""
            <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
              <navMap><navPoint id="n1" playOrder="1"><navLabel><text>By NCX</text></navLabel><content src="ch1.xhtml"/></navPoint></navMap>
            </ncx>
            """.utf8) + Data(repeating: 0x20, count: size))
        }
        return [
            ("META-INF/container.xml", Data("""
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles>
            </container>
            """.utf8)),
            ("content.opf", Data("""
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Padded</dc:title></metadata>
              <manifest>
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                \(ncxItem)
              </manifest>
              <spine><itemref idref="ch1"/></spine>
            </package>
            """.utf8) + Data(repeating: 0x20, count: package)),
            ("nav.xhtml", Data("""
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
              <body><nav epub:type="toc"><ol><li><a href="ch1.xhtml">The First</a></li></ol></nav></body>
            </html>
            """.utf8) + Data(repeating: 0x20, count: navigation)),
            ("ch1.xhtml", Data("<html><body><p>Body</p></body></html>".utf8)),
        ] + (ncxEntry.map { [$0] } ?? [])
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-epub-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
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
