import Foundation
import ZIPFoundation

/// Reading progression direction declared on the OPF `<spine page-progression-direction="...">`.
public enum EPUBPageProgressionDirection: String, Sendable, Equatable, Hashable, Codable {
    case ltr
    case rtl
    case `default`
}

/// Core bibliographic metadata extracted from an EPUB OPF package document.
public struct EPUBMetadata: Sendable, Equatable, Hashable {
    public let title: String
    public let authors: [String]
    public let primaryAuthor: String?
    public let language: String?
    public let identifier: String?
    public let pageProgressionDirection: EPUBPageProgressionDirection
    public let primaryWritingMode: String?

    public init(
        title: String,
        authors: [String] = [],
        primaryAuthor: String? = nil,
        language: String? = nil,
        identifier: String? = nil,
        pageProgressionDirection: EPUBPageProgressionDirection = .default,
        primaryWritingMode: String? = nil
    ) {
        self.title = title
        self.authors = authors
        self.primaryAuthor = primaryAuthor ?? authors.first
        self.language = language
        self.identifier = identifier
        self.pageProgressionDirection = pageProgressionDirection
        self.primaryWritingMode = primaryWritingMode
    }
}

/// Single reading-order document entry in an EPUB spine.
public struct EPUBSpineItem: Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let index: Int
    public let path: String
    public let mediaType: String
    public let uncompressedSize: UInt64
    public let linear: Bool

    public init(
        id: String,
        index: Int,
        path: String,
        mediaType: String,
        uncompressedSize: UInt64,
        linear: Bool = true
    ) {
        self.id = id
        self.index = index
        self.path = path
        self.mediaType = mediaType
        self.uncompressedSize = uncompressedSize
        self.linear = linear
    }
}

/// Flattened table-of-contents entry preserving nesting `level` for indented navigation display.
public struct EPUBTOCItem: Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let title: String
    public let href: String
    public let fragment: String?
    public let spineIndex: Int?
    public let level: Int

    public init(
        id: String,
        title: String,
        href: String,
        fragment: String? = nil,
        spineIndex: Int? = nil,
        level: Int = 0
    ) {
        self.id = id
        self.title = title
        self.href = href
        self.fragment = fragment
        self.spineIndex = spineIndex
        self.level = level
    }
}

/// Errors thrown while opening or reading an EPUB archive.
public enum EPUBArchiveError: Error, LocalizedError, Sendable, Equatable {
    case missingContainer
    case missingOPF
    case emptySpine
    case resourceNotFound(String)
    case invalidEPUB(String)

    public var errorDescription: String? {
        switch self {
        case .missingContainer:
            return "EPUB archive is missing META-INF/container.xml."
        case .missingOPF:
            return "EPUB package (.opf) could not be found."
        case .emptySpine:
            return "EPUB contains no readable chapters."
        case .resourceNotFound(let path):
            return "EPUB resource not found: \(path)"
        case .invalidEPUB(let reason):
            return "Invalid EPUB archive: \(reason)"
        }
    }
}

/// Zero-extraction, random-access EPUB 2 & EPUB 3 archive reader backed by `ZIPFoundation`.
public actor EPUBArchive {
    private static let maxPreallocationBytes: UInt64 = 16 * 1024 * 1024
    /// The most the container, the OPF or the NCX may inflate to while a book is opened. A real one is
    /// kilobytes; the limit is what an archive that lies about itself can cost.
    private static let maxPackageDocumentBytes: UInt64 = 32 * 1024 * 1024
    /// The most any other entry (a chapter, an image, a font, embedded audio) may inflate to. Each is held
    /// whole in memory. The navigation document and the cover page are among them: both can be pages of the
    /// book, with pictures written into their text.
    private static let maxResourceBytes: UInt64 = 256 * 1024 * 1024
    private static let japaneseSampleMaxItems = 5
    private static let japaneseSampleMaxInspectedItems = 20
    private static let japaneseSampleMaxLetters = 4_000
    private static let verticalCSSMaxFiles = 10
    private static let verticalCSSMaxBytes = 256 * 1024

    public nonisolated let fileURL: URL
    public nonisolated let metadata: EPUBMetadata
    public nonisolated let spine: [EPUBSpineItem]
    public nonisolated let tableOfContents: [EPUBTOCItem]
    public nonisolated let coverImagePath: String?

    private nonisolated let stylesheetPaths: [String]
    private nonisolated let spineIndexByPath: [String: Int]
    private nonisolated let spineIndexByLowerPath: [String: Int]
    private nonisolated let cumulativeWeights: [Double]
    private nonisolated let totalWeight: Double

    private let archive: Archive
    private let entriesByPath: [String: ArchiveItem]
    private let entriesByLowerPath: [String: ArchiveItem]

    /// Fast structural probe returning `true` when `url` is a ZIP archive containing an EPUB container or OPF package.
    public nonisolated static func isEPUBArchive(at url: URL) -> Bool {
        guard ZIPVerifier.isValidZIPHeader(at: url) else {
            return false
        }
        do {
            let archive = try Archive(url: url, accessMode: .read)
            for entry in archive where entry.type == .file {
                let lower = Self.normalizePath(Entry.decodedName(entry.nameBytes)).lowercased()
                if lower == "meta-inf/container.xml" || lower.hasSuffix(".opf") {
                    return true
                }
            }
            return false
        } catch {
            return false
        }
    }

    public init(fileURL: URL) throws {
        let archive = try Archive(url: fileURL, accessMode: .read)
        var byPath: [String: ArchiveItem] = [:]
        var byLowerPath: [String: ArchiveItem] = [:]
        for item in archive.items() where item.isFile {
            let normalized = Self.normalizePath(item.path)
            byPath[normalized] = item
            let lower = normalized.lowercased()
            if byLowerPath[lower] == nil {
                byLowerPath[lower] = item
            }
        }

        // 1. Locate OPF package document from META-INF/container.xml (falling back to any .opf entry).
        let opfPath: String
        if let containerData = try Self.extractEntry(
            path: "META-INF/container.xml",
            archive: archive,
            byPath: byPath,
            byLowerPath: byLowerPath,
            maxBytes: Self.maxPackageDocumentBytes
        ), let parsedRootfile = ContainerXMLParser.parseRootfilePath(from: containerData) {
            opfPath = Self.normalizePath(Self.percentDecode(parsedRootfile))
        } else if let fallbackOPF = byPath.keys.sorted().first(where: { $0.lowercased().hasSuffix(".opf") }) {
            opfPath = fallbackOPF
        } else {
            throw EPUBArchiveError.missingContainer
        }

        guard let opfData = try Self.extractEntry(
            path: opfPath,
            archive: archive,
            byPath: byPath,
            byLowerPath: byLowerPath,
            maxBytes: Self.maxPackageDocumentBytes
        ) else {
            throw EPUBArchiveError.missingOPF
        }

        // 2. Parse OPF metadata, manifest, and spine.
        let opf = OPFPackageParser.parse(data: opfData)
        let manifestByID: [String: OPFManifestItem] = Dictionary(
            opf.manifest.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var spineItems: [EPUBSpineItem] = []
        spineItems.reserveCapacity(opf.spineRefs.count)
        for ref in opf.spineRefs {
            guard let item = manifestByID[ref.idref] else { continue }
            let resolved = Self.resolveRelativePath(item.href, relativeTo: opfPath).path
            guard let entry = Self.lookupEntry(path: resolved, byPath: byPath, byLowerPath: byLowerPath) else {
                continue
            }
            let normalizedEntryPath = Self.normalizePath(entry.path)
            spineItems.append(
                EPUBSpineItem(
                    id: item.id,
                    index: spineItems.count,
                    path: normalizedEntryPath,
                    mediaType: item.mediaType.isEmpty ? Self.mimeType(forPath: normalizedEntryPath) : item.mediaType,
                    uncompressedSize: max(entry.entry.uncompressedSize, 1),
                    linear: ref.linear
                )
            )
        }

        guard !spineItems.isEmpty else {
            throw EPUBArchiveError.emptySpine
        }

        var idxByPath: [String: Int] = [:]
        var idxByLower: [String: Int] = [:]
        for item in spineItems {
            idxByPath[item.path] = item.index
            let lower = item.path.lowercased()
            if idxByLower[lower] == nil {
                idxByLower[lower] = item.index
            }
        }

        // 3. Resolve cover image path (EPUB 3 cover-image property -> EPUB 2 meta[name=cover] -> filename heuristic).
        var manifestMediaTypeByPath: [String: String] = [:]
        var manifestMediaTypeByLowerPath: [String: String] = [:]
        for item in opf.manifest {
            let resolved = Self.resolveRelativePath(item.href, relativeTo: opfPath).path
            if let entry = Self.lookupEntry(path: resolved, byPath: byPath, byLowerPath: byLowerPath) {
                let normalized = Self.normalizePath(entry.path)
                manifestMediaTypeByPath[normalized] = item.mediaType
                let lower = normalized.lowercased()
                if manifestMediaTypeByLowerPath[lower] == nil {
                    manifestMediaTypeByLowerPath[lower] = item.mediaType
                }
            }
        }

        var resolvedCoverPath: String?
        if let epub3Cover = opf.manifest.first(where: { $0.properties.contains("cover-image") }) {
            let path = Self.resolveRelativePath(epub3Cover.href, relativeTo: opfPath).path
            if let entry = Self.lookupEntry(path: path, byPath: byPath, byLowerPath: byLowerPath) {
                let normalized = Self.normalizePath(entry.path)
                if Self.isImageMediaType(epub3Cover.mediaType, path: normalized) {
                    resolvedCoverPath = normalized
                }
            }
        }
        if resolvedCoverPath == nil,
           let coverID = opf.coverMetaID,
           let coverItem = manifestByID[coverID]
        {
            let path = Self.resolveRelativePath(coverItem.href, relativeTo: opfPath).path
            if let entry = Self.lookupEntry(path: path, byPath: byPath, byLowerPath: byLowerPath) {
                let normalized = Self.normalizePath(entry.path)
                if Self.isImageMediaType(coverItem.mediaType, path: normalized) {
                    resolvedCoverPath = normalized
                } else if Self.isHTMLMediaType(coverItem.mediaType, path: normalized),
                          let htmlData = try? Self.extractEntry(
                              path: normalized,
                              archive: archive,
                              byPath: byPath,
                              byLowerPath: byLowerPath,
                              maxBytes: Self.maxResourceBytes
                          )
                {
                    for href in CoverHTMLImageExtractor.extractImageHrefs(from: htmlData) {
                        let candidate = Self.resolveRelativePath(href, relativeTo: normalized).path
                        guard let imageEntry = Self.lookupEntry(
                            path: candidate,
                            byPath: byPath,
                            byLowerPath: byLowerPath
                        ) else {
                            continue
                        }
                        let normalizedImage = Self.normalizePath(imageEntry.path)
                        let manifestMediaType = manifestMediaTypeByPath[normalizedImage]
                            ?? manifestMediaTypeByLowerPath[normalizedImage.lowercased()]
                            ?? ""
                        if Self.isImageMediaType(manifestMediaType, path: normalizedImage) {
                            resolvedCoverPath = normalizedImage
                            break
                        }
                    }
                }
            }
        }
        if resolvedCoverPath == nil,
           let heuristicCover = opf.manifest.first(where: {
               $0.mediaType.lowercased().hasPrefix("image/")
                   && ($0.id.lowercased().contains("cover") || $0.href.lowercased().contains("cover"))
           })
        {
            let path = Self.resolveRelativePath(heuristicCover.href, relativeTo: opfPath).path
            if let entry = Self.lookupEntry(path: path, byPath: byPath, byLowerPath: byLowerPath) {
                resolvedCoverPath = Self.normalizePath(entry.path)
            }
        }

        // 4. Parse Table of Contents (EPUB 3 nav document -> EPUB 2 NCX -> spine fallback).
        var tocItems: [EPUBTOCItem] = []

        if let navItem = opf.manifest.first(where: { $0.properties.contains("nav") }) {
            let navPath = Self.resolveRelativePath(navItem.href, relativeTo: opfPath).path
            if let navData = try Self.extractContentsFile(
                path: navPath,
                archive: archive,
                byPath: byPath,
                byLowerPath: byLowerPath,
                maxBytes: Self.maxResourceBytes
            ) {
                let rawNav = EPUB3NavTOCParser.parse(data: navData)
                tocItems = Self.resolveTOCItems(
                    rawNav,
                    basePath: navPath,
                    spineIndexByPath: idxByPath,
                    spineIndexByLowerPath: idxByLower
                )
            }
        }

        if tocItems.isEmpty {
            let ncxItem = opf.spineTOCID.flatMap { manifestByID[$0] }
                ?? opf.manifest.first(where: {
                    $0.mediaType.lowercased() == "application/x-dtbncx+xml"
                        || $0.href.lowercased().hasSuffix(".ncx")
                })
            if let ncxItem {
                let ncxPath = Self.resolveRelativePath(ncxItem.href, relativeTo: opfPath).path
                if let ncxData = try Self.extractContentsFile(
                    path: ncxPath,
                    archive: archive,
                    byPath: byPath,
                    byLowerPath: byLowerPath,
                    maxBytes: Self.maxPackageDocumentBytes
                ) {
                    let rawNCX = EPUB2NCXParser.parse(data: ncxData)
                    tocItems = Self.resolveTOCItems(
                        rawNCX,
                        basePath: ncxPath,
                        spineIndexByPath: idxByPath,
                        spineIndexByLowerPath: idxByLower
                    )
                }
            }
        }

        if tocItems.isEmpty {
            tocItems = spineItems.map { item in
                EPUBTOCItem(
                    id: "spine-\(item.index)",
                    title: "Chapter \(item.index + 1)",
                    href: item.path,
                    fragment: nil,
                    spineIndex: item.index,
                    level: 0
                )
            }
        }

        // 5. Compute cumulative uncompressed byte weights for smooth book-wide percentage progress.
        var cumulative: [Double] = []
        cumulative.reserveCapacity(spineItems.count + 1)
        var running = 0.0
        cumulative.append(0.0)
        for item in spineItems {
            running += Double(max(item.uncompressedSize, 1))
            cumulative.append(running)
        }

        let fallbackTitle = fileURL.deletingPathExtension().lastPathComponent
        let resolvedTitle = opf.title.trimmingCharacters(in: .whitespacesAndNewlines)

        var cssPaths: [String] = []
        var seenCSSPaths: Set<String> = []
        for item in opf.manifest {
            let baseMime = item.mediaType
                .split(separator: ";", maxSplits: 1)
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            let resolved = Self.resolveRelativePath(item.href, relativeTo: opfPath).path
            if baseMime == "text/css" || resolved.lowercased().hasSuffix(".css"),
               let entry = Self.lookupEntry(path: resolved, byPath: byPath, byLowerPath: byLowerPath)
            {
                let normalized = Self.normalizePath(entry.path)
                if seenCSSPaths.insert(normalized).inserted {
                    cssPaths.append(normalized)
                }
            }
        }

        self.fileURL = fileURL
        self.metadata = EPUBMetadata(
            title: resolvedTitle.isEmpty ? fallbackTitle : resolvedTitle,
            authors: opf.authors,
            primaryAuthor: opf.primaryAuthor,
            language: opf.language,
            identifier: opf.identifier,
            pageProgressionDirection: opf.pageProgressionDirection,
            primaryWritingMode: opf.primaryWritingMode
        )
        self.spine = spineItems
        self.tableOfContents = tocItems
        self.coverImagePath = resolvedCoverPath
        self.stylesheetPaths = cssPaths
        self.spineIndexByPath = idxByPath
        self.spineIndexByLowerPath = idxByLower
        self.cumulativeWeights = cumulative
        self.totalWeight = max(running, 1.0)
        self.archive = archive
        self.entriesByPath = byPath
        self.entriesByLowerPath = byLowerPath
    }

    /// Reads raw bytes for any archive entry path (supports normalized, percent-encoded, and case-insensitive lookup).
    public func resourceData(forPath path: String) throws -> Data {
        let exactNormalized = Self.normalizePath(path)
        if let data = try Self.extractEntry(
            path: exactNormalized,
            archive: archive,
            byPath: entriesByPath,
            byLowerPath: entriesByLowerPath,
            maxBytes: Self.maxResourceBytes
        ) {
            return data
        }
        let decodedNormalized = Self.normalizePath(Self.percentDecode(path))
        if decodedNormalized != exactNormalized,
           let data = try Self.extractEntry(
               path: decodedNormalized,
               archive: archive,
               byPath: entriesByPath,
               byLowerPath: entriesByLowerPath,
               maxBytes: Self.maxResourceBytes
           )
        {
            return data
        }
        throw EPUBArchiveError.resourceNotFound(exactNormalized)
    }

    /// Extracts the EPUB's cover image bytes, if a cover image is declared in the package manifest.
    public func coverImageData() throws -> Data? {
        guard let coverImagePath else { return nil }
        return try resourceData(forPath: coverImagePath)
    }

    /// Tri-state Japanese hint derived synchronously from OPF `dc:language` metadata.
    public nonisolated var metadataJapaneseHint: Bool? {
        EPUBJapaneseDetector.metadataHint(forLanguage: metadata.language)
    }

    /// Tri-state vertical-writing hint derived synchronously from OPF `page-progression-direction`
    /// and `primary-writing-mode` metadata.
    public nonisolated var metadataVerticalHint: Bool? {
        EPUBJapaneseDetector.metadataVerticalHint(
            pageProgression: metadata.pageProgressionDirection,
            primaryWritingMode: metadata.primaryWritingMode
        )
    }

    /// Detects whether this EPUB declares vertical (`vertical-rl`) layout, fast-pathing OPF
    /// `page-progression-direction` / `primary-writing-mode` metadata and otherwise inspecting
    /// stylesheets linked (or `@import`ed) by sampled prose spine HTML/XHTML documents (falling
    /// back to manifest CSS only when no stylesheets are linked).
    public func detectPrefersVerticalWriting() async -> Bool {
        if let hint = metadataVerticalHint {
            return hint
        }

        var proseSamples: [(path: String, html: String)] = []
        var fallbackSamples: [(path: String, html: String)] = []
        var inspectedItems = 0
        for item in spine where item.linear && EPUBTextExtractor.isSearchableMediaType(item.mediaType) {
            guard inspectedItems < Self.japaneseSampleMaxInspectedItems,
                  proseSamples.count < Self.japaneseSampleMaxItems
            else {
                break
            }
            inspectedItems += 1

            guard let data = try? resourceData(forPath: item.path),
                  let html = EPUBJapaneseDetector.decodeDocumentText(data)
            else {
                continue
            }
            if let text = EPUBTextExtractor.extractVisibleText(from: data, mediaType: item.mediaType),
               text.contains(where: { !$0.isWhitespace })
            {
                proseSamples.append((path: item.path, html: html))
            } else if fallbackSamples.count < Self.japaneseSampleMaxItems {
                fallbackSamples.append((path: item.path, html: html))
            }
        }

        let chosenSamples = proseSamples.isEmpty ? fallbackSamples : proseSamples
        var linkedQueue: [(path: String, depth: Int)] = []
        var seenCSSPaths: Set<String> = []
        for sample in chosenSamples {
            for href in EPUBJapaneseDetector.extractLinkedStylesheetHrefs(from: sample.html) {
                let resolved = Self.resolveRelativePath(href, relativeTo: sample.path).path
                if seenCSSPaths.insert(resolved.lowercased()).inserted {
                    linkedQueue.append((path: resolved, depth: 0))
                }
            }
        }

        if linkedQueue.isEmpty {
            for path in stylesheetPaths.prefix(Self.verticalCSSMaxFiles) {
                if seenCSSPaths.insert(path.lowercased()).inserted {
                    linkedQueue.append((path: path, depth: 0))
                }
            }
        }

        var cssTexts: [String] = []
        var queueIndex = 0
        while queueIndex < linkedQueue.count && cssTexts.count < Self.verticalCSSMaxFiles {
            let entry = linkedQueue[queueIndex]
            queueIndex += 1
            guard let data = try? resourceData(forPath: entry.path),
                  data.count <= Self.verticalCSSMaxBytes,
                  let text = EPUBJapaneseDetector.decodeDocumentText(data)
            else {
                continue
            }
            cssTexts.append(text)
            if entry.depth < 2 {
                for importHref in EPUBJapaneseDetector.extractCSSImportHrefs(from: text) {
                    let resolved = Self.resolveRelativePath(importHref, relativeTo: entry.path).path
                    if seenCSSPaths.insert(resolved.lowercased()).inserted {
                        linkedQueue.append((path: resolved, depth: entry.depth + 1))
                    }
                }
            }
        }

        return EPUBJapaneseDetector.declaresVerticalWriting(
            cssTexts: cssTexts,
            htmlSamples: chosenSamples.map(\.html)
        )
    }

    /// Detects whether this EPUB is Japanese, fast-pathing `metadataJapaneseHint` when definitive
    /// and otherwise sampling up to 5 non-empty linear searchable spine items (inspecting at most 20 items
    /// or 4,000 alphabetic letters).
    public func detectIsJapanese() async -> Bool {
        if let hint = metadataJapaneseHint {
            return hint
        }

        var sampledText = ""
        var sampledLetters = 0
        var sampledItems = 0
        var inspectedItems = 0

        for item in spine where item.linear && EPUBTextExtractor.isSearchableMediaType(item.mediaType) {
            guard inspectedItems < Self.japaneseSampleMaxInspectedItems,
                  sampledItems < Self.japaneseSampleMaxItems,
                  sampledLetters < Self.japaneseSampleMaxLetters
            else {
                break
            }
            inspectedItems += 1

            guard let data = try? resourceData(forPath: item.path),
                  let text = EPUBTextExtractor.extractVisibleText(from: data, mediaType: item.mediaType),
                  text.contains(where: { !$0.isWhitespace })
            else {
                continue
            }

            sampledItems += 1
            if !sampledText.isEmpty {
                sampledText.append("\n")
            }
            sampledText.append(text)
            sampledLetters += EPUBJapaneseDetector.letterCount(in: text)
        }

        return EPUBJapaneseDetector.isJapaneseText(sampledText)
    }

    /// Returns the 0-based spine index matching `path`, if present.
    public nonisolated func spineIndex(forPath path: String) -> Int? {
        let exactNormalized = Self.normalizePath(path)
        if let idx = spineIndexByPath[exactNormalized] ?? spineIndexByLowerPath[exactNormalized.lowercased()] {
            return idx
        }
        let decodedNormalized = Self.normalizePath(Self.percentDecode(path))
        guard decodedNormalized != exactNormalized else { return nil }
        return spineIndexByPath[decodedNormalized] ?? spineIndexByLowerPath[decodedNormalized.lowercased()]
    }

    /// Resolves a relative `href` (such as `../Styles/main.css` or `ch2.xhtml#note1`) against `basePath`.
    public nonisolated func resolveRelativePath(_ href: String, relativeTo basePath: String) -> (path: String, fragment: String?) {
        Self.resolveRelativePath(href, relativeTo: basePath)
    }

    /// Returns the best matching TOC chapter title for a given spine index.
    public nonisolated func chapterTitle(forSpineIndex index: Int) -> String? {
        guard spine.indices.contains(index) else { return nil }
        if let exact = tableOfContents.first(where: { $0.spineIndex == index && $0.fragment == nil }) {
            return exact.title
        }
        if let anyExact = tableOfContents.first(where: { $0.spineIndex == index }) {
            return anyExact.title
        }
        if let preceding = tableOfContents.last(where: { ($0.spineIndex ?? Int.max) < index }) {
            return preceding.title
        }
        return nil
    }

    /// Maps `(chapterIndex, chapterProgress)` into an overall weighted book progress in `0.0...1.0`.
    public nonisolated func bookProgress(chapterIndex: Int, chapterProgress: Double) -> Double {
        guard !spine.isEmpty else { return 0 }
        let clampedIndex = min(max(chapterIndex, 0), spine.count - 1)
        let clampedFraction = Self.finiteClamp(chapterProgress, min: 0.0, max: 1.0, fallback: 0.0)
        let start = cumulativeWeights[clampedIndex]
        let end = cumulativeWeights[clampedIndex + 1]
        let position = start + (end - start) * clampedFraction
        return Self.finiteClamp(position / totalWeight, min: 0.0, max: 1.0, fallback: 0.0)
    }

    /// Maps an overall book progress in `0.0...1.0` back into `(chapterIndex, chapterProgress)`.
    public nonisolated func location(forBookProgress progress: Double) -> (chapterIndex: Int, chapterProgress: Double) {
        guard !spine.isEmpty else { return (0, 0) }
        let clamped = Self.finiteClamp(progress, min: 0.0, max: 1.0, fallback: 0.0)
        if clamped >= 1.0 {
            return (spine.count - 1, 1.0)
        }
        let target = clamped * totalWeight
        for index in 0..<spine.count {
            let start = cumulativeWeights[index]
            let end = cumulativeWeights[index + 1]
            // Compare in normalized space with strict `<` so exact chapter-start boundaries
            // produced by `bookProgress(chapterIndex: k, chapterProgress: 0)` land on `(k, 0.0)`.
            if clamped < end / totalWeight || index == spine.count - 1 {
                if clamped <= start / totalWeight {
                    return (index, 0.0)
                }
                let span = max(end - start, 1.0)
                let fraction = Self.finiteClamp((target - start) / span, min: 0.0, max: 1.0, fallback: 0.0)
                return (index, fraction)
            }
        }
        return (spine.count - 1, 1.0)
    }

    private nonisolated static func finiteClamp(
        _ value: Double,
        min lo: Double,
        max hi: Double,
        fallback: Double
    ) -> Double {
        value.isFinite ? min(max(value, lo), hi) : fallback
    }

    /// Infers a standard MIME type from an archive entry's file extension.
    public nonisolated static func mimeType(forPath path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "xhtml", "xht": return "application/xhtml+xml"
        case "html", "htm": return "text/html"
        case "css": return "text/css"
        case "js", "mjs": return "application/javascript"
        case "svg", "svgz": return "image/svg+xml"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "xml", "opf": return "application/xml"
        case "ncx": return "application/x-dtbncx+xml"
        default: return "application/octet-stream"
        }
    }

    // MARK: - Path & Extraction Helpers

    private nonisolated static func normalizedMediaType(_ raw: String) -> String {
        raw.split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
    }

    private nonisolated static func isImageMediaType(_ mediaType: String, path: String) -> Bool {
        let base = normalizedMediaType(mediaType)
        let effective = base.isEmpty ? mimeType(forPath: path).lowercased() : base
        return effective.hasPrefix("image/")
    }

    private nonisolated static func isHTMLMediaType(_ mediaType: String, path: String) -> Bool {
        let base = normalizedMediaType(mediaType)
        let effective = base.isEmpty ? mimeType(forPath: path).lowercased() : base
        return effective == "application/xhtml+xml" || effective == "text/html"
    }

    private nonisolated static func resolveRelativePath(
        _ href: String,
        relativeTo basePath: String
    ) -> (path: String, fragment: String?) {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutQuery: String
        let fragment: String?
        if let hashIndex = trimmed.firstIndex(of: "#") {
            let beforeHash = String(trimmed[..<hashIndex])
            let rawFrag = String(trimmed[trimmed.index(after: hashIndex)...])
            fragment = rawFrag.isEmpty ? nil : percentDecode(rawFrag)
            withoutQuery = stripQuery(beforeHash)
        } else {
            fragment = nil
            withoutQuery = stripQuery(trimmed)
        }

        let decodedTarget = percentDecode(withoutQuery)
        if decodedTarget.isEmpty {
            return (normalizePath(basePath), fragment)
        }
        if decodedTarget.hasPrefix("/") {
            return (normalizePath(decodedTarget), fragment)
        }

        let normalizedBase = normalizePath(basePath)
        let baseDir: String
        if let slashIndex = normalizedBase.lastIndex(of: "/") {
            baseDir = String(normalizedBase[..<slashIndex])
        } else {
            baseDir = ""
        }
        let combined = baseDir.isEmpty ? decodedTarget : "\(baseDir)/\(decodedTarget)"
        return (normalizePath(combined), fragment)
    }

    private nonisolated static func stripQuery(_ raw: String) -> String {
        if let qIndex = raw.firstIndex(of: "?") {
            return String(raw[..<qIndex])
        }
        return raw
    }

    private nonisolated static func percentDecode(_ raw: String) -> String {
        raw.removingPercentEncoding ?? raw
    }

    private nonisolated static func normalizePath(_ raw: String) -> String {
        let cleaned = raw.replacingOccurrences(of: "\\", with: "/")
        var stack: [String] = []
        for component in cleaned.split(separator: "/") {
            if component.isEmpty || component == "." {
                continue
            }
            if component == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                }
            } else {
                stack.append(String(component))
            }
        }
        return stack.joined(separator: "/")
    }

    private nonisolated static func lookupEntry(
        path: String,
        byPath: [String: ArchiveItem],
        byLowerPath: [String: ArchiveItem]
    ) -> ArchiveItem? {
        let normalized = normalizePath(path)
        if let exact = byPath[normalized] {
            return exact
        }
        let decoded = normalizePath(percentDecode(normalized))
        if let exactDecoded = byPath[decoded] {
            return exactDecoded
        }
        return byLowerPath[decoded.lowercased()]
    }

    private nonisolated static func extractEntry(
        path: String,
        archive: Archive,
        byPath: [String: ArchiveItem],
        byLowerPath: [String: ArchiveItem],
        maxBytes: UInt64
    ) throws -> Data? {
        guard let entry = lookupEntry(path: path, byPath: byPath, byLowerPath: byLowerPath)?.entry else {
            return nil
        }
        guard entry.uncompressedSize <= maxBytes else {
            throw EPUBArchiveError.invalidEPUB("\(path) is larger than \(maxBytes) bytes.")
        }
        var data = Data()
        if entry.uncompressedSize > 0 {
            let capped = min(entry.uncompressedSize, maxPreallocationBytes)
            data.reserveCapacity(Int(capped))
        }
        _ = try archive.extract(entry) { chunk in
            // The declared size is the archive's own claim, and the inflater hands over whatever the
            // compressed bytes hold, so the limit is held against what has arrived as well.
            guard UInt64(data.count) + UInt64(chunk.count) <= maxBytes else {
                throw EPUBArchiveError.invalidEPUB("\(path) inflates to more than \(maxBytes) bytes.")
            }
            data.append(chunk)
        }
        return data
    }

    /// As `extractEntry`, but a file over the limit counts as one the book has not got: the next contents file, or the
    /// reading order, stands in for it.
    private nonisolated static func extractContentsFile(
        path: String,
        archive: Archive,
        byPath: [String: ArchiveItem],
        byLowerPath: [String: ArchiveItem],
        maxBytes: UInt64
    ) throws -> Data? {
        do {
            return try extractEntry(
                path: path, archive: archive, byPath: byPath, byLowerPath: byLowerPath, maxBytes: maxBytes
            )
        } catch EPUBArchiveError.invalidEPUB {
            return nil
        }
    }

    private nonisolated static func resolveTOCItems(
        _ rawItems: [RawTOCEntry],
        basePath: String,
        spineIndexByPath: [String: Int],
        spineIndexByLowerPath: [String: Int]
    ) -> [EPUBTOCItem] {
        rawItems.enumerated().compactMap { offset, raw in
            let title = raw.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            let resolved = resolveRelativePath(raw.href, relativeTo: basePath)
            let spineIndex = spineIndexByPath[resolved.path] ?? spineIndexByLowerPath[resolved.path.lowercased()]
            return EPUBTOCItem(
                id: "toc-\(offset)-\(resolved.path)-\(resolved.fragment ?? "")",
                title: title,
                href: resolved.path,
                fragment: resolved.fragment,
                spineIndex: spineIndex,
                level: raw.level
            )
        }
    }
}

// MARK: - Internal XML Parsers

private struct RawTOCEntry {
    let title: String
    let href: String
    let level: Int
}

private struct OPFManifestItem {
    let id: String
    let href: String
    let mediaType: String
    let properties: Set<String>
}

private struct OPFSpineRef {
    let idref: String
    let linear: Bool
}

private struct ParsedOPF {
    var title: String = ""
    var authors: [String] = []
    var primaryAuthor: String?
    var language: String?
    var identifier: String?
    var coverMetaID: String?
    var spineTOCID: String?
    var pageProgressionDirection: EPUBPageProgressionDirection = .default
    var primaryWritingMode: String?
    var manifest: [OPFManifestItem] = []
    var spineRefs: [OPFSpineRef] = []
}

private final class ContainerXMLParser: NSObject, XMLParserDelegate {
    private var rootfilePath: String?

    static func parseRootfilePath(from data: Data) -> String? {
        let delegate = ContainerXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.rootfilePath
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = localName(of: elementName)
        if local == "rootfile", rootfilePath == nil, let fullPath = attributeDict["full-path"], !fullPath.isEmpty {
            rootfilePath = fullPath
        }
    }
}

private final class OPFPackageParser: NSObject, XMLParserDelegate {
    private struct CreatorEntry {
        let name: String
        let id: String?
        let roleAttr: String?
    }

    private var result = ParsedOPF()
    private var currentElement: String?
    private var currentText = ""
    private var currentCreatorID: String?
    private var currentCreatorRoleAttr: String?
    private var currentMetaRefinedID: String?
    private var creators: [CreatorEntry] = []
    private var autRefinedIDs: Set<String> = []

    static func parse(data: Data) -> ParsedOPF {
        let delegate = OPFPackageParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        delegate.resolvePrimaryAuthor()
        return delegate.result
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = localName(of: elementName)
        switch local {
        case "creator":
            currentElement = local
            currentText = ""
            let rawID = attributeDict["id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            currentCreatorID = (rawID?.isEmpty == false) ? rawID : nil
            currentCreatorRoleAttr = Self.roleAttributeValue(in: attributeDict)
        case "title", "language", "identifier":
            currentElement = local
            currentText = ""
        case "meta":
            let nameLower = attributeDict["name"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if nameLower == "cover",
               let content = attributeDict["content"],
               !content.isEmpty
            {
                result.coverMetaID = content
            } else if nameLower == "primary-writing-mode",
                      let content = attributeDict["content"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !content.isEmpty,
                      result.primaryWritingMode == nil
            {
                result.primaryWritingMode = content
            } else if let propLower = attributeDict["property"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                let refines = attributeDict["refines"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if (propLower == "primary-writing-mode" || propLower == "rendition:writing-mode"),
                   refines.isEmpty
                {
                    currentElement = "meta-primary-writing-mode"
                    currentText = ""
                } else if propLower == "role", refines.hasPrefix("#") {
                    let refinedID = String(refines.dropFirst())
                    if !refinedID.isEmpty {
                        currentElement = "meta-role"
                        currentMetaRefinedID = refinedID
                        currentText = ""
                    }
                }
            }
        case "item":
            guard let id = attributeDict["id"], !id.isEmpty,
                  let href = attributeDict["href"], !href.isEmpty
            else { return }
            let mediaType = attributeDict["media-type"] ?? ""
            let propSet = Set(
                (attributeDict["properties"] ?? "")
                    .split(whereSeparator: \.isWhitespace)
                    .map(String.init)
            )
            result.manifest.append(
                OPFManifestItem(id: id, href: href, mediaType: mediaType, properties: propSet)
            )
        case "spine":
            result.spineTOCID = attributeDict["toc"]
            if let dirRaw = attributeDict["page-progression-direction"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            {
                result.pageProgressionDirection = EPUBPageProgressionDirection(rawValue: dirRaw) ?? .default
            }
        case "itemref":
            guard let idref = attributeDict["idref"], !idref.isEmpty else { return }
            let linear = attributeDict["linear"]?.lowercased() != "no"
            result.spineRefs.append(OPFSpineRef(idref: idref, linear: linear))
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentElement != nil {
            currentText += string
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) {
            self.parser(parser, foundCharacters: text)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = localName(of: elementName)
        let matchedPrimaryWritingMode = local == "meta" && currentElement == "meta-primary-writing-mode"
        let matchedMetaRole = local == "meta" && currentElement == "meta-role"
        guard local == currentElement || matchedPrimaryWritingMode || matchedMetaRole else { return }

        if matchedMetaRole {
            let roleValue = currentText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if roleValue == "aut", let refinedID = currentMetaRefinedID {
                autRefinedIDs.insert(refinedID)
            }
        } else if local == "creator" {
            let collapsed = collapseWhitespace(currentText)
            if !collapsed.isEmpty {
                result.authors.append(collapsed)
                creators.append(
                    CreatorEntry(
                        name: collapsed,
                        id: currentCreatorID,
                        roleAttr: currentCreatorRoleAttr
                    )
                )
            }
        } else {
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if matchedPrimaryWritingMode {
                    if result.primaryWritingMode == nil {
                        result.primaryWritingMode = trimmed
                    }
                } else {
                    switch local {
                    case "title":
                        if result.title.isEmpty {
                            result.title = trimmed
                        }
                    case "language":
                        if result.language == nil {
                            result.language = trimmed
                        }
                    case "identifier":
                        if result.identifier == nil {
                            result.identifier = trimmed
                        }
                    default:
                        break
                    }
                }
            }
        }
        currentElement = nil
        currentText = ""
        currentCreatorID = nil
        currentCreatorRoleAttr = nil
        currentMetaRefinedID = nil
    }

    private func resolvePrimaryAuthor() {
        if let autCreator = creators.first(where: { creator in
            if let roleAttr = creator.roleAttr, roleAttr.lowercased() == "aut" {
                return true
            }
            if let id = creator.id, autRefinedIDs.contains(id) {
                return true
            }
            return false
        }) {
            result.primaryAuthor = autCreator.name
        } else {
            result.primaryAuthor = creators.first?.name
        }
    }

    private static func roleAttributeValue(in attributes: [String: String]) -> String? {
        var firstRole: String?
        for (key, value) in attributes where localName(of: key) == "role" {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased() == "aut" {
                return trimmed
            }
            if firstRole == nil {
                firstRole = trimmed
            }
        }
        return firstRole
    }
}

private final class EPUB3NavTOCParser: NSObject, XMLParserDelegate {
    private var entries: [RawTOCEntry] = []
    private var insideTOCNav = false
    private var navDepth = 0
    private var olDepth = 0
    private var currentHref: String?
    private var currentTitle = ""
    private var insideAnchor = false
    private var didFail = false

    static func parse(data: Data) -> [RawTOCEntry] {
        let delegate = EPUB3NavTOCParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        let succeeded = parser.parse()
        guard succeeded, !delegate.didFail, parser.parserError == nil else {
            return []
        }
        return delegate.entries
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        didFail = true
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = localName(of: elementName)
        if local == "nav" {
            let epubType = attributeDict["epub:type"] ?? attributeDict["type"] ?? ""
            let tokens = epubType.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            if !insideTOCNav && tokens.contains("toc") {
                insideTOCNav = true
                navDepth = 1
                olDepth = 0
            } else if insideTOCNav {
                navDepth += 1
            }
            return
        }

        guard insideTOCNav else { return }
        switch local {
        case "ol":
            olDepth += 1
        case "a":
            if let href = attributeDict["href"], !href.isEmpty {
                currentHref = href
                currentTitle = ""
                insideAnchor = true
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideAnchor {
            currentTitle += string
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = localName(of: elementName)
        if local == "nav", insideTOCNav {
            navDepth -= 1
            if navDepth <= 0 {
                insideTOCNav = false
            }
            return
        }
        guard insideTOCNav else { return }
        switch local {
        case "ol":
            olDepth = max(0, olDepth - 1)
        case "a":
            if insideAnchor, let href = currentHref {
                let collapsed = collapseWhitespace(currentTitle)
                if !collapsed.isEmpty {
                    entries.append(RawTOCEntry(title: collapsed, href: href, level: max(0, olDepth - 1)))
                }
            }
            insideAnchor = false
            currentHref = nil
            currentTitle = ""
        default:
            break
        }
    }
}

private final class EPUB2NCXParser: NSObject, XMLParserDelegate {
    private struct PendingNavPoint {
        var title: String = ""
        var href: String?
        let level: Int
        let insertIndex: Int
    }

    private var entries: [RawTOCEntry?] = []
    private var stack: [PendingNavPoint] = []
    private var insideNavLabel = false
    private var insideText = false
    private var textBuffer = ""
    private var didFail = false

    static func parse(data: Data) -> [RawTOCEntry] {
        let delegate = EPUB2NCXParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        let succeeded = parser.parse()
        guard succeeded, !delegate.didFail, parser.parserError == nil else {
            return []
        }
        return delegate.entries.compactMap { $0 }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        didFail = true
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = localName(of: elementName)
        switch local {
        case "navpoint":
            let level = stack.count
            let idx = entries.count
            entries.append(nil)
            stack.append(PendingNavPoint(level: level, insertIndex: idx))
        case "navlabel":
            insideNavLabel = true
        case "text":
            if insideNavLabel {
                insideText = true
                textBuffer = ""
            }
        case "content":
            if !stack.isEmpty, let src = attributeDict["src"], !src.isEmpty {
                stack[stack.count - 1].href = src
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideText {
            textBuffer += string
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = localName(of: elementName)
        switch local {
        case "text":
            if insideText, !stack.isEmpty {
                let collapsed = collapseWhitespace(textBuffer)
                if !collapsed.isEmpty && stack[stack.count - 1].title.isEmpty {
                    stack[stack.count - 1].title = collapsed
                }
            }
            insideText = false
            textBuffer = ""
        case "navlabel":
            insideNavLabel = false
        case "navpoint":
            if let finished = stack.popLast(),
               let href = finished.href,
               !finished.title.isEmpty
            {
                entries[finished.insertIndex] = RawTOCEntry(
                    title: finished.title,
                    href: href,
                    level: finished.level
                )
            }
        default:
            break
        }
    }
}

private final class CoverHTMLImageExtractor: NSObject, XMLParserDelegate {
    private var hrefs: [String] = []
    private var didFail = false

    static func extractImageHrefs(from data: Data) -> [String] {
        let delegate = CoverHTMLImageExtractor()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        let succeeded = parser.parse()
        if succeeded, !delegate.didFail, parser.parserError == nil, !delegate.hrefs.isEmpty {
            return delegate.hrefs
        }
        guard let html = EPUBJapaneseDetector.decodeDocumentText(data) else {
            return delegate.hrefs
        }
        let fallback = extractImageHrefsFallback(from: html)
        return fallback.isEmpty ? delegate.hrefs : fallback
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        didFail = true
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = localName(of: elementName)
        switch local {
        case "img":
            if let raw = attributeValue(named: "src", in: attributeDict),
               let cleaned = Self.sanitizeLocalHref(raw)
            {
                hrefs.append(cleaned)
            }
        case "image":
            if let raw = attributeValue(named: "href", in: attributeDict),
               let cleaned = Self.sanitizeLocalHref(raw)
            {
                hrefs.append(cleaned)
            }
        default:
            break
        }
    }

    private func attributeValue(named targetLocalName: String, in attributes: [String: String]) -> String? {
        for (key, value) in attributes where localName(of: key) == targetLocalName {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func sanitizeLocalHref(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://")
            || lower.hasPrefix("https://")
            || lower.hasPrefix("data:")
            || lower.hasPrefix("javascript:")
            || lower.hasPrefix("mailto:")
        {
            return nil
        }
        return trimmed
    }

    private static let commentRegex = try? NSRegularExpression(pattern: "<!--[\\s\\S]*?-->")
    private static let imageTagRegex = try? NSRegularExpression(
        pattern: "<(?:[a-zA-Z0-9_-]+:)?(img|image)\\b([^>]*)>",
        options: [.caseInsensitive]
    )
    private static let attrRegex = try? NSRegularExpression(
        pattern: "(?:^|[\\s/])([a-zA-Z0-9_:-]+)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'=<>`]+))",
        options: []
    )

    private static func extractImageHrefsFallback(from html: String) -> [String] {
        let stripped: String
        if let commentRegex {
            let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
            stripped = commentRegex.stringByReplacingMatches(in: html, range: fullRange, withTemplate: "")
        } else {
            stripped = html
        }
        guard let imageTagRegex, let attrRegex else { return [] }
        var results: [String] = []
        let nsStripped = stripped as NSString
        let fullRange = NSRange(location: 0, length: nsStripped.length)
        for match in imageTagRegex.matches(in: stripped, range: fullRange) {
            guard match.numberOfRanges >= 3 else { continue }
            let tagName = nsStripped.substring(with: match.range(at: 1)).lowercased()
            let attrsText = nsStripped.substring(with: match.range(at: 2))
            let targetAttr = tagName == "img" ? "src" : "href"
            let nsAttrs = attrsText as NSString
            let attrMatches = attrRegex.matches(in: attrsText, range: NSRange(location: 0, length: nsAttrs.length))
            for attrMatch in attrMatches {
                guard attrMatch.numberOfRanges >= 5 else { continue }
                let attrName = nsAttrs.substring(with: attrMatch.range(at: 1))
                guard localName(of: attrName) == targetAttr else { continue }
                let valueRange: NSRange
                if attrMatch.range(at: 2).location != NSNotFound {
                    valueRange = attrMatch.range(at: 2)
                } else if attrMatch.range(at: 3).location != NSNotFound {
                    valueRange = attrMatch.range(at: 3)
                } else if attrMatch.range(at: 4).location != NSNotFound {
                    valueRange = attrMatch.range(at: 4)
                } else {
                    continue
                }
                let rawValue = unescapeBasicXMLEntities(nsAttrs.substring(with: valueRange))
                if let cleaned = sanitizeLocalHref(rawValue) {
                    results.append(cleaned)
                    break
                }
            }
        }
        return results
    }

    private static func unescapeBasicXMLEntities(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }
}

private func localName(of elementName: String) -> String {
    if let colon = elementName.lastIndex(of: ":") {
        return String(elementName[elementName.index(after: colon)...]).lowercased()
    }
    return elementName.lowercased()
}

private func collapseWhitespace(_ raw: String) -> String {
    raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}
