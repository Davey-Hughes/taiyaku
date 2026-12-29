import Foundation
import SwiftUI
import TaiyakuDesign
import Testing

@Suite("ForEach(mainActor:)")
@MainActor
struct MainActorForEachTests {
    private struct Item: Identifiable, Sendable {
        let id: Int
    }

    @MainActor
    private final class Names {
        private(set) var asked: [Int] = []

        func name(of item: Item) -> String {
            asked.append(item.id)
            return "Item \(item.id)"
        }
    }

    /// If the closure belonged to the main actor, Swift would end the whole test run here, not fail the test.
    @Test("Makes a row off the main thread, and its content only in the row's body")
    func rowOffTheMainThread() async {
        let names = Names()
        nonisolated(unsafe) let rows = ForEach(mainActor: [Item(id: 1), Item(id: 2)]) { item in
            Text(names.name(of: item))
        }

        let wasOnMainThread = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                _ = rows.content(Item(id: 2))
                continuation.resume(returning: Thread.isMainThread)
            }
        }

        #expect(!wasOnMainThread)
        #expect(names.asked.isEmpty)
        _ = rows.content(Item(id: 2)).body
        #expect(names.asked == [2])
    }
}
