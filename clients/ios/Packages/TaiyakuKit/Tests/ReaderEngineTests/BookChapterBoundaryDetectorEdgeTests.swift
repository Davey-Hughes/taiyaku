import Testing
@testable import ReaderEngine

@Suite(.timeLimit(.minutes(1)))
struct BookChapterBoundaryDetectorEdgeTests {
    @Test(arguments: [(0.0, 390.0, 20_000.0), (390, 0, -20_000), (0, 390, 0), (390, 0, 0)])
    func aPageLetGoOfAtAnySpeedNeverPassesItsPlace(start: Double, target: Double, velocity: Double) {
        let spring = BookSwipeSpringState(startValue: start, targetValue: target, initialVelocity: velocity)
        var distances: [Double] = []
        for step in 0...150 {
            let value = spring.evaluate(at: Double(step) / 100).value
            distances.append((target - value) * (target > start ? 1 : -1))
        }
        #expect(distances.first == 390)
        #expect(distances.last == 0)
        #expect(distances.allSatisfy { $0 >= 0 })
        #expect(distances == distances.sorted(by: >))
    }

    @Test func aPageLetGoOfInItsPlaceStaysThere() {
        let page = BookSwipeSpringState(startValue: 390, targetValue: 390, initialVelocity: 5_000).evaluate(at: 0.01)
        #expect(page.value == 390)
        #expect(page.velocity == 0)
        #expect(page.isSettled)
    }

    /// A speed is taken as a share of the distance left, which has no bound where nothing is left.
    @Test(arguments: [
        (200.0, 1_000.0, 5.0),
        (-200, -1_000, 5),
        (0.4, 1_000, 0),
        (-0.4, 1_000, 0),
        (.nan, 1_000, 0),
    ])
    func aPageAllButInItsPlaceIsNotThrown(distance: Double, velocity: Double, start: Double) {
        let spring = BookBoundarySwipeMath.springParameters(remainingDistanceX: distance, fingerVelocityX: velocity)
        #expect(spring.initialVelocityDX == start)
        #expect(spring.stiffness == BookBoundarySwipeMath.springStiffness)
        #expect(spring.damping == BookBoundarySwipeMath.springDamping)
    }

    /// Past the end of a book that reads left to right the finger moves to the left.
    @Test(arguments: [
        (5.0, -600.0, true),
        (100, 600, false),
        (35, 0, false),
        (36, 0, true),
    ])
    func aQuickFlickLeavesTheVolumeHoweverShortItsPull(pull: Double, velocity: Double, leaves: Bool) {
        #expect(BookBoundarySwipeMath.shouldTriggerVolumeBoundary(
            rawPull: pull, fingerVelocityX: velocity, viewportWidth: 390, direction: .next, isRTL: false
        ) == leaves)
        #expect(BookBoundarySwipeMath.shouldTriggerVolumeBoundary(
            rawPull: pull, fingerVelocityX: -velocity, viewportWidth: 390, direction: .next, isRTL: true
        ) == leaves)
    }
}
