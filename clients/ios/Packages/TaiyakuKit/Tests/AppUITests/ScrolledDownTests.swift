import CoreGraphics
import Testing
@testable import AppUI

/// When a list counts as scrolled down. Distances are how far it stands below its top, and are negative in a pull.
struct ScrolledDownTests {
    @Test("A list is scrolled down once it stands more than 44 points below its top")
    func leavesItsTop() {
        var state = ScrolledDownState()
        for distance in [-160, 0, 1, 44] as [CGFloat] {
            #expect(!state.isPastLimit(at: distance))
            #expect(state.settle(at: distance, isAtRest: false) == nil)
        }
        #expect(state.isPastLimit(at: 44.5))
        #expect(state.settle(at: 44.5, isAtRest: false) == true)
        #expect(state.isScrolledDown)
        #expect(!state.isPastLimit(at: 5000))
        #expect(state.settle(at: 5000, isAtRest: false) == nil)
    }

    @Test("A list is back once it stands within one point of its top, or lower than that", arguments: [
        1, 0, -60,
    ] as [CGFloat])
    func comesBack(distance: CGFloat) {
        var state = scrolledDown()
        for distance in [44, 1.5] as [CGFloat] {
            #expect(!state.isPastLimit(at: distance))
            #expect(state.settle(at: distance, isAtRest: true) == nil)
        }
        #expect(state.isPastLimit(at: distance))
        #expect(state.settle(at: distance, isAtRest: true) == false)
        #expect(!state.isScrolledDown)
    }

    @Test("A list that still moves at its top is back only when it rests there")
    func waitsForRest() {
        var state = scrolledDown()
        #expect(state.settle(at: 0, isAtRest: false) == nil)
        #expect(state.isScrolledDown)
        #expect(state.isPastLimit(at: 0))
        #expect(state.settle(at: 0, isAtRest: true) == false)
    }

    @Test("A list that goes away while scrolled down counts as back, and is told once")
    func goesAway() {
        var state = scrolledDown()
        #expect(state.goAway() == false)
        #expect(!state.isScrolledDown)
        #expect(state.goAway() == nil)
        // Nothing is left of where it stood, so the next look counts from the top again.
        #expect(state.settle(at: 300, isAtRest: true) == true)
    }

    private func scrolledDown() -> ScrolledDownState {
        var state = ScrolledDownState()
        _ = state.settle(at: 300, isAtRest: true)
        return state
    }
}
