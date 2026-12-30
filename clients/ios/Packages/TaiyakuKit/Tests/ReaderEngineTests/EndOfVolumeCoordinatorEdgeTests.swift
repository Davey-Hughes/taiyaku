import CoreModels
import Testing
@testable import ReaderEngine

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct EndOfVolumeCoordinatorEdgeTests {
    private nonisolated static let next = NextVolumeHint(
        volumeID: "vol-2",
        currentShortLabel: "Vol. 1",
        nextShortLabel: "Vol. 2",
        nextVolumeTitle: "The Journey"
    )

    /// Long enough that no banner of a test goes away by itself.
    private func coordinator(guardInterval: Double) -> EndOfVolumeCoordinator {
        EndOfVolumeCoordinator(armDuration: 600, endOfSeriesDuration: 600, retriggerGuardInterval: guardInterval)
    }

    @Test func aSecondStepPastTheEndOpensTheNextVolume() {
        let coordinator = coordinator(guardInterval: 0)
        var opened: [NextVolumeHint] = []
        let advance = {
            coordinator.handleAdvancePastEnd(nextVolume: Self.next, currentShortLabel: "Vol. 1") { opened.append($0) }
        }
        advance()
        #expect(coordinator.isVisible)
        #expect(opened.isEmpty)
        advance()
        #expect(opened == [Self.next])
        #expect(!coordinator.isVisible)
    }

    @Test func aStepThatBouncesOpensNothingAndKeepsTheBanner() {
        let coordinator = coordinator(guardInterval: 600)
        var opened: [NextVolumeHint] = []
        for _ in 0..<2 {
            coordinator.handleAdvancePastEnd(nextVolume: Self.next, currentShortLabel: "Vol. 1") { opened.append($0) }
        }
        #expect(opened.isEmpty)
        #expect(coordinator.bannerState == .armedNextVolume(Self.next, interaction: .tap))
        coordinator.disarm()
    }

    @Test func aTapOnTheBannerOpensItsVolumeOnce() {
        let coordinator = coordinator(guardInterval: 600)
        var opened: [NextVolumeHint] = []
        coordinator.confirmArmedPill { opened.append($0) }
        #expect(opened.isEmpty)

        coordinator.handleAdvancePastEnd(nextVolume: Self.next, currentShortLabel: "Vol. 1") { opened.append($0) }
        coordinator.confirmArmedPill { opened.append($0) }
        coordinator.confirmArmedPill { opened.append($0) }
        #expect(opened == [Self.next])
        #expect(!coordinator.isVisible)
    }

    @Test(arguments: [
        (EndOfVolumeBannerState.hidden, false, nil),
        (.armedNextVolume(next, interaction: .tap), true, .next),
        (.armedPreviousVolume(next, interaction: .swipe), true, .previous),
        (.endOfSeries(currentShortLabel: "Vol. 1"), false, .next),
        (.startOfSeries(currentShortLabel: "Vol. 1"), false, .previous),
    ] as [(EndOfVolumeBannerState, Bool, VolumeBoundaryDirection?)])
    func onlyABannerWithAVolumeCanBeTapped(
        banner: EndOfVolumeBannerState,
        isInteractive: Bool,
        direction: VolumeBoundaryDirection?
    ) {
        #expect(banner.isInteractive == isInteractive)
        #expect(banner.boundaryDirection == direction)
    }

    @Test(arguments: [
        (EndOfVolumeBannerState.hidden, nil),
        (.endOfSeries(currentShortLabel: " "), "End of series"),
        (.startOfSeries(currentShortLabel: ""), "Start of series"),
        (.endOfSeries(currentShortLabel: " Vol. 1 "), "End of Vol. 1 · End of series"),
    ] as [(EndOfVolumeBannerState, String?)])
    func aVolumeWithoutALabelIsNotNamed(banner: EndOfVolumeBannerState, message: String?) {
        #expect(banner.bannerMessage == message)
    }
}
