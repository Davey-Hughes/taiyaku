import Foundation

/// Detects Japanese EPUBs from OPF `dc:language` tags, sampled chapter text,
/// OPF `primary-writing-mode` metadata, and publisher CSS/HTML vertical declarations.
public enum EPUBJapaneseDetector {
    /// Returns a tri-state hint from an OPF `dc:language` string:
    /// - `true` when the primary language subtag is `"ja"` or `"jpn"` (case-insensitive)
    /// - `nil` when `language` is `nil`, empty/whitespace, or `"und"` (undetermined)
    /// - `false` for any other explicit language tag (including `"jav"`, `"jam"`, `"zh"`, `"en"`)
    public static func metadataHint(forLanguage language: String?) -> Bool? {
        guard let trimmed = language?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }

        let primarySubtag = trimmed
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first?
            .lowercased() ?? ""

        if primarySubtag.isEmpty || primarySubtag == "und" {
            return nil
        }
        if primarySubtag == "ja" || primarySubtag == "jpn" {
            return true
        }
        return false
    }

    /// Returns `true` when `sample` contains kana and more than half of its alphabetic scalars are kana or kanji.
    public static func isJapaneseText(_ sample: String) -> Bool {
        var letters = 0
        var kana = 0
        var kanji = 0

        for scalar in sample.unicodeScalars {
            guard scalar.properties.isAlphabetic else { continue }
            letters += 1
            let value = scalar.value
            if isKanaScalar(value) {
                kana += 1
            } else if isKanjiScalar(value) {
                kanji += 1
            }
        }

        return kana > 0 && (kana + kanji) * 2 > letters
    }

    /// Returns a tri-state vertical-writing hint derived synchronously from OPF metadata:
    /// - `true` when OPF `<spine page-progression-direction="rtl">` or `<meta name/property="primary-writing-mode">` is `vertical-rl`
    /// - `false` when OPF `<spine page-progression-direction="ltr">` or `primary-writing-mode` is `horizontal-tb`
    /// - `nil` when OPF does not declare a definitive writing direction (caller should inspect stylesheets/HTML)
    public static func metadataVerticalHint(
        pageProgression: EPUBPageProgressionDirection,
        primaryWritingMode: String?
    ) -> Bool? {
        switch pageProgression {
        case .rtl:
            return true
        case .ltr:
            return false
        case .default:
            guard let raw = primaryWritingMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !raw.isEmpty
            else {
                return nil
            }
            if raw == "vertical-rl" || raw == "tb-rl" {
                return true
            }
            if raw == "horizontal-tb" || raw == "lr-tb" {
                return false
            }
            return nil
        }
    }

    /// Inspects publisher CSS stylesheets and sampled spine HTML/XHTML documents to detect whether
    /// the book declares document-level `vertical-rl` writing mode (including `-epub-writing-mode`,
    /// `-webkit-writing-mode`, legacy `tb-rl`, and EBPAJ-style `.vrtl` classes on `<html>`/`<body>`),
    /// honoring later `horizontal-tb` overrides.
    public static func declaresVerticalWriting(cssTexts: [String], htmlSamples: [String]) -> Bool {
        var htmlClasses: Set<String> = []
        var bodyClasses: Set<String> = []
        var combinedCSS = cssTexts
        var inlineMode: Bool? = nil

        for rawHTML in htmlSamples {
            let html = stripHTMLComments(stripBOM(rawHTML))
            if let htmlTag = firstOpeningTag(named: "html", in: html) {
                if let classAttr = attributeValue(named: "class", inTag: htmlTag) {
                    for token in classAttr.split(whereSeparator: \.isWhitespace) {
                        htmlClasses.insert(token.lowercased())
                    }
                }
                if let style = attributeValue(named: "style", inTag: htmlTag),
                   let mode = effectiveWritingMode(inDeclarations: style)
                {
                    inlineMode = mode
                }
            }
            if let bodyTag = firstOpeningTag(named: "body", in: html) {
                if let classAttr = attributeValue(named: "class", inTag: bodyTag) {
                    for token in classAttr.split(whereSeparator: \.isWhitespace) {
                        bodyClasses.insert(token.lowercased())
                    }
                }
                if let style = attributeValue(named: "style", inTag: bodyTag),
                   let mode = effectiveWritingMode(inDeclarations: style)
                {
                    inlineMode = mode
                }
            }
            combinedCSS.append(contentsOf: extractStyleBlocks(from: html))
        }

        // Inline styles on <html>/<body> win over stylesheet rules.
        if let inlineMode {
            return inlineMode
        }

        var stylesheetMode: Bool? = nil
        for css in combinedCSS {
            if let mode = effectiveStylesheetRootMode(
                stripBOM(css),
                htmlClasses: htmlClasses,
                bodyClasses: bodyClasses
            ) {
                stylesheetMode = mode
            }
        }
        return stylesheetMode ?? false
    }

    /// Extracts `<link rel="stylesheet" href="...">` hrefs from an HTML/XHTML document.
    public static func extractLinkedStylesheetHrefs(from rawHTML: String) -> [String] {
        let html = stripHTMLComments(stripBOM(rawHTML))
        var hrefs: [String] = []
        var searchStart = html.startIndex
        while let range = html.range(of: "<link", options: .caseInsensitive, range: searchStart..<html.endIndex) {
            let afterName = range.upperBound
            if afterName < html.endIndex {
                let ch = html[afterName]
                guard ch == ">" || ch == "/" || ch.isWhitespace else {
                    searchStart = afterName
                    continue
                }
            }
            guard let close = html[afterName...].firstIndex(of: ">") else { break }
            let tag = String(html[range.lowerBound...close])
            searchStart = html.index(after: close)

            guard let rel = attributeValue(named: "rel", inTag: tag) else { continue }
            let relTokens = rel.lowercased().split(whereSeparator: \.isWhitespace)
            guard relTokens.contains("stylesheet") else { continue }
            if let href = attributeValue(named: "href", inTag: tag)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !href.isEmpty
            {
                hrefs.append(href)
            }
        }
        return hrefs
    }

    /// Extracts `@import "..."` and `@import url(...)` hrefs from a CSS stylesheet.
    public static func extractCSSImportHrefs(from rawCSS: String) -> [String] {
        let css = stripCSSComments(stripBOM(rawCSS))
        var hrefs: [String] = []
        var searchStart = css.startIndex
        while let range = css.range(of: "@import", options: .caseInsensitive, range: searchStart..<css.endIndex) {
            var cursor = range.upperBound
            while cursor < css.endIndex && css[cursor].isWhitespace {
                cursor = css.index(after: cursor)
            }
            guard cursor < css.endIndex else { break }
            // Handle optional `url(...)` wrapper.
            if css[cursor...].prefix(4).lowercased() == "url(" {
                cursor = css.index(cursor, offsetBy: 4)
                while cursor < css.endIndex && css[cursor].isWhitespace {
                    cursor = css.index(after: cursor)
                }
            }
            guard cursor < css.endIndex else { break }
            let href: String
            let ch = css[cursor]
            if ch == "\"" || ch == "'" {
                let start = css.index(after: cursor)
                var end = start
                while end < css.endIndex && css[end] != ch {
                    if css[end] == "\\" {
                        let next = css.index(after: end)
                        if next < css.endIndex {
                            end = css.index(after: next)
                            continue
                        }
                    }
                    end = css.index(after: end)
                }
                href = String(css[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                searchStart = end < css.endIndex ? css.index(after: end) : css.endIndex
            } else {
                var end = cursor
                while end < css.endIndex && css[end] != ")" && css[end] != ";" && !css[end].isWhitespace {
                    end = css.index(after: end)
                }
                href = String(css[cursor..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                searchStart = end < css.endIndex ? css.index(after: end) : css.endIndex
            }
            if !href.isEmpty {
                hrefs.append(href)
            }
        }
        return hrefs
    }

    static func decodeDocumentText(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(4))
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            if let utf8 = String(data: data.dropFirst(3), encoding: .utf8) {
                return stripBOM(utf8)
            }
        }
        // Only try UTF-16 with an explicit BOM (excluding UTF-32LE's FF FE 00 00); BOM-less
        // Latin-1 bytes otherwise decode as arbitrary CJK/kana code points.
        let hasUTF16BEBOM = bytes.count >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF
        let hasUTF16LEBOM = bytes.count >= 2
            && bytes[0] == 0xFF
            && bytes[1] == 0xFE
            && !(bytes.count >= 4 && bytes[2] == 0x00 && bytes[3] == 0x00)
        if hasUTF16BEBOM || hasUTF16LEBOM,
           let utf16 = String(data: data, encoding: .utf16)
        {
            return stripBOM(utf16)
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return stripBOM(utf8)
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return stripBOM(latin1)
        }
        return nil
    }

    static func letterCount(in text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            count += 1
        }
        return count
    }

    private static func stripBOM(_ text: String) -> String {
        if text.unicodeScalars.first == "\u{FEFF}" {
            return String(text.unicodeScalars.dropFirst())
        }
        return text
    }

    private static func stripHTMLComments(_ html: String) -> String {
        var result = ""
        result.reserveCapacity(html.count)
        var cursor = html.startIndex
        while let open = html.range(of: "<!--", range: cursor..<html.endIndex) {
            result.append(contentsOf: html[cursor..<open.lowerBound])
            if let close = html.range(of: "-->", range: open.upperBound..<html.endIndex) {
                cursor = close.upperBound
            } else {
                return result
            }
        }
        result.append(contentsOf: html[cursor..<html.endIndex])
        return result
    }

    private static func stripCSSComments(_ css: String) -> String {
        var result = ""
        result.reserveCapacity(css.count)
        var i = css.startIndex
        var activeQuote: Character? = nil
        while i < css.endIndex {
            let ch = css[i]
            let next = css.index(after: i)
            if let quote = activeQuote {
                result.append(ch)
                if ch == "\\", next < css.endIndex {
                    result.append(css[next])
                    i = css.index(after: next)
                    continue
                }
                if ch == quote {
                    activeQuote = nil
                }
                i = next
            } else if ch == "\"" || ch == "'" {
                activeQuote = ch
                result.append(ch)
                i = next
            } else if ch == "/", next < css.endIndex, css[next] == "*" {
                var j = css.index(after: next)
                while j < css.endIndex {
                    let jNext = css.index(after: j)
                    if css[j] == "*", jNext < css.endIndex, css[jNext] == "/" {
                        j = css.index(after: jNext)
                        break
                    }
                    j = jNext
                }
                i = j
            } else {
                result.append(ch)
                i = next
            }
        }
        return result
    }

    /// Returns the last effective writing mode declared in a CSS declaration list:
    /// `true` for `vertical-rl`/`tb-rl`, `false` for `horizontal-tb`/`lr-tb`, `nil` if absent.
    private static func effectiveWritingMode(inDeclarations rawDeclarations: String) -> Bool? {
        let cleaned = stripCSSComments(rawDeclarations).lowercased()
        var effective: Bool? = nil
        for decl in cleaned.split(separator: ";") {
            guard let colon = decl.firstIndex(of: ":") else { continue }
            let prop = decl[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            guard prop == "writing-mode"
                    || prop == "-epub-writing-mode"
                    || prop == "-webkit-writing-mode"
            else {
                continue
            }
            let rawValue = decl[decl.index(after: colon)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let valueToken = rawValue
                .split(whereSeparator: { $0.isWhitespace || $0 == "!" })
                .first
                .map(String.init)
            switch valueToken {
            case "vertical-rl", "tb-rl":
                effective = true
            case "horizontal-tb", "lr-tb":
                effective = false
            default:
                break
            }
        }
        return effective
    }

    private static func effectiveStylesheetRootMode(
        _ rawCSS: String,
        htmlClasses: Set<String>,
        bodyClasses: Set<String>
    ) -> Bool? {
        let css = stripCSSComments(rawCSS)
        var effective: Bool? = nil
        var i = css.startIndex
        var selectorStart = i
        var activeQuote: Character? = nil

        while i < css.endIndex {
            let ch = css[i]
            let next = css.index(after: i)
            if let quote = activeQuote {
                if ch == "\\", next < css.endIndex {
                    i = css.index(after: next)
                    continue
                }
                if ch == quote {
                    activeQuote = nil
                }
                i = next
                continue
            }
            if ch == "\"" || ch == "'" {
                activeQuote = ch
                i = next
                continue
            }
            if ch == "{" {
                let prelude = css[selectorStart..<i].trimmingCharacters(in: .whitespacesAndNewlines)
                let bodyStart = next
                var depth = 1
                var j = bodyStart
                var hasNestedBrace = false
                var innerQuote: Character? = nil
                while j < css.endIndex && depth > 0 {
                    let innerCh = css[j]
                    let innerNext = css.index(after: j)
                    if let q = innerQuote {
                        if innerCh == "\\", innerNext < css.endIndex {
                            j = css.index(after: innerNext)
                            continue
                        }
                        if innerCh == q {
                            innerQuote = nil
                        }
                        j = innerNext
                        continue
                    }
                    if innerCh == "\"" || innerCh == "'" {
                        innerQuote = innerCh
                    } else if innerCh == "{" {
                        depth += 1
                        hasNestedBrace = true
                    } else if innerCh == "}" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    j = innerNext
                }
                let body = String(css[bodyStart..<j])
                if prelude.hasPrefix("@") {
                    if hasNestedBrace && !isNonScreenAtRule(prelude) {
                        if let nestedMode = effectiveStylesheetRootMode(
                            body,
                            htmlClasses: htmlClasses,
                            bodyClasses: bodyClasses
                        ) {
                            effective = nestedMode
                        }
                    }
                } else {
                    let topLevelDecls = hasNestedBrace ? extractTopLevelDeclarations(body) : body
                    if let declMode = effectiveWritingMode(inDeclarations: topLevelDecls),
                       selectorListTargetsDocumentRoot(
                           prelude,
                           htmlClasses: htmlClasses,
                           bodyClasses: bodyClasses
                       )
                    {
                        effective = declMode
                    }
                }
                i = j < css.endIndex ? css.index(after: j) : css.endIndex
                selectorStart = i
            } else if ch == ";" || ch == "}" {
                i = next
                selectorStart = i
            } else {
                i = next
            }
        }
        return effective
    }

    private static func isNonScreenAtRule(_ prelude: String) -> Bool {
        let lower = prelude.lowercased()
        guard lower.hasPrefix("@media") else { return false }
        let tokens = lower.split(whereSeparator: { !$0.isLetter && $0 != "-" })
        return tokens.contains("print") || tokens.contains("speech") || tokens.contains("aural")
    }

    /// Strips nested `{ ... }` rule blocks from a CSS nesting container so only direct declarations remain.
    private static func extractTopLevelDeclarations(_ body: String) -> String {
        var result = ""
        result.reserveCapacity(body.count)
        var i = body.startIndex
        var depth = 0
        var activeQuote: Character? = nil
        while i < body.endIndex {
            let ch = body[i]
            let next = body.index(after: i)
            if let q = activeQuote {
                if depth == 0 { result.append(ch) }
                if ch == "\\", next < body.endIndex {
                    if depth == 0 { result.append(body[next]) }
                    i = body.index(after: next)
                    continue
                }
                if ch == q { activeQuote = nil }
                i = next
                continue
            }
            if ch == "\"" || ch == "'" {
                activeQuote = ch
                if depth == 0 { result.append(ch) }
            } else if ch == "{" {
                depth += 1
            } else if ch == "}" {
                if depth > 0 {
                    depth -= 1
                    if depth == 0 {
                        result.append(";")
                    }
                }
            } else if depth == 0 {
                result.append(ch)
            }
            i = next
        }
        return result
    }

    private static func selectorListTargetsDocumentRoot(
        _ selectorList: String,
        htmlClasses: Set<String>,
        bodyClasses: Set<String>
    ) -> Bool {
        for rawSelector in selectorList.split(separator: ",") {
            if singleSelectorTargetsDocumentRoot(
                rawSelector.trimmingCharacters(in: .whitespacesAndNewlines),
                htmlClasses: htmlClasses,
                bodyClasses: bodyClasses
            ) {
                return true
            }
        }
        return false
    }

    private static func singleSelectorTargetsDocumentRoot(
        _ selector: String,
        htmlClasses: Set<String>,
        bodyClasses: Set<String>
    ) -> Bool {
        let lower = selector.lowercased()
        guard !lower.isEmpty else { return false }
        if lower.contains("+") || lower.contains("~") {
            return false
        }
        let compounds = lower
            .split(whereSeparator: { $0.isWhitespace || $0 == ">" })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !compounds.isEmpty else { return false }

        let allRootClasses = htmlClasses.union(bodyClasses)
        for compound in compounds {
            if compound.contains("[") || compound.contains("#") {
                return false
            }
            let parts = compound.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            let tagPart = parts[0]
            let classParts = parts.dropFirst()

            let allowedClasses: Set<String>
            switch tagPart {
            case "html", ":root":
                allowedClasses = htmlClasses
            case "body":
                allowedClasses = bodyClasses
            case "", "*":
                allowedClasses = allRootClasses
            default:
                return false
            }

            for cls in classParts {
                guard !cls.isEmpty, allowedClasses.contains(cls) else {
                    return false
                }
            }
        }
        return true
    }

    private static func firstOpeningTag(named tagName: String, in html: String) -> String? {
        let needle = "<\(tagName)"
        var searchStart = html.startIndex
        while let range = html.range(of: needle, options: .caseInsensitive, range: searchStart..<html.endIndex) {
            let afterName = range.upperBound
            if afterName < html.endIndex {
                let boundary = html[afterName]
                guard boundary == ">" || boundary == "/" || boundary.isWhitespace else {
                    searchStart = afterName
                    continue
                }
            }
            if let close = html[afterName...].firstIndex(of: ">") {
                return String(html[range.lowerBound...close])
            }
            return nil
        }
        return nil
    }

    private static func attributeValue(named attrName: String, inTag tag: String) -> String? {
        let target = attrName.lowercased()
        var i = tag.startIndex
        while let eq = tag[i...].firstIndex(of: "=") {
            var nameEnd = eq
            while nameEnd > tag.startIndex {
                let prev = tag.index(before: nameEnd)
                if tag[prev].isWhitespace {
                    nameEnd = prev
                } else {
                    break
                }
            }
            var nameStart = nameEnd
            while nameStart > tag.startIndex {
                let prev = tag.index(before: nameStart)
                let ch = tag[prev]
                if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ":" {
                    nameStart = prev
                } else {
                    break
                }
            }
            let foundName = tag[nameStart..<nameEnd].lowercased()
            var valStart = tag.index(after: eq)
            while valStart < tag.endIndex && tag[valStart].isWhitespace {
                valStart = tag.index(after: valStart)
            }
            guard valStart < tag.endIndex else { return nil }
            let quote = tag[valStart]
            if quote == "\"" || quote == "'" {
                let contentStart = tag.index(after: valStart)
                guard let closeQuote = tag[contentStart...].firstIndex(of: quote) else { return nil }
                if foundName == target {
                    return String(tag[contentStart..<closeQuote])
                }
                i = tag.index(after: closeQuote)
            } else {
                var valEnd = valStart
                while valEnd < tag.endIndex && !tag[valEnd].isWhitespace && tag[valEnd] != ">" && tag[valEnd] != "/" {
                    valEnd = tag.index(after: valEnd)
                }
                if foundName == target {
                    return String(tag[valStart..<valEnd])
                }
                i = valEnd
            }
        }
        return nil
    }

    private static func extractStyleBlocks(from html: String) -> [String] {
        var blocks: [String] = []
        var searchStart = html.startIndex
        while let openRange = html.range(of: "<style", options: .caseInsensitive, range: searchStart..<html.endIndex) {
            let afterName = openRange.upperBound
            if afterName < html.endIndex {
                let ch = html[afterName]
                guard ch == ">" || ch.isWhitespace else {
                    searchStart = afterName
                    continue
                }
            }
            guard let tagClose = html[afterName...].firstIndex(of: ">") else { break }
            let contentStart = html.index(after: tagClose)
            guard let closeRange = html.range(of: "</style>", options: .caseInsensitive, range: contentStart..<html.endIndex) else { break }
            blocks.append(String(html[contentStart..<closeRange.lowerBound]))
            searchStart = closeRange.upperBound
        }
        return blocks
    }

    private static func isKanaScalar(_ value: UInt32) -> Bool {
        switch value {
        case 0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x31F0...0x31FF, // Katakana Phonetic Extensions
             0xFF66...0xFF9D: // Halfwidth Katakana
            return true
        default:
            return false
        }
    }

    private static func isKanjiScalar(_ value: UInt32) -> Bool {
        switch value {
        case 0x4E00...0x9FFF,   // CJK Unified Ideographs
             0x3400...0x4DBF,   // CJK Unified Ideographs Extension A
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0x20000...0x323AF: // CJK Unified Ideographs Extensions B-H
            return true
        default:
            return false
        }
    }
}
