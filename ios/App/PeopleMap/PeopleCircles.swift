import Foundation

/// Finds circles of friends with the Louvain method (Blondel, Guillaume, Lambiotte and Lefebvre, 2008):
/// everybody joins the neighbours that raise the modularity most, then each circle counts as one and it starts again.
nonisolated enum PeopleCircles {
    struct Link: Sendable {
        let one: Int
        let other: Int
        let weight: Double
    }

    /// The circle of each person, numbered by who comes first.
    static func find(count: Int, links: [Link]) throws -> [Int] {
        var circles = Array(0..<count)
        var links = links
        var count = count
        while true {
            try Task.checkCancellation()
            guard let joined = join(count: count, links: links) else { return circles }
            circles = circles.map { joined.circles[$0] }
            count = joined.count
            links = merge(links, into: joined.circles, count: count)
        }
    }

    private static func join(count: Int, links: [Link]) -> (circles: [Int], count: Int)? {
        var neighbours: [[(place: Int, weight: Double)]] = Array(repeating: [], count: count)
        var strength = Array(repeating: 0.0, count: count)
        for link in links {
            strength[link.one] += link.weight
            strength[link.other] += link.weight
            guard link.one != link.other else { continue }
            neighbours[link.one].append((link.other, link.weight))
            neighbours[link.other].append((link.one, link.weight))
        }
        let total = strength.reduce(0, +)
        guard total > 0 else { return nil }

        var circle = Array(0..<count)
        var circleStrength = strength
        var toCircle = Array(repeating: 0.0, count: count)
        var hasChanged = false
        // The limit only guards against rounding that goes back and forth.
        for _ in 0..<100 {
            var moves = 0
            for place in 0..<count where !neighbours[place].isEmpty {
                let old = circle[place]
                var near = [old]
                for next in neighbours[place] {
                    if toCircle[circle[next.place]] == 0, circle[next.place] != old { near.append(circle[next.place]) }
                    toCircle[circle[next.place]] += next.weight
                }
                circleStrength[old] -= strength[place]
                func gain(_ circle: Int) -> Double { toCircle[circle] - circleStrength[circle] * strength[place] / total }
                var best = old
                var bestGain = gain(old)
                for candidate in near.dropFirst() where gain(candidate) > bestGain + 1e-9 { (best, bestGain) = (candidate, gain(candidate)) }
                circleStrength[best] += strength[place]
                for near in near { toCircle[near] = 0 }
                if best != old { circle[place] = best; moves += 1 }
            }
            if moves == 0 { break }
            hasChanged = true
        }
        guard hasChanged else { return nil }

        var numbers = Array(repeating: -1, count: count)
        var next = 0
        for place in 0..<count where numbers[circle[place]] < 0 { numbers[circle[place]] = next; next += 1 }
        return (circle.map { numbers[$0] }, next)
    }

    private static func merge(_ links: [Link], into circles: [Int], count: Int) -> [Link] {
        var weights: [Int: Double] = [:]
        for link in links {
            let (one, other) = (circles[link.one], circles[link.other])
            weights[min(one, other) * count + max(one, other), default: 0] += link.weight
        }
        return weights.sorted { $0.key < $1.key }.map { Link(one: $0.key / count, other: $0.key % count, weight: $0.value) }
    }
}
