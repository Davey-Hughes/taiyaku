import Foundation

/// Which images in an archive are listed as its pages.
public enum ArchivePageListing: Sendable {
    /// The server's list and nothing else, for a copy downloaded from a Taiyaku server: its
    /// saved positions are the server's page numbers.
    case server
    /// Every page the device can load, for any other archive. No server numbers its pages, so
    /// this adds the formats only the device decodes and keeps each page that shares a name.
    case device
}

/// Which archive entries are pages, and in what order. The server derives the
/// same list (crates/taiyaku-read: `pages::is_listed_page`, `naming::natural_cmp`)
/// and saved positions are page numbers, so both sides must agree entry for
/// entry. docs/contracts/archive-pages.json holds the shared cases.
enum ArchivePageRules {
    static let serverImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "bmp", "avif", "tif", "tiff", "jxl",
    ]
    /// What ImageIO decodes and the server does not list.
    private static let deviceImageExtensions: Set<String> = ["heic"]

    static func isPagePath(_ path: String, listing: ArchivePageListing) -> Bool {
        // By scalar: a combining mark after "/" or "." makes one Character with it, and hides it.
        let scalars = path.unicodeScalars
        if scalars.starts(with: "__MACOSX".unicodeScalars) { return false }
        let base = scalars.lastIndex(of: "/").map { scalars[scalars.index(after: $0)...] } ?? scalars[...]
        guard let dot = base.lastIndex(of: "."), base.first != "." else { return false }
        let ext = String(base[base.index(after: dot)...]).lowercased()
        return serverImageExtensions.contains(ext) || (listing == .device && deviceImageExtensions.contains(ext))
    }

    /// A name as bytes whose plain byte order is the server's `natural_cmp`, so that sorting parses
    /// each name once and not at every comparison. Digit runs compare as numbers (with an attached
    /// `.digits` fraction), other runs case-insensitively by code point, a digit run sorts before
    /// text, and a name that is a prefix of another comes first.
    private static func sortKey(_ name: String) -> [UInt8] {
        let bytes = Array(name.utf8)
        func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
        var key: [UInt8] = []
        var i = 0
        while i < bytes.count {
            let start = i
            if isDigit(bytes[i]) {
                while i < bytes.count, isDigit(bytes[i]) { i += 1 }
                // A decimal point joins the number only when digits follow it.
                if i + 1 < bytes.count, bytes[i] == 0x2E, isDigit(bytes[i + 1]) {
                    i += 1
                    while i < bytes.count, isDigit(bytes[i]) { i += 1 }
                }
                let number = nearestDouble(to: bytes[start..<i])
                // Below every text byte, so a number comes before text and ends a run of it.
                key.append(0)
                // The bit patterns of numbers that are not negative are in the numbers' order.
                withUnsafeBytes(of: number.bitPattern.bigEndian) { key.append(contentsOf: $0) }
            } else {
                while i < bytes.count, !isDigit(bytes[i]) { i += 1 }
                // UTF-8 stops at F4, so there is room to keep 0 for numbers.
                key.append(contentsOf: lowercased(bytes[start..<i]).lazy.map { $0 + 1 })
            }
        }
        return key
    }

    /// The double nearest a digit run of any length, which may hold one decimal point: what the
    /// server's `parse::<f64>` gives. The system's parser stops the process on some long numbers, so
    /// it is never given more than 19 digits.
    private static func nearestDouble(to run: ArraySlice<UInt8>) -> Double {
        if run.count <= 19 { return Double(String(decoding: run, as: UTF8.self)) ?? .infinity }
        let fractionCount = run.firstIndex(of: 0x2E).map { run.endIndex - $0 - 1 } ?? 0
        let digits = run.filter { $0 != 0x2E }.drop { $0 == 0x30 }.map { UInt64($0 - 0x30) }

        // Doubles are too far apart for more than one rounding boundary to fit in a step of the 18th
        // digit, so the number rounds to where one end of its step does. `strtod` because
        // `Double(_:)` gives half the right value for some numbers that round up to 2^-1021.
        let head = digits.prefix(18).reduce(0) { $0 * 10 + $1 }
        let exponent = max(digits.count - 18, 0) - fractionCount
        let low = strtod("\(head)e\(exponent)", nil)
        let high = strtod("\(head + 1)e\(exponent)", nil)
        if digits.count <= 18 || low == high { return low }

        // The boundary is halfway between the two. It has 768 digits at most, so past 800 all that
        // matters is whether anything but zeros follows.
        var kept = digits.prefix(800)
        if digits.dropFirst(800).contains(where: { $0 != 0 }) { kept.append(1) }
        var number: [UInt64] = []
        for digit in kept { multiply(&number, by: 10, adding: digit) }
        // (2 * significand + 1) * 2^twos, with both sides scaled up to whole numbers.
        let significand = low.significandBitPattern | (low.isNormal ? 1 << 52 : 0)
        let twos = Int(max(low.exponentBitPattern, 1)) - 1076
        var boundary = [2 * significand + 1]
        multiply(&boundary, by: 10, times: kept.count - digits.count + fractionCount)
        multiply(&boundary, by: 2, times: twos)
        multiply(&number, by: 2, times: -twos)

        if number == boundary { return significand % 2 == 0 ? low : high }
        let isBelow = number.count == boundary.count
            ? number.reversed().lexicographicallyPrecedes(boundary.reversed())
            : number.count < boundary.count
        return isBelow ? low : high
    }

    /// Multiplies a whole number held as 64-bit words, lowest first with no zero word on top.
    private static func multiply(_ words: inout [UInt64], by factor: UInt64, adding addend: UInt64 = 0) {
        var carry = addend
        for i in words.indices {
            let product = words[i].multipliedFullWidth(by: factor)
            let (low, overflow) = product.low.addingReportingOverflow(carry)
            words[i] = low
            carry = product.high + (overflow ? 1 : 0)
        }
        if carry > 0 { words.append(carry) }
    }

    /// Multiplies by `base` once for each of `times`, which does nothing when it is not positive.
    private static func multiply(_ words: inout [UInt64], by base: UInt64, times: Int) {
        var left = times
        while left > 0 {
            var factor = base
            left -= 1
            while left > 0, factor <= UInt64.max / base {
                factor *= base
                left -= 1
            }
            multiply(&words, by: factor)
        }
    }

    /// Lowercases as Rust's `to_lowercase`, which maps a capital sigma that ends a word to the final
    /// form where Swift's does not.
    private static func lowercased(_ text: ArraySlice<UInt8>) -> [UInt8] {
        // Most names are ASCII alone, and the mapping below makes a String for every scalar.
        if text.allSatisfy({ $0 < 0x80 }) {
            return text.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 }
        }
        let run = Array(String(decoding: text, as: UTF8.self).unicodeScalars)
        func meetsCased(_ scalars: some Sequence<Unicode.Scalar>) -> Bool {
            scalars.first { !$0.properties.isCaseIgnorable }?.properties.isCased ?? false
        }
        return run.indices.flatMap { i in
            if run[i] == "\u{3A3}", meetsCased(run[..<i].reversed()), !meetsCased(run[(i + 1)...]) {
                return "\u{3C2}".utf8
            }
            return run[i].properties.lowercaseMapping.utf8
        }
    }

    /// Sorts naturally, keeping archive order between names the comparison calls equal
    /// (the server's sort is stable).
    static func sortedNaturally<T>(_ items: [T], path: (T) -> String) -> [T] {
        items.enumerated().map { (key: sortKey(path($0.element)), offset: $0.offset, element: $0.element) }
            .sorted { l, r in
                let order = memcmp(l.key, r.key, min(l.key.count, r.key.count))
                return order == 0 ? (l.key.count, l.offset) < (r.key.count, r.offset) : order < 0
            }
            .map(\.element)
    }
}
