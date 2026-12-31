import Storage
import Testing

struct NextVolumeTests {
    /// A series as its page lists it, one volume to a word: the volume's ID, then `f` finished, `h` part-read
    /// here, `e` part-read elsewhere or `-` unread. `n` starts the ID of a volume without a number, `1–3` is a
    /// volume with an end, and `'` marks a second volume of the same number.
    struct Case: Sendable, CustomTestStringConvertible {
        let volumes: String
        let expected: NextVolume?

        init(_ volumes: String, _ expected: NextVolume?) {
            self.volumes = volumes
            self.expected = expected
        }

        var testDescription: String { volumes.isEmpty ? "no volumes" : volumes }

        var candidates: [NextVolume.Candidate] {
            volumes.split(separator: " ").map { word in
                let id = String(word.dropLast())
                let bounds = id.split(separator: "–").map { Double($0.filter { $0 != "'" }) }
                let state: NextVolume.Candidate.State = switch word.last {
                case "f": .finished
                case "h": .partReadHere
                case "e": .partReadElsewhere
                default: .unread
                }
                return NextVolume.Candidate(
                    id: id, number: bounds.first ?? nil, end: bounds.count > 1 ? bounds[1] : nil, state: state
                )
            }
        }
    }

    @Test("The next volume of a series", arguments: [
        Case("1f 2- 3-", .upNext(volumeID: "2")),
        Case("1f 2- 3f 4-", .upNext(volumeID: "4")),
        // The page's order decides, not the lowest number.
        Case("1f 3- 2-", .upNext(volumeID: "3")),
        Case("1f 2- 3h", nil),
        Case("1f 2e 3-", .partReadElsewhere(volumeID: "2")),
        Case("1h 2-", nil),
        Case("1- 2-", nil),
        Case("1f 2f", .noneKnown),
        Case("1f 1.5- 2-", .upNext(volumeID: "1.5")),
        Case("1–3f 2- 3- 4-", .upNext(volumeID: "4")),
        // Of two read volumes that reach the same number, the later one decides.
        Case("1–2f 2h", nil),
        // The furthest read volume is the one that reaches the highest number, wherever it is listed.
        Case("1–3f 2h 4-", .upNext(volumeID: "4")),
        Case("1f 1–3- 2-", .upNext(volumeID: "2")),
        Case("1f 1'- 2-", .upNext(volumeID: "2")),
        Case("1f 2f n-", .upNext(volumeID: "n")),
        Case("1f 2- nh", .upNext(volumeID: "2")),
        Case("1f nf 2-", .upNext(volumeID: "2")),
        Case("1f nh", nil),
        Case("1- nf", .noneKnown),
        Case("n1f n2- n3-", .upNext(volumeID: "n2")),
        Case("n1f n2f", .noneKnown),
        Case("n1e n2-", .partReadElsewhere(volumeID: "n1")),
        Case("", nil),
    ])
    func next(_ series: Case) {
        #expect(NextVolume.find(in: series.candidates) == series.expected)
    }
}
