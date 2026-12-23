/// The accent colours a try app's build puts in its `Info.plist`, so that it cannot be taken for the
/// regular app.
public struct TryAppColors: Sendable, Equatable {
    public static let accentInfoKey = "TaiyakuTryAccent"
    public static let readerAccentInfoKey = "TaiyakuTryReaderAccent"

    public let accent: TaiyakuRGB
    public let readerAccent: TaiyakuRGB

    /// `nil` unless both colours are there, so a build is never half one colour and half the other.
    public init?(infoDictionary: [String: Any]?) {
        guard let accent = (infoDictionary?[Self.accentInfoKey] as? String).flatMap(TaiyakuRGB.init(hex:)),
              let readerAccent = (infoDictionary?[Self.readerAccentInfoKey] as? String).flatMap(TaiyakuRGB.init(hex:))
        else {
            return nil
        }
        self.accent = accent
        self.readerAccent = readerAccent
    }
}
