import Foundation

/// Build version, git commit, repository, support and privacy policy metadata displayed in Settings -> About.
public struct AppBuildInfo: Sendable, Equatable {
    public static let defaultRepositoryURL = URL(string: "https://github.com/Davey-Hughes/taiyaku")!
    public static let supportURL = URL(string: "https://taiyaku.app/support")!
    public static let privacyPolicyURL = URL(string: "https://taiyaku.app/privacy")!
    public static let commitInfoKey = "TaiyakuGitCommit"
    public static let dirtyInfoKey = "TaiyakuGitDirty"
    public static let tryLaneInfoKey = "TaiyakuTryLane"
    public static let appStoreInfoKey = "TaiyakuAppStore"

    public let shortVersion: String
    public let buildNumber: String
    public let commit: String?
    public let isDirty: Bool
    public let repositoryURL: URL
    /// The lane a try app was built from; `nil` in a regular build.
    public let tryLane: String?
    /// Whether this is the App Store version, which alone sells the unlock.
    public let isAppStoreBuild: Bool

    public init(
        shortVersion: String,
        buildNumber: String,
        commit: String?,
        isDirty: Bool,
        repositoryURL: URL = defaultRepositoryURL,
        tryLane: String? = nil,
        isAppStoreBuild: Bool = false
    ) {
        let validCommit = Self.validFullHash(commit)
        self.shortVersion = shortVersion
        self.buildNumber = buildNumber
        self.commit = validCommit
        // A dirty marker without an identifiable base commit is meaningless.
        self.isDirty = validCommit != nil ? isDirty : false
        self.repositoryURL = repositoryURL
        self.tryLane = tryLane
        self.isAppStoreBuild = isAppStoreBuild
    }

    public init(
        infoDictionary: [String: Any]?,
        repositoryURL: URL = defaultRepositoryURL
    ) {
        let shortVersion = Self.nonEmptyString(infoDictionary?["CFBundleShortVersionString"]) ?? "0.1.0"
        let buildNumber = Self.nonEmptyString(infoDictionary?["CFBundleVersion"]) ?? "1"
        let commit = Self.validFullHash(infoDictionary?[Self.commitInfoKey] as? String)
        let dirty = Self.parseBool(infoDictionary?[Self.dirtyInfoKey])

        self.init(
            shortVersion: shortVersion,
            buildNumber: buildNumber,
            commit: commit,
            isDirty: dirty,
            repositoryURL: repositoryURL,
            tryLane: Self.nonEmptyString(infoDictionary?[Self.tryLaneInfoKey]),
            isAppStoreBuild: Self.isBooleanTrue(infoDictionary?[Self.appStoreInfoKey])
        )
    }

    /// Whether to show what is of use for a try of a branch, and not for a reader.
    var isTryApp: Bool { tryLane != nil }

    public static var main: AppBuildInfo {
        AppBuildInfo(infoDictionary: Bundle.main.infoDictionary)
    }

    /// Returns `raw` when it is a 40-character lowercase hexadecimal SHA-1 hash, otherwise `nil`.
    ///
    /// Matches the server's `about::full_hash` rule so short hashes, uppercase strings, or
    /// placeholder text never link to or claim an unidentifiable commit.
    public static func validFullHash(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count == 40 else {
            return nil
        }
        let isLowercaseHex = raw.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
        }
        return isLowercaseHex ? raw : nil
    }

    public var versionDisplay: String {
        "\(shortVersion) (\(buildNumber))"
    }

    public var shortCommit: String? {
        commit.map { String($0.prefix(7)) }
    }

    public var commitDisplay: String {
        guard let shortCommit else {
            return "Unknown build"
        }
        return isDirty ? "\(shortCommit) (uncommitted changes)" : shortCommit
    }

    public var commitAccessibilityLabel: String {
        guard let shortCommit else {
            return "Unknown build"
        }
        return isDirty ? "Build \(shortCommit), with uncommitted changes" : "Build \(shortCommit)"
    }

    public var commitURL: URL? {
        guard let commit else {
            return nil
        }
        return repositoryURL
            .appending(component: "commit", directoryHint: .isDirectory)
            .appending(component: commit, directoryHint: .notDirectory)
    }

    public var repositoryDisplayHostPath: String {
        Self.displayHostPath(of: repositoryURL)
    }

    public static var supportDisplayHostPath: String {
        displayHostPath(of: supportURL)
    }

    public static var privacyPolicyDisplayHostPath: String {
        displayHostPath(of: privacyPolicyURL)
    }

    private static func displayHostPath(of url: URL) -> String {
        guard let host = url.host() else {
            return url.absoluteString
        }
        let trimmedPath = url.path().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmedPath.isEmpty ? host : "\(host)/\(trimmedPath)"
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else {
            return nil
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Takes neither text nor a number, which Swift would turn into a Boolean: a copy that is taken for the App Store
    /// version by mistake would lock.
    private static func isBooleanTrue(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    private static func parseBool(_ value: Any?) -> Bool {
        switch value {
        case let flag as Bool:
            return flag
        case let number as NSNumber:
            return number.boolValue
        case let string as String:
            switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes":
                return true
            default:
                return false
            }
        default:
            return false
        }
    }
}
