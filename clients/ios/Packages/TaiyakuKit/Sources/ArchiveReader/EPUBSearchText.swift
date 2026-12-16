import Foundation

/// A text string alongside its case- and compatibility-folded form and per-UTF-16-unit
/// mappings back to UTF-16 offset bounds in `original`.
public struct EPUBFoldedText: Sendable, Equatable {
    public let original: String
    public let folded: String
    public let utf16StartMap: [Int]
    public let utf16EndMap: [Int]

    public init(
        original: String,
        folded: String,
        utf16StartMap: [Int],
        utf16EndMap: [Int]
    ) {
        self.original = original
        self.folded = folded
        self.utf16StartMap = utf16StartMap
        self.utf16EndMap = utf16EndMap
    }

    /// Maps a UTF-16 range within `folded` back to the enclosing UTF-16 range in `original`.
    public func originalUTF16Range(forFoldedUTF16Range range: Range<Int>) -> Range<Int> {
        guard !utf16StartMap.isEmpty, !utf16EndMap.isEmpty else {
            return 0..<0
        }
        let count = min(utf16StartMap.count, utf16EndMap.count)
        let lower = max(0, min(range.lowerBound, count))
        let upper = max(lower, min(range.upperBound, count))
        if lower == upper {
            if lower < count {
                let offset = utf16StartMap[lower]
                return offset..<offset
            }
            let endOffset = utf16EndMap[count - 1]
            return endOffset..<endOffset
        }
        return utf16StartMap[lower]..<utf16EndMap[upper - 1]
    }
}

/// Query searchability, whitespace normalization, and NFKC/case-folding rules shared
/// across EPUB indexing, query matching, and highlight range mapping.
public enum EPUBSearchQueryRules {
    /// Returns `true` when `rawQuery` meets the minimum length/content rules for in-book search:
    /// at least one CJK letter scalar, or at least two non-whitespace Unicode scalars after
    /// normalization and folding.
    public static func isSearchable(_ rawQuery: String) -> Bool {
        let normalized = normalizeQueryWhitespace(rawQuery)
        guard !normalized.isEmpty else {
            return false
        }
        let folded = fold(normalized).folded
        var nonWhitespaceScalars = 0
        for scalar in folded.unicodeScalars {
            if isCJKLetter(scalar) {
                return true
            }
            if !scalar.properties.isWhitespace {
                nonWhitespaceScalars += 1
            }
        }
        return nonWhitespaceScalars >= 2
    }

    /// Collapses runs of whitespace to a single ASCII space and trims leading/trailing whitespace.
    public static func normalizeQueryWhitespace(_ rawQuery: String) -> String {
        rawQuery.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Folds `text` using variation-selector stripping, NFKC, lowercasing, and special
    /// case-folding replacements (`ß` -> `ss`, `ς` -> `σ`, `ı` -> `i`, `i\u{0307}` -> `i`),
    /// recording original UTF-16 cluster bounds for each UTF-16 code unit of `folded`.
    public static func fold(_ text: String) -> EPUBFoldedText {
        var folded = ""
        folded.reserveCapacity(text.utf8.count)
        var startMap: [Int] = []
        startMap.reserveCapacity(text.utf16.count)
        var endMap: [Int] = []
        endMap.reserveCapacity(text.utf16.count)

        var originalUTF16Offset = 0
        var lastSegmentOriginalStart = 0
        var lastSegmentFoldedUTF16Count = 0

        for character in text {
            let start = originalUTF16Offset
            let clusterUTF16Count = character.utf16.count
            let end = start + clusterUTF16Count
            originalUTF16Offset = end

            if let ascii = character.asciiValue {
                let lowerByte = (ascii >= 0x41 && ascii <= 0x5A) ? (ascii &+ 32) : ascii
                folded.unicodeScalars.append(UnicodeScalar(lowerByte))
                startMap.append(start)
                endMap.append(end)
                lastSegmentOriginalStart = start
                lastSegmentFoldedUTF16Count = 1
                continue
            }

            let clusterString: String
            if character.unicodeScalars.contains(where: isVariationSelector) {
                let filtered = character.unicodeScalars.lazy.filter { !isVariationSelector($0) }
                clusterString = String(String.UnicodeScalarView(filtered))
                guard !clusterString.isEmpty else {
                    continue
                }
            } else {
                clusterString = String(character)
            }

            let piece = foldClusterString(clusterString)
            guard !piece.isEmpty else {
                continue
            }

            if lastSegmentFoldedUTF16Count > 0, startsWithCombiningMark(piece) {
                let prevStart = folded.utf16.index(folded.utf16.endIndex, offsetBy: -lastSegmentFoldedUTF16Count)
                let prevPiece = String(folded[prevStart...])
                folded.removeSubrange(prevStart...)
                startMap.removeLast(lastSegmentFoldedUTF16Count)
                endMap.removeLast(lastSegmentFoldedUTF16Count)

                let merged = foldClusterString(prevPiece + piece)
                let mergedUTF16Count = merged.utf16.count
                folded.append(merged)
                for _ in 0..<mergedUTF16Count {
                    startMap.append(lastSegmentOriginalStart)
                    endMap.append(end)
                }
                lastSegmentFoldedUTF16Count = mergedUTF16Count
            } else {
                let pieceUTF16Count = piece.utf16.count
                folded.append(piece)
                for _ in 0..<pieceUTF16Count {
                    startMap.append(start)
                    endMap.append(end)
                }
                lastSegmentOriginalStart = start
                lastSegmentFoldedUTF16Count = pieceUTF16Count
            }
        }

        return EPUBFoldedText(
            original: text,
            folded: folded,
            utf16StartMap: startMap,
            utf16EndMap: endMap
        )
    }

    private static func startsWithCombiningMark(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first else {
            return false
        }
        switch first.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return false
        }
    }

    /// Returns `true` if `scalar` is a Han, Hiragana, Katakana, Hangul, or Bopomofo letter.
    public static func isCJKLetter(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        // Han (CJK Unified Ideographs + Extensions + Compatibility Ideographs)
        case 0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0x20000...0x2EBEF,
             0x30000...0x323AF:
            return true
        // Hiragana
        case 0x3041...0x3096,
             0x309F:
            return true
        // Katakana (including Phonetic Extensions and Halfwidth Katakana letters)
        case 0x30A1...0x30FA,
             0x30FD...0x30FF,
             0x31F0...0x31FF,
             0xFF66...0xFF9F:
            return true
        // Hangul (Jamo, Compatibility Jamo, Syllables)
        case 0x1100...0x11FF,
             0x3130...0x318F,
             0xAC00...0xD7AF:
            return true
        // Bopomofo
        case 0x3100...0x312F,
             0x31A0...0x31BF:
            return true
        default:
            return false
        }
    }

    private static func isVariationSelector(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0xFE00...0xFE0F,
             0xE0100...0xE01EF:
            return true
        default:
            return false
        }
    }

    private static func foldClusterString(_ cluster: String) -> String {
        let result = cluster
            .precomposedStringWithCompatibilityMapping
            .precomposedStringWithCanonicalMapping
            .lowercased()

        let needsReplacement = result.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x00DF, 0x03C2, 0x0131, 0x0307:
                return true
            default:
                return false
            }
        }
        guard needsReplacement else {
            return result
        }

        var output = ""
        output.unicodeScalars.reserveCapacity(result.unicodeScalars.count)
        let scalars = result.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            let nextIndex = scalars.index(after: index)
            switch scalar.value {
            case 0x00DF: // ß -> ss
                output.append("ss")
            case 0x03C2: // ς -> σ
                output.append("σ")
            case 0x0131: // ı -> i
                output.append("i")
            case 0x0069 where nextIndex < scalars.endIndex && scalars[nextIndex].value == 0x0307:
                // i\u{0307} -> i
                output.append("i")
                index = scalars.index(after: nextIndex)
                continue
            default:
                output.unicodeScalars.append(scalar)
            }
            index = nextIndex
        }
        return output
    }
}

/// Extracts normalized visible text from EPUB XHTML/HTML spine documents.
public enum EPUBTextExtractor {
    /// Returns `true` for XHTML/HTML media types whose contents should be indexed for text search.
    public static func isSearchableMediaType(_ mediaType: String) -> Bool {
        let base = mediaType
            .split(separator: ";", maxSplits: 1)
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
        return base == "application/xhtml+xml" || base == "text/html"
    }

    /// Decodes `data` (UTF-8, UTF-16, or ISO-Latin-1) and extracts visible text when `mediaType`
    /// is searchable; otherwise returns `nil`.
    public static func extractVisibleText(from data: Data, mediaType: String) -> String? {
        guard isSearchableMediaType(mediaType) else {
            return nil
        }
        guard !data.isEmpty else {
            return ""
        }
        let html = decodeHTMLData(data)
        return extractVisibleText(fromHTML: html)
    }

    /// Extracts visible text from XHTML or HTML markup, preferring strict `XMLParser` and falling
    /// back to a deterministic single-pass HTML5 scanner on malformed input.
    public static func extractVisibleText(fromHTML html: String) -> String {
        guard !html.isEmpty else {
            return ""
        }

        let markup = stripDoctype(html)
        if let xmlText = extractViaXMLParser(markup) {
            return xmlText
        }
        return extractViaHTMLFallback(markup)
    }

    // MARK: - Byte Decoding

    private static func decodeHTMLData(_ data: Data) -> String {
        let bytes = [UInt8](data.prefix(4))
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            if let utf8 = String(data: data.dropFirst(3), encoding: .utf8) {
                return utf8
            }
        }
        if bytes.count >= 2, (bytes[0] == 0xFE && bytes[1] == 0xFF) || (bytes[0] == 0xFF && bytes[1] == 0xFE) {
            if let utf16 = String(data: data, encoding: .utf16) {
                return utf16
            }
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }

    // MARK: - Strict XML Parser Path

    private static func extractViaXMLParser(_ html: String) -> String? {
        let xmlInput = stripLeadingXMLDeclaration(html)
        let data = Data(xmlInput.utf8)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        let delegate = XHTMLVisibleTextDelegate()
        parser.delegate = delegate
        guard parser.parse(), !delegate.didFail else {
            return nil
        }
        return delegate.result
    }

    private static func stripLeadingXMLDeclaration(_ html: String) -> String {
        var start = html.startIndex
        if start < html.endIndex, html[start] == "\u{FEFF}" {
            start = html.index(after: start)
        }
        while start < html.endIndex, html[start].isWhitespace {
            start = html.index(after: start)
        }
        guard html[start...].hasPrefix("<?xml") else {
            return html
        }
        let afterPrefix = html.index(start, offsetBy: 5)
        guard afterPrefix < html.endIndex,
              html[afterPrefix].isWhitespace || html[afterPrefix...].hasPrefix("?>")
        else {
            return html
        }
        guard let closeRange = html[afterPrefix...].range(of: "?>") else {
            return html
        }
        return String(html[closeRange.upperBound...])
    }

    /// Removes the DOCTYPE, internal subset included, ahead of both paths. With an XHTML 1.0/1.1
    /// DOCTYPE libxml2 skips an undeclared entity such as `&nbsp;` instead of failing, which drops the
    /// character; with no DOCTYPE the parse fails and the HTML scanner, which decodes the named
    /// entities, takes over. That scanner would misread a quotation mark in the subset's comments.
    private static func stripDoctype(_ html: String) -> String {
        // Only the prolog holds a DOCTYPE, and only comments and instructions can precede it there.
        var search = html.startIndex
        while let open = html[search...].firstIndex(of: "<") {
            if let end = endOfCommentOrInstruction(in: html, at: open) {
                search = end
                continue
            }
            guard html[open...].prefix(9).lowercased() == "<!doctype",
                  let end = endOfDoctype(in: html, from: html.index(open, offsetBy: 9))
            else {
                return html
            }
            return String(html[..<open]) + String(html[end...])
        }
        return html
    }

    /// The index past the ">" that closes a DOCTYPE, whose quoted strings and internal subset can
    /// hold others. A quotation mark in a comment or an instruction opens no string.
    private static func endOfDoctype(in html: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var quote: Character?
        var index = start
        while index < html.endIndex {
            let character = html[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if let end = endOfCommentOrInstruction(in: html, at: index) {
                index = end
                continue
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "[" {
                depth += 1
            } else if character == "]" {
                depth = max(0, depth - 1)
            } else if character == ">", depth == 0 {
                return html.index(after: index)
            }
            index = html.index(after: index)
        }
        return nil
    }

    /// The index past the comment or processing instruction that starts at `index`, or nil when
    /// neither does. One that is never closed runs to the end.
    private static func endOfCommentOrInstruction(in html: String, at index: String.Index) -> String.Index? {
        let rest = html[index...]
        for (open, close) in [("<!--", "-->"), ("<?", "?>")] where rest.hasPrefix(open) {
            return rest.dropFirst(open.count).range(of: close)?.upperBound ?? html.endIndex
        }
        return nil
    }

    // MARK: - Fallback HTML5 Scanner Path

    private static func extractViaHTMLFallback(_ html: String) -> String {
        var accumulator = VisibleTextAccumulator()
        var index = html.startIndex
        if index < html.endIndex, html[index] == "\u{FEFF}" {
            index = html.index(after: index)
        }

        while index < html.endIndex {
            if html[index] == "<" {
                let afterLT = html.index(after: index)
                guard afterLT < html.endIndex else {
                    accumulator.appendText("<")
                    break
                }

                // Comment: <!-- ... -->
                if html[index...].hasPrefix("<!--") {
                    let searchStart = html.index(index, offsetBy: 4)
                    if let endRange = html[searchStart...].range(of: "-->") {
                        index = endRange.upperBound
                    } else {
                        index = html.endIndex
                    }
                    continue
                }

                // CDATA: <![CDATA[ ... ]]>
                if html[index...].hasPrefix("<![CDATA[") {
                    let searchStart = html.index(index, offsetBy: 9)
                    if let endRange = html[searchStart...].range(of: "]]>") {
                        accumulator.appendText(String(html[searchStart..<endRange.lowerBound]))
                        index = endRange.upperBound
                    } else {
                        accumulator.appendText(String(html[searchStart...]))
                        index = html.endIndex
                    }
                    continue
                }

                // Declaration / processing instruction: <!...> or <?...>
                let nextChar = html[afterLT]
                if nextChar == "!" || nextChar == "?" {
                    if let tagEnd = scanTagEnd(in: html, from: afterLT) {
                        index = html.index(after: tagEnd)
                    } else {
                        index = html.endIndex
                    }
                    continue
                }

                // Closing or opening tag: </name...> or <name...>
                if isTagNameStart(nextChar) || nextChar == "/" {
                    if nextChar == "/" {
                        let nameStart = html.index(after: afterLT)
                        if nameStart < html.endIndex, isTagNameStart(html[nameStart]) {
                            let nameEnd = scanTagNameEnd(in: html, from: nameStart)
                            let tagName = localName(of: String(html[nameStart..<nameEnd]))
                            if let tagEnd = scanTagEnd(in: html, from: nameEnd) {
                                accumulator.endElement(tagName)
                                index = html.index(after: tagEnd)
                            } else {
                                index = html.endIndex
                            }
                            continue
                        }
                    } else {
                        let nameEnd = scanTagNameEnd(in: html, from: afterLT)
                        let tagName = localName(of: String(html[afterLT..<nameEnd]))
                        if let tagEnd = scanTagEnd(in: html, from: nameEnd) {
                            let isSelfClosing = isTagSelfClosing(in: html, nameEnd: nameEnd, tagEnd: tagEnd)
                            accumulator.startElement(tagName, isSelfClosing: isSelfClosing)
                            index = html.index(after: tagEnd)

                            if !isSelfClosing && (tagName == "script" || tagName == "style") {
                                if let closeEnd = scanRawTextClosingTag(tagName, in: html, from: index) {
                                    accumulator.endElement(tagName)
                                    index = closeEnd
                                } else {
                                    index = html.endIndex
                                }
                            }
                            continue
                        } else {
                            index = html.endIndex
                            continue
                        }
                    }
                }

                // Bare '<' not starting a tag (e.g. "1 < 2")
                accumulator.appendText("<")
                index = afterLT
                continue
            }

            // Text run up to next '<' (decoding '&...;' entities inline)
            var textBuffer = ""
            while index < html.endIndex, html[index] != "<" {
                if html[index] == "&" {
                    if let (decoded, nextIndex) = decodeEntity(in: html, from: index) {
                        textBuffer.append(decoded)
                        index = nextIndex
                    } else {
                        textBuffer.append("&")
                        index = html.index(after: index)
                    }
                } else {
                    let start = index
                    while index < html.endIndex, html[index] != "<", html[index] != "&" {
                        index = html.index(after: index)
                    }
                    textBuffer.append(contentsOf: html[start..<index])
                }
            }
            if !textBuffer.isEmpty {
                accumulator.appendText(textBuffer)
            }
        }

        return accumulator.result
    }

    private static func isTagNameStart(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else {
            return false
        }
        return (scalar.value >= 0x41 && scalar.value <= 0x5A)
            || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }

    private static func isTagNameContinuation(_ character: Character) -> Bool {
        if isTagNameStart(character) {
            return true
        }
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else {
            return false
        }
        return (scalar.value >= 0x30 && scalar.value <= 0x39)
            || scalar.value == 0x2D // '-'
            || scalar.value == 0x5F // '_'
            || scalar.value == 0x3A // ':'
            || scalar.value == 0x2E // '.'
    }

    private static func scanTagNameEnd(in html: String, from start: String.Index) -> String.Index {
        var idx = start
        while idx < html.endIndex, isTagNameContinuation(html[idx]) {
            idx = html.index(after: idx)
        }
        return idx
    }

    private static func scanTagEnd(in html: String, from start: String.Index) -> String.Index? {
        var idx = start
        var quote: Character?
        while idx < html.endIndex {
            let ch = html[idx]
            if let activeQuote = quote {
                if ch == activeQuote {
                    quote = nil
                }
            } else {
                if ch == "\"" || ch == "'" {
                    quote = ch
                } else if ch == ">" {
                    return idx
                }
            }
            idx = html.index(after: idx)
        }
        return nil
    }

    private static func isTagSelfClosing(
        in html: String,
        nameEnd: String.Index,
        tagEnd: String.Index
    ) -> Bool {
        var idx = tagEnd
        while idx > nameEnd {
            idx = html.index(before: idx)
            let ch = html[idx]
            if ch.isWhitespace {
                continue
            }
            return ch == "/"
        }
        return false
    }

    private static func scanRawTextClosingTag(
        _ tagName: String,
        in html: String,
        from start: String.Index
    ) -> String.Index? {
        var idx = start
        let needle = "</" + tagName
        while idx < html.endIndex {
            guard let candidate = html[idx...].range(of: needle, options: [.caseInsensitive]) else {
                return nil
            }
            let afterName = candidate.upperBound
            if afterName < html.endIndex {
                let ch = html[afterName]
                if ch == ">" {
                    return html.index(after: afterName)
                }
                if ch.isWhitespace || ch == "/" {
                    if let tagEnd = scanTagEnd(in: html, from: afterName) {
                        return html.index(after: tagEnd)
                    }
                    return nil
                }
            }
            idx = candidate.upperBound
        }
        return nil
    }

    private static func decodeEntity(in html: String, from ampIndex: String.Index) -> (String, String.Index)? {
        let start = html.index(after: ampIndex)
        guard start < html.endIndex else {
            return nil
        }

        // Scan up to 16 chars for ';' without crossing '<' or whitespace
        var cursor = start
        var steps = 0
        while cursor < html.endIndex && steps < 16 {
            let ch = html[cursor]
            if ch == ";" {
                let raw = String(html[start..<cursor])
                guard let decoded = resolveEntityBody(raw) else {
                    return nil
                }
                return (decoded, html.index(after: cursor))
            }
            if ch == "<" || ch == "&" || ch.isWhitespace {
                return nil
            }
            cursor = html.index(after: cursor)
            steps += 1
        }
        return nil
    }

    private static func resolveEntityBody(_ body: String) -> String? {
        guard !body.isEmpty else {
            return nil
        }
        if body.hasPrefix("#") {
            let numberPart = body.dropFirst()
            let codePoint: UInt32?
            if numberPart.hasPrefix("x") || numberPart.hasPrefix("X") {
                codePoint = UInt32(numberPart.dropFirst(), radix: 16)
            } else {
                codePoint = UInt32(numberPart, radix: 10)
            }
            guard let cp = codePoint else {
                return nil
            }
            if cp == 0 || cp > 0x10FFFF || (0xD800...0xDFFF).contains(cp) {
                return "\u{FFFD}"
            }
            if let mapped = windows1252NumericEntity(cp) {
                return mapped
            }
            return UnicodeScalar(cp).map { String($0) }
        }
        return namedEntities[body]
    }

    private static func windows1252NumericEntity(_ cp: UInt32) -> String? {
        switch cp {
        case 0x80: return "\u{20AC}"
        case 0x82: return "\u{201A}"
        case 0x83: return "\u{0192}"
        case 0x84: return "\u{201E}"
        case 0x85: return "\u{2026}"
        case 0x86: return "\u{2020}"
        case 0x87: return "\u{2021}"
        case 0x88: return "\u{02C6}"
        case 0x89: return "\u{2030}"
        case 0x8A: return "\u{0160}"
        case 0x8B: return "\u{2039}"
        case 0x8C: return "\u{0152}"
        case 0x8E: return "\u{017D}"
        case 0x91: return "\u{2018}"
        case 0x92: return "\u{2019}"
        case 0x93: return "\u{201C}"
        case 0x94: return "\u{201D}"
        case 0x95: return "\u{2022}"
        case 0x96: return "\u{2013}"
        case 0x97: return "\u{2014}"
        case 0x98: return "\u{02DC}"
        case 0x99: return "\u{2122}"
        case 0x9A: return "\u{0161}"
        case 0x9B: return "\u{203A}"
        case 0x9C: return "\u{0153}"
        case 0x9E: return "\u{017E}"
        case 0x9F: return "\u{0178}"
        default: return nil
        }
    }

    private static let namedEntities: [String: String] = [
        // XML core + uppercase aliases
        "amp": "&", "AMP": "&",
        "lt": "<", "LT": "<",
        "gt": ">", "GT": ">",
        "quot": "\"", "QUOT": "\"",
        "apos": "'",

        // Whitespace
        "nbsp": "\u{00A0}", "NBSP": "\u{00A0}",
        "ensp": "\u{2002}",
        "emsp": "\u{2003}",
        "thinsp": "\u{2009}",
        "zwnj": "\u{200C}",
        "zwj": "\u{200D}",
        "shy": "\u{00AD}",

        // Typography & punctuation
        "ndash": "\u{2013}",
        "mdash": "\u{2014}",
        "lsquo": "\u{2018}",
        "rsquo": "\u{2019}",
        "sbquo": "\u{201A}",
        "ldquo": "\u{201C}",
        "rdquo": "\u{201D}",
        "bdquo": "\u{201E}",
        "laquo": "\u{00AB}",
        "raquo": "\u{00BB}",
        "lsaquo": "\u{2039}",
        "rsaquo": "\u{203A}",
        "hellip": "\u{2026}",
        "bull": "\u{2022}",
        "middot": "\u{00B7}",
        "prime": "\u{2032}",
        "Prime": "\u{2033}",
        "dagger": "\u{2020}",
        "Dagger": "\u{2021}",
        "permil": "\u{2030}",

        // Symbols, currency & math
        "copy": "\u{00A9}", "COPY": "\u{00A9}",
        "reg": "\u{00AE}", "REG": "\u{00AE}",
        "trade": "\u{2122}", "TRADE": "\u{2122}",
        "sect": "\u{00A7}",
        "para": "\u{00B6}",
        "deg": "\u{00B0}",
        "plusmn": "\u{00B1}",
        "times": "\u{00D7}",
        "divide": "\u{00F7}",
        "minus": "\u{2212}",
        "ne": "\u{2260}",
        "le": "\u{2264}",
        "ge": "\u{2265}",
        "infin": "\u{221E}",
        "euro": "\u{20AC}",
        "pound": "\u{00A3}",
        "yen": "\u{00A5}",
        "cent": "\u{00A2}",
        "curren": "\u{00A4}",
        "iexcl": "\u{00A1}",
        "iquest": "\u{00BF}",
        "larr": "\u{2190}",
        "uarr": "\u{2191}",
        "rarr": "\u{2192}",
        "darr": "\u{2193}",
        "harr": "\u{2194}",

        // Common Latin-1 / European letters
        "Agrave": "\u{00C0}", "Aacute": "\u{00C1}", "Acirc": "\u{00C2}", "Atilde": "\u{00C3}",
        "Auml": "\u{00C4}", "Aring": "\u{00C5}", "AElig": "\u{00C6}", "Ccedil": "\u{00C7}",
        "Egrave": "\u{00C8}", "Eacute": "\u{00C9}", "Ecirc": "\u{00CA}", "Euml": "\u{00CB}",
        "Igrave": "\u{00CC}", "Iacute": "\u{00CD}", "Icirc": "\u{00CE}", "Iuml": "\u{00CF}",
        "ETH": "\u{00D0}", "Ntilde": "\u{00D1}", "Ograve": "\u{00D2}", "Oacute": "\u{00D3}",
        "Ocirc": "\u{00D4}", "Otilde": "\u{00D5}", "Ouml": "\u{00D6}", "Oslash": "\u{00D8}",
        "Ugrave": "\u{00D9}", "Uacute": "\u{00DA}", "Ucirc": "\u{00DB}", "Uuml": "\u{00DC}",
        "Yacute": "\u{00DD}", "THORN": "\u{00DE}", "szlig": "\u{00DF}",
        "agrave": "\u{00E0}", "aacute": "\u{00E1}", "acirc": "\u{00E2}", "atilde": "\u{00E3}",
        "auml": "\u{00E4}", "aring": "\u{00E5}", "aelig": "\u{00E6}", "ccedil": "\u{00E7}",
        "egrave": "\u{00E8}", "eacute": "\u{00E9}", "ecirc": "\u{00EA}", "euml": "\u{00EB}",
        "igrave": "\u{00EC}", "iacute": "\u{00ED}", "icirc": "\u{00EE}", "iuml": "\u{00EF}",
        "eth": "\u{00F0}", "ntilde": "\u{00F1}", "ograve": "\u{00F2}", "oacute": "\u{00F3}",
        "ocirc": "\u{00F4}", "otilde": "\u{00F5}", "ouml": "\u{00F6}", "oslash": "\u{00F8}",
        "ugrave": "\u{00F9}", "uacute": "\u{00FA}", "ucirc": "\u{00FB}", "uuml": "\u{00FC}",
        "yacute": "\u{00FD}", "thorn": "\u{00FE}", "yuml": "\u{00FF}",
        "OElig": "\u{0152}", "oelig": "\u{0153}", "Scaron": "\u{0160}", "scaron": "\u{0161}",
        "Yuml": "\u{0178}",

        // Latin-1 signs, modifiers and fractions
        "brvbar": "\u{00A6}", "uml": "\u{00A8}", "ordf": "\u{00AA}", "not": "\u{00AC}", "macr": "\u{00AF}",
        "sup2": "\u{00B2}", "sup3": "\u{00B3}", "acute": "\u{00B4}", "micro": "\u{00B5}",
        "cedil": "\u{00B8}", "sup1": "\u{00B9}", "ordm": "\u{00BA}", "frac14": "\u{00BC}",
        "frac12": "\u{00BD}", "frac34": "\u{00BE}", "fnof": "\u{0192}", "circ": "\u{02C6}",
        "tilde": "\u{02DC}",

        // Greek
        "Alpha": "\u{0391}", "Beta": "\u{0392}", "Gamma": "\u{0393}", "Delta": "\u{0394}",
        "Epsilon": "\u{0395}", "Zeta": "\u{0396}", "Eta": "\u{0397}", "Theta": "\u{0398}",
        "Iota": "\u{0399}", "Kappa": "\u{039A}", "Lambda": "\u{039B}", "Mu": "\u{039C}", "Nu": "\u{039D}",
        "Xi": "\u{039E}", "Omicron": "\u{039F}", "Pi": "\u{03A0}", "Rho": "\u{03A1}", "Sigma": "\u{03A3}",
        "Tau": "\u{03A4}", "Upsilon": "\u{03A5}", "Phi": "\u{03A6}", "Chi": "\u{03A7}", "Psi": "\u{03A8}",
        "Omega": "\u{03A9}", "alpha": "\u{03B1}", "beta": "\u{03B2}", "gamma": "\u{03B3}",
        "delta": "\u{03B4}", "epsilon": "\u{03B5}", "zeta": "\u{03B6}", "eta": "\u{03B7}",
        "theta": "\u{03B8}", "iota": "\u{03B9}", "kappa": "\u{03BA}", "lambda": "\u{03BB}",
        "mu": "\u{03BC}", "nu": "\u{03BD}", "xi": "\u{03BE}", "omicron": "\u{03BF}", "pi": "\u{03C0}",
        "rho": "\u{03C1}", "sigmaf": "\u{03C2}", "sigma": "\u{03C3}", "tau": "\u{03C4}",
        "upsilon": "\u{03C5}", "phi": "\u{03C6}", "chi": "\u{03C7}", "psi": "\u{03C8}", "omega": "\u{03C9}",
        "thetasym": "\u{03D1}", "upsih": "\u{03D2}", "piv": "\u{03D6}",

        // Marks and letterlike symbols
        "lrm": "\u{200E}", "rlm": "\u{200F}", "oline": "\u{203E}", "frasl": "\u{2044}", "image": "\u{2111}",
        "weierp": "\u{2118}", "real": "\u{211C}", "alefsym": "\u{2135}",

        // Arrows
        "crarr": "\u{21B5}", "lArr": "\u{21D0}", "uArr": "\u{21D1}", "rArr": "\u{21D2}", "dArr": "\u{21D3}",
        "hArr": "\u{21D4}",

        // Mathematics and brackets
        "forall": "\u{2200}", "part": "\u{2202}", "exist": "\u{2203}", "empty": "\u{2205}",
        "nabla": "\u{2207}", "isin": "\u{2208}", "notin": "\u{2209}", "ni": "\u{220B}", "prod": "\u{220F}",
        "sum": "\u{2211}", "lowast": "\u{2217}", "radic": "\u{221A}", "prop": "\u{221D}", "ang": "\u{2220}",
        "and": "\u{2227}", "or": "\u{2228}", "cap": "\u{2229}", "cup": "\u{222A}", "int": "\u{222B}",
        "there4": "\u{2234}", "sim": "\u{223C}", "cong": "\u{2245}", "asymp": "\u{2248}",
        "equiv": "\u{2261}", "sub": "\u{2282}", "sup": "\u{2283}", "nsub": "\u{2284}", "sube": "\u{2286}",
        "supe": "\u{2287}", "oplus": "\u{2295}", "otimes": "\u{2297}", "perp": "\u{22A5}",
        "sdot": "\u{22C5}", "lceil": "\u{2308}", "rceil": "\u{2309}", "lfloor": "\u{230A}",
        "rfloor": "\u{230B}", "lang": "\u{2329}", "rang": "\u{232A}",

        // Shapes
        "loz": "\u{25CA}", "spades": "\u{2660}", "clubs": "\u{2663}", "hearts": "\u{2665}",
        "diams": "\u{2666}",
    ]
}

// MARK: - Shared Visible Text State Machine

private struct VisibleTextAccumulator {
    private static let skipElements: Set<String> = [
        "head", "script", "style", "noscript", "svg", "rt", "rp",
    ]
    private static let preserveWhitespaceElements: Set<String> = [
        "pre", "code",
    ]
    private static let blockBoundaryElements: Set<String> = [
        "p", "div", "li", "h1", "h2", "h3", "h4", "h5", "h6",
        "blockquote", "pre", "br", "tr", "td", "th", "dt", "dd",
        "section", "article", "hr", "header", "footer", "nav",
        "aside", "main", "figure", "figcaption", "caption",
    ]
    private static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img",
        "input", "link", "meta", "param", "source", "track", "wbr",
    ]

    private var output = ""
    private var pendingSpace = false
    private var sawBody = false
    private var bodyDepth = 0
    private var bodyClosed = false
    private var elementStack: [String] = []
    private var skipStack: [String] = []
    private var preserveWhitespaceDepth = 0
    private var rubyBuffer = ""

    var result: String {
        var copy = self
        copy.flushRubyBuffer()
        return copy.output
    }

    private var isAcceptingBodyContent: Bool {
        if sawBody {
            return bodyDepth > 0 && !bodyClosed
        }
        return true
    }

    mutating func startElement(_ rawName: String, isSelfClosing: Bool = false) {
        let name = localName(of: rawName)
        flushRubyBuffer()

        if name == "body" {
            if !sawBody {
                sawBody = true
                bodyDepth = 1
                bodyClosed = false
                output = ""
                pendingSpace = false
                skipStack.removeAll()
                preserveWhitespaceDepth = 0
                rubyBuffer = ""
                elementStack.removeAll(where: { $0 != "html" })
            } else if !bodyClosed {
                bodyDepth += 1
            }
            if !isSelfClosing {
                elementStack.append(name)
            } else {
                bodyDepth = max(0, bodyDepth - 1)
                if bodyDepth == 0 {
                    bodyClosed = true
                }
            }
            return
        }

        if Self.voidElements.contains(name) {
            if isAcceptingBodyContent && skipStack.isEmpty && Self.blockBoundaryElements.contains(name) {
                markBlockBoundary()
            }
            return
        }

        if isSelfClosing {
            if isAcceptingBodyContent && skipStack.isEmpty && Self.blockBoundaryElements.contains(name) {
                markBlockBoundary()
            }
            return
        }

        elementStack.append(name)

        if Self.skipElements.contains(name) {
            skipStack.append(name)
            return
        }

        guard isAcceptingBodyContent, skipStack.isEmpty else {
            return
        }

        if Self.blockBoundaryElements.contains(name) {
            markBlockBoundary()
        }
        if Self.preserveWhitespaceElements.contains(name) {
            preserveWhitespaceDepth += 1
        }
    }

    mutating func endElement(_ rawName: String) {
        let name = localName(of: rawName)
        flushRubyBuffer()

        if Self.voidElements.contains(name) {
            return
        }

        guard let matchIndex = elementStack.lastIndex(of: name) else {
            return
        }

        while elementStack.count > matchIndex {
            let popped = elementStack.removeLast()

            if popped == "body" {
                if bodyDepth > 0 {
                    bodyDepth -= 1
                    if bodyDepth == 0 {
                        bodyClosed = true
                    }
                }
                continue
            }

            if skipStack.last == popped {
                skipStack.removeLast()
                continue
            }

            guard isAcceptingBodyContent, skipStack.isEmpty else {
                continue
            }

            if Self.preserveWhitespaceElements.contains(popped), preserveWhitespaceDepth > 0 {
                preserveWhitespaceDepth -= 1
            }
            if Self.blockBoundaryElements.contains(popped) {
                markBlockBoundary()
            }
        }
    }

    mutating func appendText(_ text: String) {
        guard !text.isEmpty, isAcceptingBodyContent, skipStack.isEmpty else {
            return
        }

        if preserveWhitespaceDepth > 0 {
            if pendingSpace, !output.isEmpty {
                output.append(" ")
            }
            pendingSpace = false
            output.append(normalizePreNewlines(text))
            return
        }

        if elementStack.last == "ruby" {
            rubyBuffer.append(text)
            return
        }

        appendCollapsedText(text)
    }

    private mutating func flushRubyBuffer() {
        guard !rubyBuffer.isEmpty else {
            return
        }
        let trimmed = trimWhitespace(rubyBuffer)
        rubyBuffer = ""
        guard !trimmed.isEmpty else {
            return
        }
        appendCollapsedText(trimmed)
    }

    private mutating func appendCollapsedText(_ text: String) {
        for character in text {
            if character.isWhitespace {
                if !output.isEmpty {
                    pendingSpace = true
                }
            } else {
                if pendingSpace, !output.isEmpty {
                    output.append(" ")
                }
                pendingSpace = false
                output.append(character)
            }
        }
    }

    private mutating func markBlockBoundary() {
        if let last = output.last, !last.isWhitespace {
            pendingSpace = true
        }
    }

    private func normalizePreNewlines(_ text: String) -> String {
        guard text.contains("\r") else {
            return text
        }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private func trimWhitespace(_ text: String) -> String {
        var start = text.startIndex
        while start < text.endIndex, text[start].isWhitespace {
            start = text.index(after: start)
        }
        var end = text.endIndex
        while end > start {
            let before = text.index(before: end)
            if text[before].isWhitespace {
                end = before
            } else {
                break
            }
        }
        return String(text[start..<end])
    }
}

private final class XHTMLVisibleTextDelegate: NSObject, XMLParserDelegate {
    private var accumulator = VisibleTextAccumulator()
    private(set) var didFail = false

    var result: String {
        accumulator.result
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        accumulator.startElement(elementName)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        accumulator.endElement(elementName)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        accumulator.appendText(string)
    }

    func parser(_ parser: XMLParser, foundIgnorableWhitespace whitespaceString: String) {
        accumulator.appendText(whitespaceString)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) {
            accumulator.appendText(text)
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        didFail = true
    }
}

private func localName(of elementName: String) -> String {
    if let colon = elementName.lastIndex(of: ":") {
        return String(elementName[elementName.index(after: colon)...]).lowercased()
    }
    return elementName.lowercased()
}
