import Foundation
import PhotoClient

/// All faces of one model with their numbers, and who they belong to. Only in memory and only as long as it is needed.
nonisolated struct FaceTable: Sendable {
    enum Certainty: Int, Comparable, Sendable {
        case unlikely, maybe, likely, veryLikely
        static func < (one: Certainty, other: Certainty) -> Bool { one.rawValue < other.rawValue }
    }

    struct Suggestion: Identifiable, Equatable, Sendable {
        let person: String
        let similarity: Float
        /// The face of this person that comes closest.
        let face: Face
        var id: String { person }
        var certainty: Certainty { similarity >= 0.5 ? .veryLikely : similarity >= 0.38 ? .likely : similarity >= 0.28 ? .maybe : .unlikely }
    }

    private(set) var faces: [Face] = []
    private(set) var people: [Person] = []
    private(set) var numbers = FaceNumbers(width: 0)
    private var members: [String: [Int]] = [:]
    private var middles: [String: [Float]] = [:]

    init() {}

    init(faces: [Face], people: [Person], numbers: FaceNumbers) {
        self.numbers = numbers
        use(faces, people)
    }

    @concurrent
    static func load(_ session: PhotoSession) async throws -> FaceTable {
        var faces: [Face] = []
        var numbers = FaceNumbers(width: 0)
        var after: String?
        repeat {
            let part = try await session.faceVectors(modelName: FaceComparer.name, after: after, limit: 4000)
            try Task.checkCancellation()
            after = part.nextAfter
            guard !part.faces.isEmpty else { continue }
            if faces.isEmpty { numbers = FaceNumbers(width: Int(part.dimensions)) }
            guard Int(part.dimensions) == numbers.width else { continue }
            numbers.append(part.values, count: part.faces.count)
            faces += part.faces
        } while after != nil
        return FaceTable(faces: faces, people: try await session.people(), numbers: numbers)
    }

    /// What was decided since then. The numbers stay the same.
    @concurrent
    func updated(_ session: PhotoSession) async throws -> FaceTable {
        let now = try await session.allFaces()
        let known = Dictionary(now.map { ($0.ref, $0) }) { first, _ in first }
        var kept: [Int] = []
        for (index, face) in faces.enumerated() where known[face.ref] != nil { kept.append(index) }
        let faces = kept.compactMap { known[self.faces[$0].ref] }
        return FaceTable(faces: faces, people: try await session.people(), numbers: kept.count == self.faces.count ? numbers : numbers.picked(kept))
    }

    private mutating func use(_ faces: [Face], _ people: [Person]) {
        (self.faces, self.people) = (faces, people)
        for (index, face) in faces.enumerated() { if let person = face.personId { members[person, default: []].append(index) } }
        middles = members.mapValues(middle)
    }

    private func middle(of indices: [Int]) -> [Float] {
        let good = good(indices)
        var sum = [Float](repeating: 0, count: numbers.width)
        for index in good { for (place, value) in numbers.numbers(index).enumerated() { sum[place] += value } }
        let length = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return length > 0 ? sum.map { $0 / length } : sum
    }

    /// Those worth comparing with. If there are none, better a poor face than nothing.
    private func good(_ indices: [Int]) -> [Int] {
        let usable = indices.filter { !faces[$0].isBad }
        let clear = usable.filter { faces[$0].score >= Double(FaceSorter.Limits().quality) }
        return clear.isEmpty ? usable : clear
    }

    private func similarity(_ one: [Float], _ other: [Float]) -> Float { zip(one, other).reduce(0) { $0 + $1.0 * $1.1 } }

    private var named: [Person] { people.filter { $0.name != nil && !$0.isIgnored } }

    // MARK: Suggestions

    /// Who this could be, best first.
    func suggestions(for group: String, most: Int = 5) -> [Suggestion] {
        let mine = Array(good(members[group] ?? []).sorted { faces[$0].score > faces[$1].score }.prefix(12))
        guard !mine.isEmpty else { return [] }
        let rejected = Set(people.first { $0.id == group }?.rejectedPersonIds ?? [])
        let photos = Set((members[group] ?? []).map { faces[$0].fileId })
        var candidates: [(person: String, faces: Range<Int>)] = []
        var indices: [Int] = []
        for person in named where person.id != group && !rejected.contains(person.id) {
            let all = members[person.id] ?? []
            // Whoever stands next to them again and again is somebody else. Once can be a mirror or a mistake.
            let shared = Set(all.map { faces[$0].fileId }).intersection(photos).count
            guard shared == 0 || shared * 5 <= photos.count else { continue }
            let good = good(all)
            guard !good.isEmpty else { continue }
            candidates.append((person.id, indices.count..<indices.count + good.count))
            indices += good
        }
        guard !indices.isEmpty else { return [] }
        let product = numbers.picked(mine).similarities(to: numbers.picked(indices))
        let found = candidates.map { candidate in
            var total: Float = 0
            var sums = [Float](repeating: 0, count: candidate.faces.count)
            for row in mine.indices {
                var best: (Float, Float, Float) = (-1, -1, -1)
                for (place, column) in candidate.faces.enumerated() {
                    let value = product[row * indices.count + column]
                    sums[place] += value
                    if value > best.0 { best = (value, best.0, best.1) } else if value > best.1 { best = (best.0, value, best.1) } else if value > best.2 { best.2 = value }
                }
                let count = min(3, candidate.faces.count)
                total += [best.0, best.1, best.2].prefix(count).reduce(0, +) / Float(count)
            }
            let closest = sums.indices.max { sums[$0] < sums[$1] } ?? 0
            return Suggestion(person: candidate.person, similarity: total / Float(mine.count), face: faces[indices[candidate.faces.lowerBound + closest]])
        }
        return Array(found.filter { $0.similarity >= 0.18 }.sorted { ($0.similarity, $1.person) > ($1.similarity, $0.person) }.prefix(most))
    }

    /// Groups to ask about: first those that are quickly answered, then the big ones.
    func order(_ groups: [String]) -> [String] {
        let known = named.compactMap { middles[$0.id] }
        let rated = groups.map { group in
            let best = middles[group].map { middle in known.map { similarity(middle, $0) }.max() ?? 0 } ?? 0
            return (group: group, isSure: best >= 0.6, size: members[group]?.count ?? 0)
        }
        return rated.sorted { ($0.isSure ? 1 : 0, $0.size, $1.group) > ($1.isSure ? 1 : 0, $1.size, $0.group) }.map(\.group)
    }

    /// The other people, the most similar first.
    func similar(to person: String) -> [String] {
        guard let middle = middles[person] else { return [] }
        return named.filter { $0.id != person }.map { ($0.id, middles[$0.id].map { similarity(middle, $0) } ?? 0) }.sorted { ($0.1, $1.0) > ($1.1, $0.0) }.map(\.0)
    }

    // MARK: Sorting

    /// What the device puts together on its own. `nil` when the task was cancelled.
    @concurrent
    func sorted() async -> [FaceGrouping]? {
        // By age is not known, but the same on every device.
        let people = people.sorted { $0.id < $1.id }
        let places = Dictionary(uniqueKeysWithValues: people.enumerated().map { ($1.id, $0) })
        let chosen = Set(faces.lazy.filter(\.byUser).compactMap(\.personId))
        let known = people.map { FaceSorter.Person(isKnown: $0.name != nil || $0.isIgnored || chosen.contains($0.id)) }
        let turnedDown = Dictionary(uniqueKeysWithValues: people.map { ($0.id, Set($0.rejectedPersonIds.compactMap { places[$0] })) })
        var photos: [String: Int] = [:]
        // Faces somebody has left out may show different people, so they are placed anew each time. For all others the group counts.
        var loose: [Int: Int] = [:]
        var held: Set<Int> = []
        let entries = faces.enumerated().map { index, face in
            var entry = FaceSorter.Face(photo: photos[face.fileId, default: photos.count], quality: Float(face.score))
            photos[face.fileId] = entry.photo
            entry.person = face.personId.flatMap { places[$0] }
            entry.isChosen = face.byUser
            entry.isBad = face.isBad
            if let person = entry.person {
                if !face.byUser, !face.isBad, !face.rejectedPersonIds.isEmpty, !known[person].isKnown { (loose[index], entry.person) = (person, nil) } else { held.insert(person) }
            }
            entry.rejected = Set(face.rejectedPersonIds.compactMap { places[$0] }).union(face.personId.flatMap { turnedDown[$0] } ?? [])
            return entry
        }
        guard entries.contains(where: { $0.person == nil }) else { return [] }
        guard let outcome = FaceSorter().run(entries, numbers, people: known) else { return nil }
        var joined: [Int: [FaceRef]] = [:]
        for (face, person) in outcome.joined {
            let person = outcome.merged[person] ?? person
            if loose[face] != person { joined[person, default: []].append(faces[face].ref) }
        }
        for (from, to) in outcome.merged { joined[to, default: []] += (members[people[from].id] ?? []).filter { loose[$0] == nil }.map { faces[$0].ref } }
        // A group that comes apart goes on as its biggest part, so the next look finds nothing to change.
        var placed = Set(outcome.joined.keys)
        var new: [FaceGrouping] = []
        for part in outcome.groups + loose.keys.filter({ !placed.contains($0) }).sorted().map({ [$0] }) {
            guard !part.contains(where: placed.contains) else { continue }
            placed.formUnion(part)
            let before = part.map { loose[$0] }
            let counts = Dictionary(before.compactMap { $0 }.filter { !held.contains($0) }.map { ($0, 1) }, uniquingKeysWith: +)
            let kept = counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
            if let kept { held.insert(kept) }
            if kept == nil || before.contains(where: { $0 != kept }) { new.append(FaceGrouping(personId: kept.map { people[$0].id }, faces: part.map { faces[$0].ref })) }
        }
        return joined.sorted { $0.key < $1.key }.map { FaceGrouping(personId: people[$0.key].id, faces: $0.value) } + new
    }

    /// Leaves out what would change this group.
    func without(_ group: String?, in groupings: [FaceGrouping]) -> (groupings: [FaceGrouping], isComplete: Bool) {
        guard let group else { return (groupings, true) }
        let refs = Set((members[group] ?? []).map { faces[$0].ref })
        let kept = groupings.filter { $0.personId != group && refs.isDisjoint(with: $0.faces) }
        return (kept, kept.count == groupings.count)
    }
}

nonisolated extension Face {
    var ref: FaceRef { FaceRef(fileId: fileId, faceId: id) }
}
