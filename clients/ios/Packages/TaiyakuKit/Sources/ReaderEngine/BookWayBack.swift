/// The places that Back leads to, and the one where a search of the book began.
struct BookWayBack<Place: Equatable> {
    private static var limit: Int { 20 }

    /// The newest is last. Beyond the limit the oldest goes first.
    private(set) var places: [Place] = []
    private(set) var searchStart: Place?
    /// How many of `places` were saved before the search began.
    private var countAtSearchStart = 0

    mutating func push(_ place: Place) {
        places.append(place)
        guard places.count > Self.limit else { return }
        places.removeFirst()
        countAtSearchStart = max(0, countAtSearchStart - 1)
    }

    mutating func pop() -> Place? {
        let place = places.popLast()
        // Once Back has led there, or past it, there is nothing left to return to.
        if place == searchStart || places.count < countAtSearchStart {
            forgetSearchStart()
        }
        return place
    }

    /// Keeps the first place it is given, until that is used or forgotten. Called on every search jump, before the
    /// jump's own `push`: a search saves a place for Back only once, so a later result can need a start with nothing to
    /// push.
    mutating func noteSearchStart(_ place: Place) {
        guard searchStart == nil else { return }
        searchStart = place
        countAtSearchStart = places.count
    }

    /// The place where the search began. Takes the places saved since then with it.
    mutating func returnToSearchStart() -> Place? {
        guard let start = searchStart else { return nil }
        places.removeLast(max(0, places.count - countAtSearchStart))
        // A reader that does not push a place twice running has the start saved from before the search, and Back
        // would lead to where the reader already is.
        while places.last == start {
            places.removeLast()
        }
        forgetSearchStart()
        return start
    }

    mutating func forgetSearchStart() {
        searchStart = nil
    }

    mutating func removeAll() {
        places.removeAll()
        forgetSearchStart()
    }
}
