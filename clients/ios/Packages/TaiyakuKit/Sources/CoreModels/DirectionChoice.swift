import Foundation

/// Scope-free key identifying a reading-direction preference target.
/// Account and source scoping live outside these keys.
public enum DirectionTarget: Codable, Hashable, Sendable {
    case global
    case library(Int)
    case series(Int)
    case work(slug: String)
    case localSource
    case localLibrary(String)
    case localSeries(String)
    case localTitle(String)

    /// `true` when this target identifies an individual series or standalone work/title
    /// rather than a global, library, or local-source default.
    public var isItemTarget: Bool {
        switch self {
        case .series, .work, .localSeries, .localTitle:
            return true
        case .global, .library, .localSource, .localLibrary:
            return false
        }
    }
}

/// Resolved reading direction separating an explicit pin from the inherited fallback.
/// Keeping `override` independent ensures a pin equal to today's inherited direction
/// survives later changes to its parent.
public struct DirectionChoice: Codable, Hashable, Sendable {
    public let override: ReadingDirection?
    public let inherited: ReadingDirection

    /// Effective direction applied when opening or navigating a comic.
    public var effective: ReadingDirection {
        override ?? inherited
    }

    public init(override: ReadingDirection? = nil, inherited: ReadingDirection) {
        self.override = override
        self.inherited = inherited
    }
}

/// Resolution inputs for a single item: its own target (if known) and the libraries it belongs to.
public struct DirectionContext: Codable, Hashable, Sendable {
    public var target: DirectionTarget?
    public var libraries: Set<DirectionTarget>

    public init(
        target: DirectionTarget? = nil,
        libraries: Set<DirectionTarget> = []
    ) {
        self.target = target
        self.libraries = libraries
    }

    /// Resolves the item's override and inherited direction without mutating preferences.
    /// Non-source library targets win when all configured ones agree; unconfigured libraries
    /// or conflicts fall back to `.localSource` (when present in `libraries` and configured),
    /// and otherwise to `global`. A nil `target` never reads a stored override.
    public func resolve(
        global: ReadingDirection,
        choices: [DirectionTarget: ReadingDirection]
    ) -> DirectionChoice {
        let nonSourceLibraries = libraries.filter { $0 != .localSource }
        let configuredLibraryChoices = Set(nonSourceLibraries.compactMap { choices[$0] })
        let sourceFallback: ReadingDirection = if libraries.contains(.localSource),
            let sourceChoice = choices[.localSource]
        {
            sourceChoice
        } else {
            global
        }
        let inherited: ReadingDirection = if configuredLibraryChoices.count == 1,
            let agreed = configuredLibraryChoices.first
        {
            agreed
        } else {
            sourceFallback
        }
        let override = target.flatMap { choices[$0] }
        return DirectionChoice(override: override, inherited: inherited)
    }
}
