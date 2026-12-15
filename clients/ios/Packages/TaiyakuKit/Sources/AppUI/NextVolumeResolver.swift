import Foundation
import CoreModels

/// Resolved next volume in a series along with an optional carried edition key and reader banner hint.
public struct NextVolumeResolution: Sendable, Equatable {
    public let nextVolume: Volume
    public let carriedEditionKey: String?
    public let hint: NextVolumeHint

    public init(
        nextVolume: Volume,
        carriedEditionKey: String?,
        hint: NextVolumeHint
    ) {
        self.nextVolume = nextVolume
        self.carriedEditionKey = carriedEditionKey
        self.hint = hint
    }
}

/// Pure-Swift resolver for finding the next same-media-kind volume and carried edition in a series.
public enum NextVolumeResolver {
    /// Returns a concise display label for a volume (`"Vol. N"` when numbered, else trimmed title or `"this volume"`).
    public static func shortLabel(for volume: Volume) -> String {
        if let number = volume.volumeNumber, number.isFinite, number > 0 {
            let formatted: String
            if number.truncatingRemainder(dividingBy: 1) == 0, number < Double(Int.max) {
                formatted = "\(Int(number))"
            } else {
                formatted = "\(number)"
            }
            return "Vol. \(formatted)"
        }
        let trimmedTitle = volume.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTitle.isEmpty ? "this volume" : trimmedTitle
    }

    /// Resolves the immediate next volume matching `activeMediaKind` after `currentVolume` in `orderedSeriesVolumes`.
    public static func resolve(
        after currentVolume: Volume,
        in orderedSeriesVolumes: [Volume],
        activeMediaKind: MediaKind,
        activeEditionKey: String?,
        effectiveEditions: (Volume) -> [Edition]
    ) -> NextVolumeResolution? {
        resolveAdjacent(
            offset: 1,
            from: currentVolume,
            in: orderedSeriesVolumes,
            activeMediaKind: activeMediaKind,
            activeEditionKey: activeEditionKey,
            effectiveEditions: effectiveEditions
        )
    }

    /// Resolves the immediate previous volume matching `activeMediaKind` before `currentVolume` in `orderedSeriesVolumes`.
    public static func resolvePrevious(
        before currentVolume: Volume,
        in orderedSeriesVolumes: [Volume],
        activeMediaKind: MediaKind,
        activeEditionKey: String?,
        effectiveEditions: (Volume) -> [Edition]
    ) -> NextVolumeResolution? {
        resolveAdjacent(
            offset: -1,
            from: currentVolume,
            in: orderedSeriesVolumes,
            activeMediaKind: activeMediaKind,
            activeEditionKey: activeEditionKey,
            effectiveEditions: effectiveEditions
        )
    }

    private static func resolveAdjacent(
        offset: Int,
        from currentVolume: Volume,
        in orderedSeriesVolumes: [Volume],
        activeMediaKind: MediaKind,
        activeEditionKey: String?,
        effectiveEditions: (Volume) -> [Edition]
    ) -> NextVolumeResolution? {
        let matchingVolumes = orderedSeriesVolumes.filter { volume in
            if volume.id == currentVolume.id {
                return true
            }
            let editions = effectiveEditions(volume)
            return matchesMediaKind(activeMediaKind, volume: volume, editions: editions)
        }

        guard let currentIndex = matchingVolumes.firstIndex(where: { $0.id == currentVolume.id }) else {
            return nil
        }
        let targetIndex = currentIndex + offset
        guard matchingVolumes.indices.contains(targetIndex) else {
            return nil
        }

        let targetVolume = matchingVolumes[targetIndex]
        let targetFilteredEditions = effectiveEditions(targetVolume).filter { $0.mediaKind == activeMediaKind }
        let carriedEditionKey: String?
        if let activeEditionKey, targetFilteredEditions.contains(where: { $0.key == activeEditionKey }) {
            carriedEditionKey = activeEditionKey
        } else {
            carriedEditionKey = nil
        }

        let hint = NextVolumeHint(
            volumeID: targetVolume.id,
            currentShortLabel: shortLabel(for: currentVolume),
            nextShortLabel: shortLabel(for: targetVolume),
            nextVolumeTitle: targetVolume.title
        )

        return NextVolumeResolution(
            nextVolume: targetVolume,
            carriedEditionKey: carriedEditionKey,
            hint: hint
        )
    }

    private static func matchesMediaKind(
        _ mediaKind: MediaKind,
        volume: Volume,
        editions: [Edition]
    ) -> Bool {
        switch mediaKind {
        case .epub:
            return volume.mediaKind == .epub || editions.contains { $0.mediaKind == .epub }
        case .comic:
            return volume.mediaKind == .comic || editions.contains { $0.mediaKind == .comic }
        }
    }
}
