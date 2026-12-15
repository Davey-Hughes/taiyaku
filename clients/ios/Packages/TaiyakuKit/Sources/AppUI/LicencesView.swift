import Foundation
#if canImport(UIKit)
import SwiftUI
#endif

/// A software or font work whose licence is bundled with the iOS app.
public struct LicensedWork: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let name: String
    public let spdxID: String
    public let terms: String
    public let resourceName: String

    public init(
        id: String,
        name: String,
        spdxID: String,
        terms: String,
        resourceName: String
    ) {
        self.id = id
        self.name = name
        self.spdxID = spdxID
        self.terms = terms
        self.resourceName = resourceName
    }

    /// Ordered catalog of Taiyaku and the third-party components bundled in the iOS app.
    public static let all: [LicensedWork] = [
        LicensedWork(
            id: "taiyaku",
            name: "taiyaku",
            spdxID: "GPL-3.0-or-later",
            terms: "taiyaku is licensed under the GNU General Public License, version 3 or any later version (GPL-3.0-or-later).",
            resourceName: "taiyaku-LICENSE"
        ),
        LicensedWork(
            id: "grdb-swift",
            name: "GRDB.swift",
            spdxID: "MIT",
            terms: "The SQLite toolkit used for local catalog, download, and reading progress storage, licensed under the MIT License (MIT).",
            resourceName: "GRDB-LICENSE"
        ),
        LicensedWork(
            id: "zipfoundation",
            name: "ZIPFoundation",
            spdxID: "MIT",
            terms: "The ZIP archive library used to read CBZ comics and EPUB books, licensed under the MIT License (MIT).",
            resourceName: "ZIPFoundation-LICENSE"
        ),
        LicensedWork(
            id: "shippori-mincho-b1",
            name: "Shippori Mincho B1",
            spdxID: "OFL-1.1",
            terms: "The typeface from which the 対訳 kanji glyphs in the Taiyaku app icons are set, licensed under the SIL Open Font License, version 1.1 (OFL-1.1).",
            resourceName: "ShipporiMinchoB1-OFL"
        ),
    ]

    /// Concise summary shown on the Settings -> Licences row.
    public static var summaryLabel: String {
        guard let primary = all.first else {
            return ""
        }
        let otherCount = all.count - 1
        guard otherCount > 0 else {
            return primary.spdxID
        }
        let suffix = otherCount == 1 ? "other" : "others"
        return "\(primary.spdxID) & \(otherCount) \(suffix)"
    }

    /// Loads the verbatim UTF-8 licence text from the `Licences` resource directory.
    public func loadText(from bundle: Bundle? = nil) -> String? {
        let resolvedBundle = bundle ?? .module
        let url =
            resolvedBundle.url(forResource: resourceName, withExtension: "txt", subdirectory: "Licences")
            ?? resolvedBundle.url(forResource: resourceName, withExtension: "txt")
        guard let url else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}

#if canImport(UIKit)
/// Lists bundled software and font licences with navigation to each verbatim text.
@MainActor
public struct LicencesView: View {
    private let works: [LicensedWork]

    public init(works: [LicensedWork] = LicensedWork.all) {
        self.works = works
    }

    public var body: some View {
        List {
            Section {
                ForEach(works) { work in
                    NavigationLink {
                        LicenceDetailView(work: work)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            ViewThatFits(in: .horizontal) {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(work.name)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: true, vertical: false)
                                    Spacer(minLength: 8)
                                    Text(work.spdxID)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(work.name)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                    Text(work.spdxID)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(work.terms)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("Licences")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Displays the summary terms and full verbatim licence text for a `LicensedWork`.
@MainActor
public struct LicenceDetailView: View {
    private let work: LicensedWork
    private let licenceText: String?

    public init(work: LicensedWork, bundle: Bundle? = nil) {
        self.work = work
        self.licenceText = work.loadText(from: bundle)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(work.terms)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                    Text("SPDX: \(work.spdxID)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()

                if let licenceText {
                    Text(licenceText)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("The licence text could not be loaded.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(work.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
