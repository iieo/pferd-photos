import Foundation
@testable import PhotosApp

/// Made-up people for the tests, never part of the app.
enum PeopleMapSamples {
    typealias Person = PeopleNetwork.Person
    typealias Pair = PeopleNetwork.Pair

    private static let names = ["Anna", "Ben", "Clara", "David", "Emma", "Felix", "Greta", "Hannes", "Ida", "Jonas", "Klara", "Leo", "Mia", "Noah", "Oma", "Paul", "Rosa", "Simon", "Tilda", "Opa"]

    /// Circles of the given sizes. Inside a circle everybody is often together, `bridges` connect neighbouring circles a little.
    static func circles(_ sizes: [Int], bridges: Bool = true, lonely: Int = 0) -> PeopleNetwork {
        var state: UInt64 = 7
        func random(_ range: ClosedRange<Int>) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + Int(state >> 33) % (range.upperBound - range.lowerBound + 1)
        }
        var people: [Person] = [], pairs: [Pair] = [], first: [Int] = []
        func name(_ number: Int) -> String { names[number % names.count] + (number < names.count ? "" : " \(number / names.count + 1)") }
        for size in sizes {
            let start = people.count
            first.append(start)
            for number in start..<start + size { people.append(Person(id: String(format: "p%03d", number), name: name(number), photos: random(30...400))) }
            for one in start..<start + size {
                for other in (one + 1)..<max(one + 1, start + size) where size <= 6 || other - one <= 4 || other - one >= size - 4 { pairs.append(Pair(one: people[one].id, other: people[other].id, photos: random(12...30))) }
            }
        }
        if bridges { for (one, other) in zip(first, first.dropFirst()) { pairs.append(Pair(one: people[one].id, other: people[other].id, photos: 3)) } }
        for _ in 0..<lonely { people.append(Person(id: String(format: "p%03d", people.count), name: name(people.count), photos: random(1...20))) }
        return PeopleNetwork(people: people, pairs: pairs)
    }

    /// Four circles in a row that only hang together through three people.
    static func chain() -> PeopleNetwork {
        let people = [("Anna Berger", 30), ("Viktor Gruber", 38), ("Christa Koch", 42), ("Jeremias Hansen", 34), ("Michael Hopf", 20), ("Sabine Walker", 22), ("Severin Nowak", 24), ("Jessica Meier", 20), ("Andreas Morgen", 26), ("Lukas Parma", 30), ("Rudi Brandt", 26), ("Andre Dorn", 28), ("Franz Rubin", 28)]
        var shared: [Int: Int] = [:]
        for (circle, photos) in [([0, 1, 2, 3], 14), ([1, 4, 5, 6], 12), ([7, 8], 14), ([2, 7], 8), ([2, 8, 9], 4), ([8, 9], 4), ([9, 10, 11, 12], 14)] {
            for one in circle { for other in circle where one < other { shared[one * 100 + other, default: 0] += photos } }
        }
        func id(_ number: Int) -> String { String(format: "p%03d", number) }
        return PeopleNetwork(
            people: people.enumerated().map { Person(id: id($0), name: $1.0, photos: $1.1) },
            pairs: shared.map { Pair(one: id($0.key / 100), other: id($0.key % 100), photos: $0.value) })
    }
}
