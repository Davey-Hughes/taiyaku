#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import ReaderEngine

extension ReaderOnScreenTests {
    @Suite
    @MainActor
    struct ReaderMeasurerTests {
        private struct StubProvider: PageProvider, Sendable {
            let pageCount: Int
            let data: Data
            func pageData(at index: Int) async throws -> Data { data }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { (20, 30) }
        }

        private static func edition(_ key: String, pageCount: Int = 20) -> Edition {
            Edition(
                id: "v1:\(key)", key: key, label: key, pageCount: pageCount, isDefault: key == "raw", mediaKind: .comic,
                volumeID: "v1"
            )
        }

        @Observable
        final class Model {
            var measurer: PageMeasurer?
        }

        private struct Host: View {
            let model: Model
            var editions = [edition("raw")]
            var page = Data()

            var body: some View {
                MangaReaderView(
                    volume: Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Volume 1", editions: editions),
                    editions: editions,
                    providerFactory: { StubProvider(pageCount: $0.pageCount, data: page) },
                    pageMeasurer: model.measurer
                )
            }
        }

        private func reader(in parent: UIViewController) -> MangaReaderViewController? {
            for child in parent.children {
                if let match = child as? MangaReaderViewController ?? reader(in: child) {
                    return match
                }
            }
            return nil
        }

        private func wait(
            sourceLocation: SourceLocation = #_sourceLocation,
            for condition: () -> Bool
        ) async throws {
            for _ in 0..<500 where !condition() {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(condition(), sourceLocation: sourceLocation)
        }

        /// Turning page matching off has to reach a reader that is open.
        @Test func aReaderMeasuresWithWhatItsViewWasLastGiven() async throws {
            let model = Model()
            let first = PageMeasurer(cache: PageMatchCache(store: nil))
            model.measurer = first
            let hosting = UIHostingController(rootView: Host(model: model))
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            hosting.view.layoutIfNeeded()
            try await wait { reader(in: hosting) != nil }
            let controller = try #require(reader(in: hosting))
            #expect(controller.pageMeasurer === first)

            model.measurer = nil
            try await wait { controller.pageMeasurer == nil }

            let second = PageMeasurer(cache: PageMatchCache(store: nil))
            model.measurer = second
            try await wait { controller.pageMeasurer === second }
            #expect(reader(in: hosting) === controller)
        }

        /// Each press changes the reader's state, and SwiftUI then sets the app's measurer again.
        @Test func thePaintBenchsMeasurersHoldWhileItRunsAndTheAppsComesBack() async throws {
            let model = Model()
            let first = PageMeasurer(cache: PageMatchCache(store: nil))
            model.measurer = first
            let size = CGSize(width: 20, height: 30)
            let page = UIGraphicsImageRenderer(size: size).pngData { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            let editions = ["raw", "en"].map { Self.edition($0, pageCount: PaintBench.pagesNeeded) }
            let hosting = UIHostingController(rootView: Host(model: model, editions: editions, page: page))
            // Wide enough for Compare Editions, whose rounds follow Single's.
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            hosting.view.layoutIfNeeded()
            try await wait { reader(in: hosting) != nil }
            let controller = try #require(reader(in: hosting))
            try await wait { controller.hasPainted(editionKey: "raw", page: 0) }

            let second = PageMeasurer(cache: PageMatchCache(store: nil))
            let third = PageMeasurer(cache: PageMatchCache(store: nil))
            // By round, the measurers the reader had at its presses.
            var used: [String: [PageMeasurer?]] = [:]
            let bench = PaintBench(
                controller: controller,
                rest: {},
                output: { line in
                    guard let match = line.firstMatch(of: /"layout":"([a-z]+)","round":([0-9]+)/) else { return }
                    let round = "\(match.1) \(match.2)"
                    used[round, default: []].append(controller.pageMeasurer)
                    if round == "single 2" { model.measurer = second }
                    if round == "compare 2" { model.measurer = third }
                    if round == "compare 4" { controller.cancelAllWork() }
                },
                keepScreenOn: { _ in }
            )
            await bench.run()

            #expect(used.mapValues(\.count) == [
                "single 1": 79, "single 2": 79, "single 3": 79, "single 4": 79, "single 5": 79, "single 6": 20,
                "compare 1": 44, "compare 2": 44, "compare 3": 44, "compare 4": 1,
            ])
            let rounds = used.mapValues { Set($0.map { $0.map(ObjectIdentifier.init) }) }
            for off in ["single 2", "single 4", "compare 2", "compare 4"] { #expect(rounds[off] == [nil]) }
            let own = ["single 1", "single 3", "single 5", "compare 1", "compare 3"].compactMap { round in
                rounds[round]?.count == 1 ? rounds[round]?.first ?? nil : nil
            }
            // Kept alive in `used`, so none can have another's address.
            #expect(Set(own + [first, second, third].map(ObjectIdentifier.init)).count == 8)
            #expect(controller.pageMeasurer === third)
        }
    }
}
#endif
