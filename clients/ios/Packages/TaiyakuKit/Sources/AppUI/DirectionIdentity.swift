import Foundation
import CoreModels
import OPDSClient
import Storage
import TaiyakuAPI

/// Resolves stable reading-direction identity (`DirectionContext`) across Taiyaku servers,
/// OPDS catalogs, local imports, and offline downloads.
///
/// Resolution checks the persisted catalog first, then any saved `DownloadRecord.directionContext`,
/// then a safe source-specific fallback. Shared synthetic placeholders (`opds-browse`,
/// `offline-downloads`) never resolve to a persisted target.
public struct DirectionIdentity: Sendable {
    private let catalogStore: CatalogStore

    public init(catalogStore: CatalogStore) {
        self.catalogStore = catalogStore
    }

    /// Returns `true` when `seriesID` is empty or one of the shared synthetic placeholders
    /// that must remain session-only rather than saving a shared override.
    public static func isPlaceholderSeriesID(_ seriesID: String, sourceID: String) -> Bool {
        let trimmed = seriesID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return trimmed == "\(sourceID):offline-downloads"
            || trimmed == "\(sourceID):opds-browse"
            || trimmed == "offline-downloads"
            || trimmed == "opds-browse"
    }

    /// Resolves `DirectionContext` for `volume` within `source`, checking the catalog first,
    /// then `download?.directionContext`, then a safe source-specific fallback.
    public func context(
        for volume: Volume,
        source: Source,
        download: DownloadRecord? = nil
    ) -> DirectionContext {
        context(for: volume, source: source, downloadProvider: { download })
    }

    /// Resolves `DirectionContext` for `volume` within `source`, checking `CatalogStore` first
    /// and invoking `downloadProvider` only when the catalog has no authoritative match.
    public func context(
        for volume: Volume,
        source: Source,
        downloadProvider: () -> DownloadRecord?
    ) -> DirectionContext {
        if let catalogContext = catalogContext(for: volume, source: source) {
            return catalogContext
        }

        if let download = downloadProvider(),
           download.sourceID == source.id,
           download.volumeID == volume.id,
           let saved = validatedSavedContext(download.directionContext, source: source)
        {
            return saved
        }

        return fallbackContext(for: volume, source: source)
    }

    /// Resolves `DirectionContext` for `series` within `source`.
    public func context(for series: Series, source: Source) -> DirectionContext {
        contextFromResolved(
            seriesID: series.id,
            volumeID: series.standaloneVolumeID,
            source: source
        )
    }

    /// The target that `target` has become since a reader opened `volume`, because an OPDS refresh can give a series
    /// another ID meanwhile. A single book that came into a series keeps its own: what is chosen for it is not for its
    /// siblings.
    func currentTarget(_ target: DirectionTarget, of volume: Volume, source: Source) -> DirectionTarget {
        guard source.kind == .opds, let current = catalogContext(for: volume, source: source)?.target else { return target }
        switch (target, current) {
        case (.localSeries, .localSeries), (.localTitle, .localTitle): return current
        default: return target
        }
    }

    /// Computes an authoritative `DirectionContext` solely from `CatalogStore` for `download`,
    /// returning `nil` when the catalog has no record for the item so callers retain any
    /// previously saved context.
    public func authoritativeCatalogContext(
        for download: DownloadRecord,
        source: Source
    ) -> DirectionContext? {
        if let catalogVolume = try? catalogStore.fetchVolume(id: download.volumeID, includeEPUB: true),
           catalogVolume.sourceID == source.id,
           !Self.isPlaceholderSeriesID(catalogVolume.seriesID, sourceID: source.id)
        {
            return contextFromResolved(
                seriesID: catalogVolume.seriesID,
                volumeID: catalogVolume.id,
                source: source
            )
        }

        // Grid-only Taiyaku refreshes can hold `series` and `taiyaku_library_series` without
        // hydrating individual `volumes` rows; refresh memberships when the known series exists.
        if source.kind == .taiyaku, let savedTarget = download.directionContext?.target {
            let seriesID: String? = switch savedTarget {
            case let .series(remoteID):
                "\(source.id):series:\(remoteID)"
            case let .work(slug):
                "\(source.id):unfiled:\(slug)"
            default:
                nil
            }
            if let seriesID,
               (try? catalogStore.seriesExists(id: seriesID, sourceID: source.id)) == true
            {
                let libraries = taiyakuLibraryTargets(forSeriesID: seriesID, sourceID: source.id)
                return DirectionContext(target: savedTarget, libraries: libraries)
            }
        }

        return nil
    }

    // MARK: - Private Resolution

    private func catalogContext(for volume: Volume, source: Source) -> DirectionContext? {
        if let catalogVolume = try? catalogStore.fetchVolume(id: volume.id, includeEPUB: true),
           catalogVolume.sourceID == source.id,
           !Self.isPlaceholderSeriesID(catalogVolume.seriesID, sourceID: source.id)
        {
            return contextFromResolved(
                seriesID: catalogVolume.seriesID,
                volumeID: catalogVolume.id,
                source: source
            )
        }

        if !Self.isPlaceholderSeriesID(volume.seriesID, sourceID: source.id),
           (try? catalogStore.seriesExists(id: volume.seriesID, sourceID: source.id)) == true
        {
            return contextFromResolved(
                seriesID: volume.seriesID,
                volumeID: volume.id,
                source: source
            )
        }

        return nil
    }

    private func validatedSavedContext(
        _ saved: DirectionContext?,
        source: Source
    ) -> DirectionContext? {
        guard var saved else { return nil }
        switch source.kind {
        case .taiyaku:
            saved.libraries = saved.libraries.filter {
                if case .library = $0 { return true }
                return false
            }
            if let target = saved.target {
                switch target {
                case .series, .work:
                    break
                default:
                    saved.target = nil
                }
            }
            guard saved.target != nil || !saved.libraries.isEmpty else { return nil }
            return saved

        case .opds:
            saved.libraries = saved.libraries.filter {
                if case .localLibrary = $0 { return true }
                return false
            }.union([.localSource])
            if let target = saved.target {
                switch target {
                case .localSeries, .localTitle:
                    break
                default:
                    saved.target = nil
                }
            }
            guard saved.target != nil || saved.libraries.count > 1 else { return nil }
            return saved

        case .local:
            saved.libraries = [.localSource]
            if let target = saved.target {
                switch target {
                case .localSeries, .localTitle:
                    break
                default:
                    saved.target = nil
                }
            }
            guard saved.target != nil else { return nil }
            return saved
        }
    }

    private func fallbackContext(for volume: Volume, source: Source) -> DirectionContext {
        guard !Self.isPlaceholderSeriesID(volume.seriesID, sourceID: source.id) else {
            return DirectionContext(
                target: nil,
                libraries: source.kind == .taiyaku ? [] : [.localSource]
            )
        }
        return contextFromResolved(
            seriesID: volume.seriesID,
            volumeID: volume.id,
            source: source
        )
    }

    private func contextFromResolved(
        seriesID: String,
        volumeID: String?,
        source: Source
    ) -> DirectionContext {
        switch source.kind {
        case .taiyaku:
            let target = Self.taiyakuTarget(
                seriesID: seriesID,
                volumeID: volumeID,
                sourceID: source.id
            )
            let libraries = taiyakuLibraryTargets(forSeriesID: seriesID, sourceID: source.id)
            return DirectionContext(target: target, libraries: libraries)

        case .opds:
            let target = DirectionTarget(opdsSeriesID: seriesID, sourceID: source.id)
            let libraries = opdsLibraryTargets(forSeriesID: seriesID, sourceID: source.id)
            return DirectionContext(target: target, libraries: libraries)

        case .local:
            let target = Self.localTarget(
                seriesID: seriesID,
                volumeID: volumeID,
                sourceID: source.id
            )
            return DirectionContext(target: target, libraries: [.localSource])
        }
    }

    private func taiyakuLibraryTargets(forSeriesID seriesID: String, sourceID: String) -> Set<DirectionTarget> {
        guard !Self.isPlaceholderSeriesID(seriesID, sourceID: sourceID),
              let ids = try? catalogStore.libraryRemoteIDs(holdingSeriesID: seriesID, sourceID: sourceID)
        else {
            return []
        }
        return Set(ids.map(DirectionTarget.library))
    }

    private func opdsLibraryTargets(forSeriesID seriesID: String, sourceID: String) -> Set<DirectionTarget> {
        guard !Self.isPlaceholderSeriesID(seriesID, sourceID: sourceID),
              let keys = try? catalogStore.fetchOPDSLibraryRemoteKeys(forSeriesID: seriesID, sourceID: sourceID)
        else {
            return [.localSource]
        }
        return Set(keys.map(DirectionTarget.localLibrary)).union([.localSource])
    }

    private static func taiyakuTarget(
        seriesID: String,
        volumeID: String?,
        sourceID: String
    ) -> DirectionTarget? {
        guard !isPlaceholderSeriesID(seriesID, sourceID: sourceID) else {
            return nil
        }
        if let remoteSeriesID = TaiyakuClient.remoteSeriesID(fromSeriesID: seriesID, sourceID: sourceID) {
            return .series(remoteSeriesID)
        }
        let unfiledPrefix = "\(sourceID):unfiled:"
        if seriesID.hasPrefix(unfiledPrefix) {
            if let volumeID, volumeID.hasPrefix("\(sourceID):work:") {
                let slug = TaiyakuClient.workSlug(fromVolumeID: volumeID, sourceID: sourceID)
                if !slug.isEmpty {
                    return .work(slug: slug)
                }
            }
            let slug = String(seriesID.dropFirst(unfiledPrefix.count))
            if !slug.isEmpty {
                return .work(slug: slug)
            }
        }
        return nil
    }

    private static func localTarget(
        seriesID: String,
        volumeID: String?,
        sourceID: String
    ) -> DirectionTarget? {
        guard !isPlaceholderSeriesID(seriesID, sourceID: sourceID) else {
            return nil
        }
        let seriesPrefix = "\(sourceID):series:"
        if seriesID.hasPrefix(seriesPrefix) {
            let key = String(seriesID.dropFirst(seriesPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return key.isEmpty ? nil : .localSeries(key)
        }
        let standalonePrefix = "\(sourceID):standalone:"
        if seriesID.hasPrefix(standalonePrefix) {
            let key = String(seriesID.dropFirst(standalonePrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return key.isEmpty ? nil : .localTitle(key)
        }
        if let volumeID {
            let trimmed = volumeID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return .localTitle(trimmed)
            }
        }
        return nil
    }
}
