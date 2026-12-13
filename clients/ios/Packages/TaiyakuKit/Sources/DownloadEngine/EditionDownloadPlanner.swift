import Foundation
import CoreModels

/// Result of resolving which edition(s) of a volume should be downloaded.
public enum EditionDownloadDecision: Sendable, Equatable, Hashable {
    case needsUserSelection([Edition])
    case enqueue([Edition])
}

/// Resolves which comic editions to enqueue for download according to `MultiEditionDownloadPolicy`.
public enum EditionDownloadPlanner {
    /// Resolves download targets for `volume` given its available `editions`, the currently
    /// active edition key (if any), and the user's `MultiEditionDownloadPolicy`.
    ///
    /// Non-comic editions (such as `.epub`) are always skipped for v1 manga downloads.
    public static func resolveEditions(
        for volume: Volume,
        editions: [Edition],
        activeEditionKey: String?,
        policy: MultiEditionDownloadPolicy
    ) -> EditionDownloadDecision {
        _ = volume
        let comicEditions = editions.filter { $0.mediaKind == .comic }
        guard !comicEditions.isEmpty else {
            return .enqueue([])
        }
        guard comicEditions.count > 1 else {
            return .enqueue(comicEditions)
        }

        switch policy {
        case .prompt:
            return .needsUserSelection(comicEditions)
        case .defaultOnly:
            if let activeEditionKey,
               let active = comicEditions.first(where: { $0.key == activeEditionKey })
            {
                return .enqueue([active])
            }
            if let defaultEdition = comicEditions.first(where: \.isDefault) {
                return .enqueue([defaultEdition])
            }
            return .enqueue([comicEditions[0]])
        case .allEditions:
            return .enqueue(comicEditions)
        }
    }
}
