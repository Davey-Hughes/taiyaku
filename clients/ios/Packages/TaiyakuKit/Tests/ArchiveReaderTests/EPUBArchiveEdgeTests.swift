import Foundation
import Testing
import ZIPFoundation
@testable import ArchiveReader

@Suite(.timeLimit(.minutes(1)))
struct EPUBArchiveEdgeTests {
    private static let container = """
    <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">\
    <rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>
    """
    private static let chapter = "<html><body><p>Text</p></body></html>"

    /// The item "nav" is the table of contents. A name in ".css" is a stylesheet, any other a chapter.
    private static func package(
        metadata: String = "",
        items: [(id: String, href: String)],
        spine: [String]
    ) -> String {
        let manifest = items.map { item in
            let type = item.href.hasSuffix(".css") ? "text/css" : "application/xhtml+xml"
            let properties = item.id == "nav" ? " properties=\"nav\"" : ""
            return "<item id=\"\(item.id)\" href=\"\(item.href)\" media-type=\"\(type)\"\(properties)/>"
        }.joined()
        let refs = spine.map { "<itemref idref=\"\($0)\"/>" }.joined()
        return """
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata>\(metadata)</metadata>\
        <manifest>\(manifest)</manifest><spine>\(refs)</spine></package>
        """
    }

    private func withArchive(
        _ files: [(path: String, text: String)],
        _ body: (URL) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-epub-edge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("book.epub")
        let archive = try Archive(url: url, accessMode: .create)
        for file in files {
            let data = Data(file.text.utf8)
            try archive.addEntry(with: file.path, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position)..<(Int(position) + size))
            }
        }
        try await body(url)
    }

    // MARK: - Damaged books

    @Test func aBookWithoutAContainerOpensFromItsPackage() async throws {
        let opf = Self.package(items: [("one", "one.xhtml")], spine: ["one"])
        try await withArchive([("OEBPS/content.opf", opf), ("OEBPS/one.xhtml", Self.chapter)]) { url in
            let book = try EPUBArchive(fileURL: url)
            #expect(book.spine.map(\.path) == ["OEBPS/one.xhtml"])
        }
    }

    @Test func aBookWhoseContainerNamesAMissingPackageSaysSo() async throws {
        try await withArchive([("META-INF/container.xml", Self.container)]) { url in
            #expect(throws: EPUBArchiveError.missingOPF) { try EPUBArchive(fileURL: url) }
        }
    }

    @Test func aBookWithNoneOfItsChaptersSaysSo() async throws {
        let opf = Self.package(items: [("one", "one.xhtml")], spine: ["one"])
        try await withArchive([("META-INF/container.xml", Self.container), ("OEBPS/content.opf", opf)]) { url in
            #expect(throws: EPUBArchiveError.emptySpine) { try EPUBArchive(fileURL: url) }
        }
    }

    @Test func aMissingChapterIsLeftOutAndTheOthersCloseUp() async throws {
        let opf = Self.package(
            items: [("one", "one.xhtml"), ("two", "two.xhtml"), ("three", "three.xhtml")],
            spine: ["one", "two", "three"]
        )
        let files = [
            ("META-INF/container.xml", Self.container), ("OEBPS/content.opf", opf),
            ("OEBPS/one.xhtml", Self.chapter), ("OEBPS/three.xhtml", Self.chapter),
        ]
        try await withArchive(files) { url in
            let book = try EPUBArchive(fileURL: url)
            #expect(book.spine.map(\.path) == ["OEBPS/one.xhtml", "OEBPS/three.xhtml"])
            #expect(book.spine.map(\.index) == [0, 1])
            #expect(book.spineIndex(forPath: "OEBPS/three.xhtml") == 1)
        }
    }

    /// Without words of its own an error reads "The operation couldn't be completed", with a type name.
    @Test func everyErrorOfABookHasWordsOfItsOwn() {
        let errors: [EPUBArchiveError] = [
            .missingContainer, .missingOPF, .emptySpine, .resourceNotFound("OEBPS/gone.png"), .invalidEPUB("no title"),
        ]
        let messages = errors.map(\.localizedDescription)
        #expect(messages.allSatisfy { !$0.contains("EPUBArchiveError") })
        #expect(Set(messages).count == errors.count)
        #expect(messages[3].contains("OEBPS/gone.png"))
        #expect(messages[4].contains("no title"))
    }

    // MARK: - Paths

    @Test func aPercentEncodedPathFindsItsChapter() async throws {
        let opf = Self.package(items: [("one", "one.xhtml"), ("two", "Part%202.xhtml")], spine: ["one", "two"])
        let files = [
            ("META-INF/container.xml", Self.container), ("OEBPS/content.opf", opf),
            ("OEBPS/one.xhtml", Self.chapter), ("OEBPS/Part 2.xhtml", Self.chapter),
        ]
        try await withArchive(files) { url in
            let book = try EPUBArchive(fileURL: url)
            #expect(book.spineIndex(forPath: "OEBPS/Part%202.xhtml") == 1)
            #expect(book.spineIndex(forPath: "OEBPS/Part%203.xhtml") == nil)
        }
    }

    @Test func aPercentEncodedPathPrefersTheNameInItsOwnCase() async throws {
        let opf = Self.package(items: [("one", "one.xhtml")], spine: ["one"])
        let files = [
            ("META-INF/container.xml", Self.container), ("OEBPS/content.opf", opf), ("OEBPS/one.xhtml", Self.chapter),
            ("OEBPS/Note A.txt", "capitals"), ("OEBPS/note a.txt", "small letters"),
        ]
        try await withArchive(files) { url in
            let book = try EPUBArchive(fileURL: url)
            let data = try await book.resourceData(forPath: "OEBPS/note%20a.txt")
            #expect(String(decoding: data, as: UTF8.self) == "small letters")
        }
    }

    @Test func aMissingResourceIsNamedInTheError() async throws {
        let opf = Self.package(items: [("one", "one.xhtml")], spine: ["one"])
        let files = [
            ("META-INF/container.xml", Self.container), ("OEBPS/content.opf", opf), ("OEBPS/one.xhtml", Self.chapter),
        ]
        try await withArchive(files) { url in
            let book = try EPUBArchive(fileURL: url)
            await #expect(throws: EPUBArchiveError.resourceNotFound("OEBPS/gone.png")) {
                try await book.resourceData(forPath: "OEBPS/Text/../gone.png")
            }
        }
    }

    @Test(arguments: [
        ("#note", "OEBPS/Text/one.xhtml", "note"),
        ("/Images/art.png", "Images/art.png", nil),
        ("two.xhtml?page=3#note", "OEBPS/Text/two.xhtml", "note"),
        ("./two.xhtml", "OEBPS/Text/two.xhtml", nil),
    ])
    func aLinkInAChapterResolvesToAPathInTheBook(href: String, path: String, fragment: String?) async throws {
        let opf = Self.package(items: [("one", "Text/one.xhtml")], spine: ["one"])
        let files = [
            ("META-INF/container.xml", Self.container), ("OEBPS/content.opf", opf),
            ("OEBPS/Text/one.xhtml", Self.chapter),
        ]
        try await withArchive(files) { url in
            let link = try EPUBArchive(fileURL: url).resolveRelativePath(href, relativeTo: "OEBPS/Text/one.xhtml")
            #expect(link.path == path)
            #expect(link.fragment == fragment)
        }
    }

    // MARK: - Contents and cover

    @Test func aChapterWithoutAnEntryIsTitledByTheEntryBeforeIt() async throws {
        let nav = """
        <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc">\
        <ol><li><a href="one.xhtml">First</a></li><li><a href="two.xhtml">Second</a></li>\
        <li><a href="four.xhtml">Fourth</a></li></ol></nav></body></html>
        """
        let names = ["one", "two", "three", "four"]
        let opf = Self.package(items: [("nav", "nav.xhtml")] + names.map { ($0, "\($0).xhtml") }, spine: names)
        let files = [("META-INF/container.xml", Self.container), ("OEBPS/content.opf", opf), ("OEBPS/nav.xhtml", nav)]
        try await withArchive(files + names.map { ("OEBPS/\($0).xhtml", Self.chapter) }) { url in
            let book = try EPUBArchive(fileURL: url)
            #expect((0..<4).map { book.chapterTitle(forSpineIndex: $0) } == ["First", "Second", "Second", "Fourth"])
        }
    }

    @Test func entriesBehindANestedNavStayInTheContents() async throws {
        let nav = """
        <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc">\
        <ol><li><a href="one.xhtml">First</a></li></ol><nav><h2>Part two</h2></nav>\
        <ol><li><a href="two.xhtml">Second</a></li></ol></nav>\
        <nav epub:type="landmarks"><ol><li><a href="one.xhtml">Start</a></li></ol></nav></body></html>
        """
        let opf = Self.package(
            items: [("nav", "nav.xhtml"), ("one", "one.xhtml"), ("two", "two.xhtml")],
            spine: ["one", "two"]
        )
        let files = [
            ("META-INF/container.xml", Self.container), ("OEBPS/content.opf", opf), ("OEBPS/nav.xhtml", nav),
            ("OEBPS/one.xhtml", Self.chapter), ("OEBPS/two.xhtml", Self.chapter),
        ]
        try await withArchive(files) { url in
            let book = try EPUBArchive(fileURL: url)
            #expect(book.tableOfContents.map(\.title) == ["First", "Second"])
        }
    }

    /// The picture is in no manifest, so only the cover page leads to it. The entity in the last two
    /// pages stops the XML parser ahead of the picture, so a second reader has to find it.
    @Test(arguments: [
        #"<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="art.png"/></svg>"#,
        #"<img src="gone.png"/><img src="art.png"/>"#,
        "<p>&nbsp;</p><img src='art.png'>",
        "<p>&nbsp;</p><img alt=Cover src=art.png>",
    ])
    func theCoverIsThePictureOnTheCoverPage(picture: String) async throws {
        let opf = Self.package(
            metadata: #"<meta name="cover" content="front"/>"#,
            items: [("front", "front.xhtml"), ("one", "one.xhtml")],
            spine: ["one"]
        )
        let files = [
            ("META-INF/container.xml", Self.container), ("OEBPS/content.opf", opf),
            ("OEBPS/front.xhtml", "<html><body>\(picture)</body></html>"),
            ("OEBPS/one.xhtml", Self.chapter), ("OEBPS/art.png", "picture"),
        ]
        try await withArchive(files) { url in
            let book = try EPUBArchive(fileURL: url)
            #expect(book.coverImagePath == "OEBPS/art.png")
            #expect(try await book.coverImageData() == Data("picture".utf8))
        }
    }

    // MARK: - Writing direction

    @Test func aBookOfPicturesTakesItsDirectionFromItsPages() async throws {
        let page = """
        <html><head><style>html { writing-mode: vertical-rl; }</style></head><body><img src="1.png"/></body></html>
        """
        let opf = Self.package(items: [("one", "one.xhtml")], spine: ["one"])
        let files = [("META-INF/container.xml", Self.container), ("OEBPS/content.opf", opf), ("OEBPS/one.xhtml", page)]
        try await withArchive(files) { url in
            let book = try EPUBArchive(fileURL: url)
            #expect(await book.detectPrefersVerticalWriting())
        }
    }

    @Test func aMissingStylesheetDoesNotHideTheNextOne() async throws {
        let page = """
        <html><head><link rel="stylesheet" href="gone.css"/><link rel="stylesheet" href="book.css"/></head>\
        <body><p>Text</p></body></html>
        """
        let opf = Self.package(items: [("one", "one.xhtml"), ("css", "book.css")], spine: ["one"])
        let files = [
            ("META-INF/container.xml", Self.container), ("OEBPS/content.opf", opf), ("OEBPS/one.xhtml", page),
            ("OEBPS/book.css", "html { writing-mode: vertical-rl; }"),
        ]
        try await withArchive(files) { url in
            let book = try EPUBArchive(fileURL: url)
            #expect(await book.detectPrefersVerticalWriting())
        }
    }
}
