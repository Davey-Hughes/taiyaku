import Testing
@testable import ReaderEngine

struct ServerPositionOfferRoomTests {
    @Test func offerFitsWhenTheBarsLeaveItRoomAndAMargin() {
        let room = ServerPositionOfferRoom(stageHeight: 375, offerHeight: 44)
        #expect(room.fitsBetweenBars(top: 60, bottom: 255))
        #expect(!room.fitsBetweenBars(top: 60, bottom: 256))
        #expect(!ServerPositionOfferRoom(stageHeight: 375, offerHeight: 45).fitsBetweenBars(top: 60, bottom: 255))
    }
}
