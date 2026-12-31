/// What Continue Reading adds for a series: the volume after the furthest one read, or that one itself when it is
/// part-read and only the server has its place.
public enum NextVolume: Equatable, Sendable {
    /// Above the furthest read volume, which is finished.
    case upNext(volumeID: String)
    /// The furthest read volume, part-read, with a place that only the server has.
    case partReadElsewhere(volumeID: String)
    /// The furthest read volume is finished, and the device knows none above it.
    case noneKnown

    public struct Candidate: Sendable {
        public enum State: Sendable { case unread, partReadHere, partReadElsewhere, finished }
        public let id: String
        public let number: Double?
        public let end: Double?
        public let state: State

        public init(id: String, number: Double?, end: Double?, state: State) {
            self.id = id
            self.number = number
            self.end = end
            self.state = state
        }
    }

    /// `volumes` are all of one series, in the order of its page. Nil when nothing is read, or when the furthest
    /// read volume is part-read on this device.
    public static func find(in volumes: [Candidate]) -> NextVolume? {
        // How far into the series a numbered volume reaches, so that v01-03 counts as read through 3.
        var furthest: (reach: Double, volume: Candidate)?
        for volume in volumes where volume.state != .unread {
            guard let number = volume.number else { continue }
            let reach = volume.end ?? number
            if reach >= furthest?.reach ?? reach {
                furthest = (reach, volume)
            }
        }
        if let furthest {
            guard furthest.volume.state == .finished else { return card(for: furthest.volume) }
            if let next = volumes.first(where: { $0.number.map { $0 > furthest.reach } ?? false }) {
                return .upNext(volumeID: next.id)
            }
        }

        // Only now do the volumes without a number decide, so that none counts as further than a numbered one
        // that is still to be read.
        let unnumbered = volumes.filter { $0.number == nil }
        let following: Candidate?
        if let last = unnumbered.lastIndex(where: { $0.state != .unread }) {
            guard unnumbered[last].state == .finished else { return card(for: unnumbered[last]) }
            following = unnumbered.dropFirst(last + 1).first
        } else {
            guard furthest != nil else { return nil }
            following = unnumbered.first
        }
        return following.map { .upNext(volumeID: $0.id) } ?? .noneKnown
    }

    /// What a part-read volume that decides for its series adds to the row: nothing when this device has its
    /// place, because it is in the row already.
    private static func card(for partRead: Candidate) -> NextVolume? {
        guard partRead.state == .partReadElsewhere else { return nil }
        return .partReadElsewhere(volumeID: partRead.id)
    }
}
