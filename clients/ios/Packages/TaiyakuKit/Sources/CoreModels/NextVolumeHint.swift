import Foundation

/// Lightweight descriptor passed into reader views to preview and jump to the next volume in a series.
public struct NextVolumeHint: Sendable, Equatable {
    public let volumeID: String
    public let currentShortLabel: String
    public let nextShortLabel: String
    public let nextVolumeTitle: String

    public init(
        volumeID: String,
        currentShortLabel: String,
        nextShortLabel: String,
        nextVolumeTitle: String
    ) {
        self.volumeID = volumeID
        self.currentShortLabel = currentShortLabel
        self.nextShortLabel = nextShortLabel
        self.nextVolumeTitle = nextVolumeTitle
    }
}
