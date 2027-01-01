import CoreModels
import Foundation
import OPDSClient
import Storage

/// What was asked for when a book was held back, so that the same book can open after the unlock.
enum ReadingRequest {
    case volume(Volume, editionKey: String?, page: Int?)
    case download(DownloadRecord, catalogVolume: Volume?)
    case publication(OPDSPublication, source: Source, series: OPDSSeriesContext?)
}

/// The screen that offers the trial and the unlock. Without a book it comes from Settings.
struct LockScreenRequest: Identifiable {
    let id: UUID
    /// Can be replaced while the screen is up. Another `id` would make SwiftUI take the screen away and present it anew.
    var book: ReadingRequest?

    /// Written out because the coverage of tests takes a default value in a declaration for a line that never runs.
    init(book: ReadingRequest?) {
        id = UUID()
        self.book = book
    }
}
