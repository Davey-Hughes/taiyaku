/// Writes a label of a host name the way DNS carries it (RFC 3492 and RFC 5890).
///
/// `URL` and `URLComponents` can do this too, but not in the same way on every version of iOS, and a
/// source whose host compares unequal to itself cannot be signed in to.
enum Punycode {
    private static let (base, tMin, tMax, skew, damp) = (36, 1, 26, 38, 700)

    /// `bücher` becomes `xn--bcher-kva`. A label that is ASCII already stays as it is.
    static func asciiLabel(_ label: String) -> String {
        let input = label.unicodeScalars.map { Int($0.value) }
        let basic = input.filter { $0 < 0x80 }
        guard basic.count < input.count else { return label }

        var output = label.unicodeScalars.filter(\.isASCII).map(Character.init)
        if !output.isEmpty { output.append("-") }
        var (n, delta, bias, handled) = (0x80, 0, 72, basic.count)
        while handled < input.count {
            let next = input.filter { $0 >= n }.min() ?? n
            delta += (next - n) * (handled + 1)
            n = next
            for codePoint in input {
                if codePoint < n { delta += 1 }
                guard codePoint == n else { continue }
                var q = delta
                var k = base
                while true {
                    let threshold = min(max(k - bias, tMin), tMax)
                    if q < threshold { break }
                    output.append(digit(threshold + (q - threshold) % (base - threshold)))
                    q = (q - threshold) / (base - threshold)
                    k += base
                }
                output.append(digit(q))
                bias = adapt(delta, count: handled + 1, isFirst: handled == basic.count)
                delta = 0
                handled += 1
            }
            delta += 1
            n += 1
        }
        return "xn--" + String(output)
    }

    private static func digit(_ value: Int) -> Character {
        Character(UnicodeScalar(UInt8(value < 26 ? value + 97 : value - 26 + 48)))
    }

    private static func adapt(_ delta: Int, count: Int, isFirst: Bool) -> Int {
        var delta = isFirst ? delta / damp : delta / 2
        delta += delta / count
        var k = 0
        while delta > (base - tMin) * tMax / 2 {
            delta /= base - tMin
            k += base
        }
        return k + (base - tMin + 1) * delta / (delta + skew)
    }
}
