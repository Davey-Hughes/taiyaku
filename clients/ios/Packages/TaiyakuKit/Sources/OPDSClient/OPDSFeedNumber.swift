import Foundation

/// Reads the numbers of a feed, which can be of any length.
///
/// The system's parser stops the process on some long ones, whether `Double(_:)`, `strtod` or
/// `JSONDecoder` calls it. It is never given more than 19 characters, more than a double can hold.
enum OPDSFeedNumber {
    private static let maxLength = 19

    /// The number in `text`, or `nil` when there is none or it is too large to be a volume's.
    static func value(of text: some StringProtocol) -> Double? {
        guard let short = shortened(Array(text.utf8)[...]),
              let number = Double(String(decoding: short, as: UTF8.self)),
              number.isFinite
        else {
            return nil
        }
        return number
    }

    /// `json` with each long number cut to the digits that count, or `null` in its place when its
    /// size is in the part that would be lost.
    static func shorteningNumbers(in json: Data) throws -> Data {
        // The system reads UTF-16 too, where the digits below would not stand side by side.
        guard !json.contains(0) else {
            throw OPDSError.invalidFeed("The JSON is not UTF-8")
        }
        let bytes = [UInt8](json)
        var result: [UInt8] = []
        var copied = 0
        var index = 0
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "\"") {
                index += 1
                while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
                    index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
                }
                index += 1
                continue
            }
            let start = index
            while index < bytes.count, isNumberByte(bytes[index]) { index += 1 }
            if index - start > maxLength {
                result += bytes[copied..<start]
                result += shortened(bytes[start..<index]) ?? Array("null".utf8)[...]
                copied = index
            }
            index = max(index, start + 1)
        }
        return copied == 0 ? json : Data(result + bytes[copied...])
    }

    /// `nil` when cutting `number` would change its size: a long whole part, or an exponent.
    private static func shortened(_ number: ArraySlice<UInt8>) -> ArraySlice<UInt8>? {
        guard number.count > maxLength else { return number }
        let kept = number.prefix(maxLength)
        let hasPoint = kept.dropLast().contains(UInt8(ascii: "."))
        let hasExponent = number.contains { [0x45, 0x65].contains($0) }
        let restIsDigits = number.dropFirst(maxLength).allSatisfy { (0x30...0x39).contains($0) }
        return hasPoint && !hasExponent && restIsDigits ? kept : nil
    }

    private static func isNumberByte(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || [0x2B, 0x2D, 0x2E, 0x45, 0x65].contains(byte)
    }
}
