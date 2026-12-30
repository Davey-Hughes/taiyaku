import CoreModels
import SwiftUI

enum VolumeMenuItem: Hashable {
    case read, chooseEdition, download, removeDownload, goToSeries, markRead, markUnread

    /// The items of `volume`'s menu, in the order they are drawn. `availableOffline` holds the keys of editions.
    static func items(
        for volume: Volume,
        editions: [Edition],
        availableOffline: Set<String>,
        canDownloadRemote: Bool,
        hasSeriesPage: Bool
    ) -> [VolumeMenuItem] {
        var items: [VolumeMenuItem] = [.read]
        if editions.count > 1 {
            items.append(.chooseEdition)
        }
        if canDownloadRemote, editions.contains(where: { !availableOffline.contains($0.key) }) {
            items.append(.download)
        }
        // A local import is available offline without a download, so there is none to remove.
        if editions.contains(where: \.downloadState.isCompleted) {
            items.append(.removeDownload)
        }
        if hasSeriesPage {
            items.append(.goToSeries)
        }
        if !volume.isFinished {
            items.append(.markRead)
        }
        if volume.canMarkUnread {
            items.append(.markUnread)
        }
        return items
    }

    func title(for volume: Volume) -> String {
        switch self {
        case .read: volume.isInProgress ? "Continue Reading" : "Read"
        case .chooseEdition: "Choose Edition"
        case .download: "Download"
        case .removeDownload: "Remove Download"
        case .goToSeries: "Go to Series"
        case .markRead: "Mark as Read"
        case .markUnread: "Mark as Unread"
        }
    }

    var systemImage: String {
        switch self {
        case .read: "book.fill"
        case .chooseEdition: "books.vertical"
        case .download: "arrow.down.circle"
        case .removeDownload: "trash"
        case .goToSeries: "books.vertical.fill"
        case .markRead: "checkmark.circle"
        case .markUnread: "circle"
        }
    }

    var role: ButtonRole? {
        self == .removeDownload ? .destructive : nil
    }

    var isMark: Bool {
        self == .markRead || self == .markUnread
    }
}

/// Draws the items; a divider stands before the marks.
struct VolumeMenu: View {
    @Environment(AppEnvironment.self) private var environment

    let volume: Volume
    let editions: [Edition]
    let canDownloadRemote: Bool
    let onRead: () -> Void
    let onChooseEdition: () -> Void
    let onDownload: () -> Void
    /// nil: no Go to Series.
    var onGoToSeries: (() -> Void)? = nil
    /// Called after a mark or a removed download.
    var onChanged: () -> Void = {}

    var body: some View {
        let items = menuItems(in: environment)
        ForEach(items, id: \.self) { item in
            if item == items.first(where: \.isMark) {
                Divider()
            }
            Button(role: item.role) {
                perform(item, in: environment)
            } label: {
                Label(item.title(for: volume), systemImage: item.systemImage)
            }
        }
    }

    func menuItems(in environment: AppEnvironment) -> [VolumeMenuItem] {
        let availableOffline = editions.filter { environment.isEditionAvailableOffline(volume: volume, edition: $0) }
        return VolumeMenuItem.items(
            for: volume,
            editions: editions,
            availableOffline: Set(availableOffline.map(\.key)),
            canDownloadRemote: canDownloadRemote,
            hasSeriesPage: onGoToSeries != nil
        )
    }

    func perform(_ item: VolumeMenuItem, in environment: AppEnvironment) {
        switch item {
        case .read:
            onRead()
        case .chooseEdition:
            onChooseEdition()
        case .download:
            onDownload()
        case .removeDownload:
            for edition in editions where edition.downloadState.isCompleted {
                try? environment.deleteDownload(
                    sourceID: volume.sourceID,
                    volumeID: volume.id,
                    editionKey: edition.key
                )
            }
            onChanged()
        case .goToSeries:
            onGoToSeries?()
        case .markRead:
            environment.markVolume(volume, completed: true)
            onChanged()
        case .markUnread:
            environment.markVolume(volume, completed: false)
            onChanged()
        }
    }
}
