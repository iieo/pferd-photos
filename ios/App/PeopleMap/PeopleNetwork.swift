import Foundation

/// Who is on photos with whom. Only people that have a name and are not hidden.
nonisolated struct PeopleNetwork: Hashable, Sendable {
    struct Person: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let photos: Int
    }

    struct Pair: Identifiable, Hashable, Sendable {
        let one: String
        let other: String
        let photos: Int
        var id: String { one + "+" + other }

        func partner(of id: String) -> String? { id == one ? other : id == other ? one : nil }
    }

    /// Most photos first.
    let people: [Person]
    /// Most shared photos first, every pair once.
    let pairs: [Pair]
    private let places: [String: Int]

    static let empty = PeopleNetwork(people: [], pairs: [])

    init(people: [Person], pairs: [Pair]) {
        let people = people.sorted { ($1.photos, $0.name, $0.id) < ($0.photos, $1.name, $1.id) }
        let places = Dictionary(people.enumerated().map { ($1.id, $0) }) { first, _ in first }
        var seen: Set<String> = []
        self.people = people
        self.places = places
        self.pairs = pairs
            .map { $0.one < $0.other ? $0 : Pair(one: $0.other, other: $0.one, photos: $0.photos) }
            .filter { $0.photos > 0 && $0.one != $0.other && places[$0.one] != nil && places[$0.other] != nil && seen.insert($0.id).inserted }
            .sorted { ($1.photos, $0.id) < ($0.photos, $1.id) }
    }

    func person(_ id: String?) -> Person? { id.flatMap { places[$0] }.map { people[$0] } }

    func pair(_ one: String, _ other: String) -> Pair? { pairs.first { $0.partner(of: one) == other } }

    func pairs(of id: String) -> [Pair] { pairs.filter { $0.partner(of: id) != nil } }
}

nonisolated struct PeopleMapOptions: Hashable, Sendable {
    enum Closeness: String, CaseIterable, Sendable {
        /// Shared photos compared with how often both are photographed at all.
        case rarelyApart
        case manyPhotos
    }

    static let lineChoices = [1, 2, 3, 5, 10, 20]

    var closeness = Closeness.rarelyApart
    var fewestShared = 2
    var hidesLonely = true
    /// Another number gives another arrangement, the same number always the same.
    var arrangement = 0
    /// Shown even without a line, because the person looked for them.
    var kept: String?
}
