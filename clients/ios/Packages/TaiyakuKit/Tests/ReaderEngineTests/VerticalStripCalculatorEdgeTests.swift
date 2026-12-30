import Testing
@testable import ReaderEngine

@Suite(.timeLimit(.minutes(1)))
struct VerticalStripCalculatorEdgeTests {
    /// The strip of 1000 points rests at 600 at the latest; one that fits the screen, at 0.
    @Test(arguments: [
        (1000.0, 600.0, false),
        (1000, 644, false),
        (1000, 645, true),
        (300, 44, false),
        (300, 45, true),
    ])
    func aStripLeadsOnOnlyWhenPulledWellPastItsEnd(contentHeight: Double, offset: Double, leadsOn: Bool) {
        let strip = VerticalStripViewport(offsetY: offset, height: 400, contentHeight: contentHeight)
        #expect(strip.isPulledPastEnd == leadsOn)
    }
}
