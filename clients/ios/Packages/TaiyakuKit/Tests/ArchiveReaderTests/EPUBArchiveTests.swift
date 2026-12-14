import Foundation
import Testing
import ZIPFoundation
@testable import ArchiveReader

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
