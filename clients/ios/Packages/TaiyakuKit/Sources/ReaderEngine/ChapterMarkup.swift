import Foundation

/// A chapter's source, read as WebKit's HTML parser reads it.
///
/// Every chapter is served as HTML, which opens the many files that are not quite well-formed. To that
/// parser the slash of an empty XHTML element such as `<title/>` or `<a id="page_12"/>` means nothing, and
/// the element goes on to the end of the chapter. Where the head ends, and what is a tag at all, is also
/// the parser's to say: `</head>` in a comment or a title is text.
struct ChapterMarkup {
    private struct Tag {
        let name: String
        let nameBytes: Range<Int>
        let range: Range<Int>
        let isClosing: Bool
        /// Where the slash of an empty element is.
        let slash: Int?
        /// Only for the elements whose attributes decide something.
        let attributes: [String: String]
    }

    private struct Edit {
        let range: Range<Int>
        let replacement: [UInt8]
    }

    private let bytes: [UInt8]
    private var isXHTML: Bool
    private var edits: [Edit] = []
    /// Where the head ends by its own tag, or the body begins.
    private var headEnd: (position: Int, isTag: Bool)?
    /// Where the parser opens the body by itself, for a chapter that names neither.
    private var firstContent: Int?
    /// The open elements from an `<svg>` or `<math>` inwards, and whether HTML goes on inside each.
    private var foreign: [(name: String, holdsHTML: Bool)] = []
    private var templateDepth = 0

    /// The chapter with `headContent` at the end of its head, where it comes after the chapter's own style.
    ///
    /// `isXHTML` says that the book calls the chapter XHTML. One that says so itself is treated the same.
    /// A content policy in the chapter is left out, because it would also apply to `headContent`: every file
    /// of the book comes with `BookContentPolicy.contentSecurityPolicy`, which allows less.
    static func inserting(_ headContent: String, inHeadOf html: String, isXHTML: Bool) -> String {
        var markup = ChapterMarkup(bytes: Array(html.utf8), isXHTML: isXHTML)
        let end = markup.read()
        let insertion: Edit
        switch markup.headEnd {
        case let (position, isTag)?:
            let content = isTag ? "\n\(headContent)\n" : "<head>\(headContent)</head>"
            insertion = Edit(range: position..<position, replacement: Array(content.utf8))
        case nil:
            let position = markup.firstContent ?? end
            insertion = Edit(range: position..<position, replacement: Array("\(headContent)\n".utf8))
        }
        let index = markup.edits.firstIndex { $0.range.lowerBound >= insertion.range.lowerBound } ?? markup.edits.count
        markup.edits.insert(insertion, at: index)
        return markup.edited()
    }

    private init(bytes: [UInt8], isXHTML: Bool) {
        self.bytes = bytes
        let start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        let first = bytes[start...].firstIndex { !Self.isSpace($0) } ?? bytes.count
        self.isXHTML = isXHTML || bytes[first...].starts(with: "<?xml".utf8)
    }

    private func edited() -> String {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count + edits.reduce(0) { $0 + $1.replacement.count })
        var position = 0
        for edit in edits {
            output += bytes[position..<edit.range.lowerBound]
            output += edit.replacement
            position = edit.range.upperBound
        }
        output += bytes[position...]
        return String(decoding: output, as: UTF8.self)
    }

    // MARK: - Reading

    private var isInForeignContent: Bool { foreign.last.map { !$0.holdsHTML } ?? false }

    /// Reads the whole chapter, and returns where that ended: before its end, if something is never closed.
    private mutating func read() -> Int {
        var position = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        while let start = bytes[position...].firstIndex(of: UInt8(ascii: "<")) {
            noteText(in: position..<start)
            if starts("<!--", at: start) {
                guard let end = endOfComment(from: start + 4) else { return start }
                position = end
            } else if isInForeignContent, starts("<![CDATA[", at: start) {
                guard let end = find("]]>", from: start + 9) else { return start }
                position = end + 3
            } else if let tag = tag(at: start) {
                position = tag.range.upperBound
                if tag.isClosing {
                    close(tag)
                } else if let name = open(tag) {
                    guard let end = endOfText(of: name, from: position) else { return start }
                    position = end
                }
            } else if isMarkup(at: start) {
                guard let end = find(">", from: start) else { return start }
                if starts("<!doctype", at: start), find("dtd xhtml", from: start).map({ $0 < end }) == true {
                    isXHTML = true
                }
                position = end + 1
            } else {
                position = start + 1
            }
        }
        noteText(in: position..<bytes.count)
        return bytes.count
    }

    private mutating func noteText(in range: Range<Int>) {
        guard firstContent == nil, headEnd == nil, templateDepth == 0 else { return }
        firstContent = bytes[range].firstIndex { !Self.isSpace($0) }
    }

    /// Takes note of a start tag, and returns the element's name if what follows is text up to its end tag.
    private mutating func open(_ tag: Tag) -> String? {
        if isInForeignContent {
            guard Self.leavesForeignContent(tag) else {
                if tag.slash == nil {
                    foreign.append((tag.name, Self.holdsHTML(tag)))
                }
                return nil
            }
            foreign.removeSubrange((foreign.lastIndex { $0.holdsHTML }.map { $0 + 1 } ?? 0)...)
        }
        noteHead(tag)
        switch tag.name {
        case "html" where tag.attributes["xmlns"] == "http://www.w3.org/1999/xhtml":
            isXHTML = true
        case "meta" where tag.attributes["http-equiv"]?.lowercased() == "content-security-policy":
            edits.append(Edit(range: tag.range, replacement: []))
        case "svg", "math":
            if tag.slash == nil { foreign.append((tag.name, false)) }
            return nil
        default:
            break
        }
        if let slash = tag.slash, isXHTML, !Self.emptyElements.contains(tag.name) {
            edits.append(
                Edit(range: slash..<tag.range.upperBound, replacement: Array("></".utf8) + bytes[tag.nameBytes] + Array(">".utf8))
            )
            return nil
        }
        if tag.name == "template" { templateDepth += 1 }
        return Self.textElements.contains(tag.name) ? tag.name : nil
    }

    private mutating func noteHead(_ tag: Tag) {
        guard headEnd == nil, templateDepth == 0, foreign.isEmpty else { return }
        if tag.name == "body" {
            headEnd = (tag.range.lowerBound, false)
        } else if firstContent == nil, !Self.headElements.contains(tag.name) {
            firstContent = tag.range.lowerBound
        }
    }

    private mutating func close(_ tag: Tag) {
        if let index = foreign.lastIndex(where: { $0.name == tag.name }) {
            foreign.removeSubrange(index...)
        } else if tag.name == "template" {
            templateDepth = max(0, templateDepth - 1)
        } else if tag.name == "head", headEnd == nil, templateDepth == 0, foreign.isEmpty {
            headEnd = (tag.range.lowerBound, true)
        }
    }

    // MARK: - Elements

    /// Elements that have no end tag.
    private static let emptyElements: Set<String> = [
        "area", "base", "basefont", "bgsound", "br", "col", "embed", "frame", "hr", "image", "img", "input",
        "keygen", "link", "meta", "param", "source", "track", "wbr",
    ]

    /// Elements in which nothing but their own end tag is a tag.
    private static let textElements: Set<String> = [
        "iframe", "noembed", "noframes", "plaintext", "script", "style", "textarea", "title", "xmp",
    ]

    /// Elements that do not open the body.
    private static let headElements: Set<String> = [
        "base", "basefont", "bgsound", "head", "html", "link", "meta", "noframes", "noscript", "script", "style",
        "template", "title",
    ]

    /// HTML elements that end an `<svg>` or `<math>` they are found in.
    private static let elementsOutsideForeignContent: Set<String> = [
        "b", "big", "blockquote", "body", "br", "center", "code", "dd", "div", "dl", "dt", "em", "embed", "h1", "h2",
        "h3", "h4", "h5", "h6", "head", "hr", "i", "img", "li", "listing", "menu", "meta", "nobr", "ol", "p", "pre",
        "ruby", "s", "small", "span", "strong", "strike", "sub", "sup", "table", "tt", "u", "ul", "var",
    ]

    private static func leavesForeignContent(_ tag: Tag) -> Bool {
        elementsOutsideForeignContent.contains(tag.name)
            || tag.name == "font" && ["color", "face", "size"].contains { tag.attributes[$0] != nil }
    }

    /// Whether HTML goes on inside an element of an `<svg>` or `<math>`.
    private static func holdsHTML(_ tag: Tag) -> Bool {
        switch tag.name {
        case "foreignobject", "desc", "title", "mi", "mo", "mn", "ms", "mtext":
            return true
        case "annotation-xml":
            return ["text/html", "application/xhtml+xml"].contains(tag.attributes["encoding"]?.lowercased())
        default:
            return false
        }
    }

    private static let elementsWithAttributes: Set<String> = ["annotation-xml", "font", "html", "meta"]

    // MARK: - Tokens

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (0x61...0x7A).contains(byte | 0x20)
    }

    /// Whether `text`, in lower case, is at `position` in any case.
    private func starts(_ text: StaticString, at position: Int) -> Bool {
        guard position + text.utf8CodeUnitCount <= bytes.count else { return false }
        for offset in 0..<text.utf8CodeUnitCount {
            let expected = text.utf8Start[offset]
            let byte = bytes[position + offset]
            guard byte == expected || (Self.isLetter(byte) && byte | 0x20 == expected) else { return false }
        }
        return true
    }

    private func find(_ text: StaticString, from position: Int) -> Int? {
        guard position <= bytes.count else { return nil }
        return (position..<bytes.count).first { starts(text, at: $0) }
    }

    /// Whether a declaration, a processing instruction or an end tag without a name is at `position`.
    private func isMarkup(at position: Int) -> Bool {
        starts("<!", at: position) || starts("<?", at: position) || starts("</", at: position)
    }

    private func endOfComment(from start: Int) -> Int? {
        if starts(">", at: start) { return start + 1 }
        if starts("->", at: start) { return start + 2 }
        return (start..<bytes.count).lazy.compactMap { position in
            if starts("-->", at: position) { return position + 3 }
            return starts("--!>", at: position) ? position + 4 : nil
        }.first
    }

    /// Where the end tag of an element that holds only text begins. A script can have a script in a
    /// comment, whose end tag is not its own.
    private func endOfText(of name: String, from start: Int) -> Int? {
        guard name != "plaintext" else { return nil }
        var isInComment = false
        var isInNestedScript = false
        var position = start
        while position < bytes.count {
            if name == "script", starts("<!--", at: position) {
                isInComment = true
                position += 2
                continue
            }
            if isInComment, starts("-->", at: position) {
                isInComment = false
                isInNestedScript = false
            } else if isInComment, !isInNestedScript, isName(name, at: position + 1), bytes[position] == UInt8(ascii: "<") {
                isInNestedScript = true
            } else if starts("</", at: position), isName(name, at: position + 2) {
                guard isInNestedScript else { return position }
                isInNestedScript = false
            }
            position += 1
        }
        return nil
    }

    private func isName(_ name: String, at position: Int) -> Bool {
        let end = position + name.utf8.count
        guard end < bytes.count, zip(bytes[position..<end], name.utf8).allSatisfy({ $0 | 0x20 == $1 }) else { return false }
        return Self.isSpace(bytes[end]) || bytes[end] == UInt8(ascii: "/") || bytes[end] == UInt8(ascii: ">")
    }

    /// The tag at `start`, if there is one and it has an end.
    private func tag(at start: Int) -> Tag? {
        let isClosing = starts("</", at: start)
        let nameStart = start + (isClosing ? 2 : 1)
        guard nameStart < bytes.count, Self.isLetter(bytes[nameStart]) else { return nil }
        let slash = UInt8(ascii: "/"), end = UInt8(ascii: ">"), equals = UInt8(ascii: "=")

        func skip(from position: Int, while condition: (UInt8) -> Bool) -> Int {
            bytes[position...].firstIndex { !condition($0) } ?? bytes.count
        }

        let nameEnd = skip(from: nameStart) { !Self.isSpace($0) && $0 != slash && $0 != end }
        let name = String(decoding: bytes[nameStart..<nameEnd], as: UTF8.self).lowercased()
        let keepsAttributes = Self.elementsWithAttributes.contains(name)
        var attributes: [String: String] = [:]
        var position = nameEnd
        while true {
            position = skip(from: position, while: Self.isSpace)
            guard position < bytes.count else { return nil }
            let isEmpty = bytes[position] == slash && starts("/>", at: position)
            if bytes[position] == end || isEmpty {
                return Tag(
                    name: name,
                    nameBytes: nameStart..<nameEnd,
                    range: start..<position + (isEmpty ? 2 : 1),
                    isClosing: isClosing,
                    slash: isEmpty ? position : nil,
                    attributes: attributes
                )
            }
            if bytes[position] == slash {
                position += 1
                continue
            }
            let attributeStart = position
            position = skip(from: position + 1) { !Self.isSpace($0) && $0 != slash && $0 != end && $0 != equals }
            let attribute = attributeStart..<position
            position = skip(from: position, while: Self.isSpace)
            var value = position..<position
            if position < bytes.count, bytes[position] == equals {
                position = skip(from: position + 1, while: Self.isSpace)
                guard position < bytes.count else { return nil }
                let quote = bytes[position]
                if quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") {
                    let valueEnd = skip(from: position + 1) { $0 != quote }
                    value = position + 1..<valueEnd
                    position = valueEnd + 1
                } else {
                    let valueEnd = skip(from: position) { !Self.isSpace($0) && $0 != end }
                    value = position..<valueEnd
                    position = valueEnd
                }
                guard position <= bytes.count else { return nil }
            }
            if keepsAttributes {
                let key = String(decoding: bytes[attribute], as: UTF8.self).lowercased()
                // The parser keeps the first of two attributes with one name.
                if attributes[key] == nil { attributes[key] = decoded(value) }
            }
        }
    }

    /// The text of an attribute, with characters written as numbers put in their place.
    private func decoded(_ range: Range<Int>) -> String {
        String(decoding: bytes[range], as: UTF8.self).replacing(#/&#(?:[xX]([0-9a-fA-F]+)|([0-9]+));?/#) { match in
            let code = match.output.1.flatMap { UInt32($0, radix: 16) } ?? match.output.2.flatMap { UInt32($0) }
            return code.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? String(match.output.0)
        }
    }
}
