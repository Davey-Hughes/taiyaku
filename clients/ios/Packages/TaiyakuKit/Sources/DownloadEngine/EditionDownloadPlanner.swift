import Foundation
import CoreModels

/// Result of resolving which edition(s) of a volume should be downloaded.
public enum EditionDownloadDecision: Sendable, Equatable, Hashable {
    case needsUserSelection([Edition])
    case enqueue([Edition])
}

/// Resolves which editions to enqueue for download according to `MultiEditionDownloadPolicy`.
public enum EditionDownloadPlanner {
    /// Resolves download targets for `volume` given its available `editions`, the currently
    /// active edition key (if any), and the user's `MultiEditionDownloadPolicy`.
    public static func resolveEditions(
        for volume: Volume,
        editions: [Edition],
        activeEditionKey: String?,
        policy: MultiEditionDownloadPolicy
    ) -> EditionDownloadDecision {
        _ = volume
        let eligibleEditions = editions.filter { edition in
            switch edition.mediaKind {
            case .comic, .epub:
                return true
            }
        }
        guard !eligibleEditions.isEmpty else {
            return .enqueue([])
        }
        guard eligibleEditions.count > 1 else {
            return .enqueue(eligibleEditions)
        }

        switch policy {
        case .prompt:
            return .needsUserSelection(eligibleEditions)
        case .defaultOnly:
            if let activeEditionKey,
               let active = eligibleEditions.first(where: { $0.key == activeEditionKey })
            {
                return .enqueue([active])
            }
            if let defaultEdition = eligibleEditions.first(where: \.isDefault) {
                return .enqueue([defaultEdition])
            }
            return .enqueue([eligibleEditions[0]])
        case .allEditions:
            return .enqueue(eligibleEditions)
        }
    }
}
