/// Puts faces of the same person together. Careful: rather two groups for one person than two people in one group.
/// What a person has decided is never changed here.
nonisolated struct FaceSorter: Sendable {
    /// How similar faces have to be, measured for the model in `FaceComparer`, see ios/README.md.
    struct Limits: Sendable {
        /// Below this, two faces say nothing about each other.
        var neighbour: Float = 0.45
        /// A new face joins a person whose closest faces are at least this similar to it.
        var join: Float = 0.6
        /// And it has to be this much closer than anybody else.
        var lead: Float = 0.06
        /// Two groups become one when all their faces are this similar on average.
        var merge: Float = 0.55
        /// Faces below are shown, but no group starts or grows with them.
        var quality: Float = 0.2
    }

    struct Face: Sendable {
        /// Faces of the same photo are different people.
        let photo: Int
        var quality: Float = 1
        var person: Int?
        /// Decided by the person who uses the app.
        var isChosen = false
        /// Never to be put there again.
        var rejected: Set<Int> = []
        /// Not to be compared with.
        var isBad = false
    }

    struct Person: Sendable {
        /// Has a name or was hidden, so somebody has looked at it.
        var isKnown = false
    }

    struct Outcome: Sendable, Equatable {
        /// From a face to the person it now belongs to.
        var joined: [Int: Int] = [:]
        /// New groups, the biggest first.
        var groups: [[Int]] = []
        /// Groups without a name that show the same as another one, from the one to the other.
        var merged: [Int: Int] = [:]
    }

    private static let most = 24
    var limits = Limits()

    func isUsable(_ face: Face) -> Bool { !face.isBad && face.quality >= limits.quality }

    /// `people` is sorted by age or id, the first one stays when two groups become one. `nil` when the task was cancelled.
    func run(_ faces: [Face], _ numbers: FaceNumbers, people: [Person]) -> Outcome? {
        precondition(faces.count == numbers.count)
        var outcome = Outcome()
        let usable = faces.indices.filter { isUsable(faces[$0]) }
        let compared = numbers.picked(usable)
        let open = usable.indices.filter { faces[usable[$0]].person == nil }
        guard let found = compared.neighbours(of: open, atLeast: limits.neighbour, most: Self.most) else { return nil }

        var inPhoto: [Int: Set<Int>] = [:]
        var sizes = [Int](repeating: 0, count: people.count)
        for index in faces.indices {
            guard let person = faces[index].person else { continue }
            inPhoto[faces[index].photo, default: []].insert(person)
            if isUsable(faces[index]) { sizes[person] += 1 }
        }

        // First to the people that are there, the surest first.
        var wishes: [(face: Int, person: Int, similarity: Float)] = []
        for (position, neighbours) in zip(open, found) {
            let face = usable[position]
            var closest: [Int: [Float]] = [:]
            for neighbour in neighbours {
                guard let person = faces[usable[Int(neighbour.index)]].person, closest[person, default: []].count < 3 else { continue }
                closest[person, default: []].append(neighbour.similarity)
            }
            let ranked = closest.map { person, similar in
                let expected = min(3, sizes[person])
                let missing = Float(expected - similar.count) * limits.neighbour
                return (person: person, similarity: (similar.reduce(0, +) + missing) / Float(expected))
            }.sorted { ($0.similarity, $1.person) > ($1.similarity, $0.person) }
            guard let best = ranked.first, best.similarity >= limits.join, !faces[face].rejected.contains(best.person) else { continue }
            if ranked.count > 1, best.similarity - ranked[1].similarity < limits.lead { continue }
            wishes.append((face, best.person, best.similarity))
        }
        for wish in wishes.sorted(by: { ($0.similarity, $1.face) > ($1.similarity, $0.face) }) where inPhoto[faces[wish.face].photo, default: []].insert(wish.person).inserted {
            outcome.joined[wish.face] = wish.person
        }

        // Then the rest among themselves.
        let rest = zip(open, found).filter { outcome.joined[usable[$0.0]] == nil }
        var edges: [(one: Int, other: Int, similarity: Float)] = []
        let isOpen = Set(rest.map { usable[$0.0] })
        for (position, neighbours) in rest {
            for neighbour in neighbours {
                let other = usable[Int(neighbour.index)]
                if isOpen.contains(other) { edges.append((min(usable[position], other), max(usable[position], other), neighbour.similarity)) }
            }
        }
        edges.sort { ($0.similarity, $1.one, $1.other) > ($1.similarity, $0.one, $0.other) }
        var piles = Piles(numbers, faces)
        for edge in edges { piles.join(edge.one, edge.other, limits.merge) }

        // Groups without a name take part, so that what two devices have found on their own comes together.
        var unnamed: [Int: [Int]] = [:]
        for index in usable { if let person = faces[index].person ?? outcome.joined[index], !people[person].isKnown { unnamed[person, default: []].append(index) } }
        for members in unnamed.sorted(by: { $0.key < $1.key }).map(\.value) { piles.lay(members) }
        guard piles.joinWhole(limits.merge) else { return nil }

        for members in piles.all() {
            let there = Set(members.compactMap { faces[$0].person ?? outcome.joined[$0] }).sorted()
            guard let keeper = there.first else {
                if members.count > 1 { outcome.groups.append(members) }
                continue
            }
            for person in there.dropFirst() { outcome.merged[person] = keeper }
            for face in members where faces[face].person == nil {
                if faces[face].rejected.contains(keeper) { outcome.joined[face] = nil } else { outcome.joined[face] = keeper }
            }
        }
        outcome.groups.sort { ($0.count, $1[0]) > ($1.count, $0[0]) }
        return outcome
    }
}

/// Faces that lie together. The sum of their numbers is enough to know how similar two piles are on average.
private nonisolated struct Piles {
    private let numbers: FaceNumbers
    private let faces: [FaceSorter.Face]
    private var place: [Int: Int] = [:]
    private var members: [Int: [Int]] = [:]
    private var sums: [Int: [Float]] = [:]
    private var photos: [Int: Set<Int>] = [:]

    init(_ numbers: FaceNumbers, _ faces: [FaceSorter.Face]) { (self.numbers, self.faces) = (numbers, faces) }

    private mutating func pile(of face: Int) -> Int {
        if let pile = place[face] { return pile }
        lay([face])
        return face
    }

    /// The first one gives the pile its name.
    mutating func lay(_ new: [Int]) {
        var sum = [Float](repeating: 0, count: numbers.width)
        for face in new {
            place[face] = new[0]
            for (index, value) in numbers.numbers(face).enumerated() { sum[index] += value }
        }
        members[new[0]] = new
        sums[new[0]] = sum
        photos[new[0]] = Set(new.map { faces[$0].photo })
    }

    mutating func join(_ one: Int, _ other: Int, _ limit: Float) {
        let (one, other) = (pile(of: one), pile(of: other))
        guard one != other, let a = sums[one], let b = sums[other], let first = members[one], let second = members[other] else { return }
        let similarity = zip(a, b).reduce(Float(0)) { $0 + $1.0 * $1.1 } / Float(first.count * second.count)
        guard similarity >= limit, canJoin(one, other) else { return }
        unite(one, other)
    }

    private func canJoin(_ one: Int, _ other: Int) -> Bool {
        guard let a = photos[one], let b = photos[other], a.isDisjoint(with: b), let first = members[one], let second = members[other] else { return false }
        // Somebody has already said that one of them is not the other.
        func excluded(_ faces: [Int], _ others: [Int]) -> Bool {
            let people = Set(others.compactMap { self.faces[$0].person })
            return !people.isEmpty && faces.contains { !self.faces[$0].rejected.isDisjoint(with: people) }
        }
        return !excluded(first, second) && !excluded(second, first)
    }

    private mutating func unite(_ one: Int, _ other: Int) {
        let (big, small) = members[one]!.count >= members[other]!.count ? (one, other) : (other, one)
        for face in members[small]! { place[face] = big }
        members[big]! += members.removeValue(forKey: small)!
        photos[big]!.formUnion(photos.removeValue(forKey: small)!)
        let sum = sums.removeValue(forKey: small)!
        for index in sum.indices { sums[big]![index] += sum[index] }
    }

    /// Compares whole piles until nothing fits anymore. Single faces are left out, they had their chance. `false` when the task was cancelled.
    mutating func joinWhole(_ limit: Float) -> Bool {
        for _ in 0..<8 {
            let names = members.filter { $0.value.count > 1 }.keys.sorted()
            var middles = FaceNumbers(width: numbers.width)
            var lengths: [Float] = []
            for name in names {
                let length = sums[name]!.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
                lengths.append(length / Float(members[name]!.count))
                middles.append(sums[name]!.map { length > 0 ? $0 / length : 0 })
            }
            guard let near = middles.neighbours(of: Array(names.indices), atLeast: limit, most: 8) else { return false }
            var pairs: [(one: Int, other: Int, similarity: Float)] = []
            for (index, others) in near.enumerated() {
                for other in others where Int(other.index) > index {
                    // The middles are longer than the faces are similar, the average is what counts.
                    let average = other.similarity * lengths[index] * lengths[Int(other.index)]
                    if average >= limit { pairs.append((names[index], names[Int(other.index)], average)) }
                }
            }
            let before = members.count
            for pair in pairs.sorted(by: { ($0.similarity, $1.one, $1.other) > ($1.similarity, $0.one, $0.other) }) { join(pair.one, pair.other, limit) }
            if members.count == before { return true }
        }
        return true
    }

    func all() -> [[Int]] { members.values.map { $0.sorted() } }
}
