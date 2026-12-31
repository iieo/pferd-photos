import Foundation

/// Arranges circles of people as blocks of equally large cells. A cell holds a face and the name below it, so whoever
/// has a cell of their own is never covered. People who link two circles are blocks of their own and end up between them.
nonisolated struct PeopleBlocks {
    typealias Spot = SIMD2<Double>

    struct Link {
        let one: Int
        let other: Int
        let weight: Double
    }

    /// Around a whole circle, on top of the room every cell has.
    static let circleGap = 34.0
    private static let bridgeGap = 12.0
    private static let fewPeople = 30

    private struct Shape {
        let slots: [Spot]
        /// Middle and half the size of what is taken, one per row or cell.
        let taken: [(middle: Spot, half: Spot)]
        let half: Spot
    }

    private struct Block {
        let members: [Int]
        /// `nil` for people of no circle.
        let circle: Int?
        let isBridge: Bool
        let cell: Spot
        let shapes: [Shape]
    }

    private let blocks: [Block]
    private let links: [Link]
    private let linksOf: [[Int]]
    private let blockOf: [Int]
    private let blockLinks: [Link]
    private let blockLinksOf: [[Int]]
    private let radii: [Double]
    /// Width divided by height of what should be filled.
    private let aspect: Double

    /// `cells` is the room for the face and name of each person, `circles` the circle each belongs to.
    init(cells: [Spot], radii: [Double], circles: [Int?], links: [Link], aspect: Double) {
        self.links = links
        self.radii = radii
        self.aspect = aspect
        var linksOf: [[Int]] = Array(repeating: [], count: cells.count)
        for (number, link) in links.enumerated() { linksOf[link.one].append(number); linksOf[link.other].append(number) }
        self.linksOf = linksOf

        let bridges = Self.bridges(circles: circles, links: links, linksOf: linksOf)
        var members: [Int: [Int]] = [:], alone: [Int] = []
        for place in cells.indices { if let circle = circles[place], !bridges.contains(place) { members[circle, default: []].append(place) } else { alone.append(place) } }
        func block(_ members: [Int], _ circle: Int?, isBridge: Bool = false) -> Block {
            let cell = Spot(members.map { cells[$0].x }.max()!, members.map { cells[$0].y }.max()!)
            return Block(members: members, circle: circle, isBridge: isBridge, cell: cell, shapes: Self.shapes(members.count, cell: cell))
        }
        let blocks = members.sorted { $0.key < $1.key }.map { block($0.value, $0.key) } + alone.map { block([$0], circles[$0], isBridge: bridges.contains($0)) }
        self.blocks = blocks
        var blockOf = Array(repeating: 0, count: cells.count)
        for (number, block) in blocks.enumerated() { for member in block.members { blockOf[member] = number } }
        self.blockOf = blockOf
        var weights: [Int: Double] = [:]
        for link in links where blockOf[link.one] != blockOf[link.other] {
            let (one, other) = (blockOf[link.one], blockOf[link.other])
            // A bridge between two circles still has to be recognized as a part of its own.
            let isSameCircle = circles[link.one] != nil && circles[link.one] == circles[link.other]
            weights[min(one, other) * blocks.count + max(one, other), default: 0] += link.weight * (isSameCircle ? 4 : 1)
        }
        blockLinks = weights.sorted { $0.key < $1.key }.map { Link(one: $0.key / blocks.count, other: $0.key % blocks.count, weight: $0.value) }
        var blockLinksOf: [[Int]] = Array(repeating: [], count: blocks.count)
        for (number, link) in blockLinks.enumerated() { blockLinksOf[link.one].append(number); blockLinksOf[link.other].append(number) }
        self.blockLinksOf = blockLinksOf
    }

    /// Whoever is nearly as close to another circle as to the own one. A circle keeps at least one person, so that it has a place.
    private static func bridges(circles: [Int?], links: [Link], linksOf: [[Int]]) -> Set<Int> {
        var left: [Int: Int] = [:]
        for case let circle? in circles { left[circle, default: 0] += 1 }
        var found: [(place: Int, share: Double)] = []
        for (place, circle) in circles.enumerated() {
            guard let circle else { continue }
            var toCircle: [Int: Double] = [:]
            for link in linksOf[place].map({ links[$0] }) { if let other = circles[link.one == place ? link.other : link.one] { toCircle[other, default: 0] += link.weight } }
            let own = toCircle[circle] ?? 0
            if let most = toCircle.filter({ $0.key != circle }).values.max(), most >= own * 0.45 { found.append((place, most / max(own, 1e-9))) }
        }
        var bridges: Set<Int> = []
        for (place, _) in found.sorted(by: { ($1.share, $0.place) < ($0.share, $1.place) }) where left[circles[place]!]! > 1 {
            bridges.insert(place)
            left[circles[place]!]! -= 1
        }
        return bridges
    }

    // MARK: Shapes

    /// Up to six people stand in a ring, so that no line has to pass behind somebody. More of them fill a honeycomb.
    private static func shapes(_ count: Int, cell: Spot) -> [Shape] {
        guard count > 1 else { return [shape([.zero], cell: cell)] }
        var found: [[Spot]] = []
        if count <= 6 {
            for turn in 0..<4 {
                let angles = (0..<count).map { (Double($0) + Double(turn) / 4) * 2 * .pi / Double(count) - .pi / 2 }
                let circle = angles.map { Spot(cos($0), sin($0)) }
                for stretch in [0.45, 0.7, 1, 1.5, 2.2] {
                    let points = circle.map { Spot($0.x * stretch, $0.y) }
                    var scale = 0.0
                    for one in points.indices { for other in points.indices.dropFirst(one + 1) {
                        let way = points[other] - points[one]
                        scale = max(scale, min(1 / max(abs(way.x), 1e-9), 1 / max(abs(way.y), 1e-9)))
                    } }
                    found.append(points.map { $0 * scale })
                }
            }
        } else {
            for (x, y) in [(0.0, 0.0), (0.5, 0.0), (0.25, 0.5)] {
                for ratio in [0.7, 1, 1.5] {
                    let reach = Int(Double(count).squareRoot()) + 3
                    var points: [Spot] = []
                    for row in -reach...reach { for column in -reach...reach { points.append(Spot(Double(column) + (row.isMultiple(of: 2) ? 0 : 0.5) - x, Double(row) - y)) } }
                    func far(_ point: Spot) -> Double { pow(point.x * cell.x / ratio, 2) + pow(point.y * cell.y * ratio, 2) }
                    found.append(Array(points.sorted { (far($0), $0.y, $0.x) < (far($1), $1.y, $1.x) }.prefix(count)))
                }
            }
        }
        return found.map { points in shape(points.map { $0 * cell * 1.0001 }, cell: cell) }
    }

    private static func shape(_ points: [Spot], cell: Spot) -> Shape {
        let low = Spot(points.map(\.x).min()!, points.map(\.y).min()!), high = Spot(points.map(\.x).max()!, points.map(\.y).max()!)
        let slots = points.map { $0 - (low + high) / 2 }
        let taken: [(middle: Spot, half: Spot)] = points.count <= 6 ? slots.map { ($0, cell / 2) } : Dictionary(grouping: slots) { $0.y }.sorted { $0.key < $1.key }.map { y, row in
            let (left, right) = (row.map(\.x).min()!, row.map(\.x).max()!)
            return (Spot((left + right) / 2, y), Spot((right - left + cell.x) / 2, cell.y / 2))
        }
        return Shape(slots: slots, taken: taken, half: (high - low + cell) / 2)
    }

    // MARK: Arranging

    private struct State {
        var middles: [Spot]
        var shapes: [Int]
    }

    /// The best of a few tries. `turn` gives another set of tries.
    func arrange(turn: Int) throws -> [Spot] {
        guard !blocks.isEmpty else { return [] }
        var best: (state: State, spots: [Spot], cost: Double)?
        for attempt in 0..<(blocks.count == 1 ? 1 : radii.count <= Self.fewPeople ? 6 : 2) {
            var random = Random(state: UInt64(truncatingIfNeeded: turn) &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(attempt) &* 0xD1B5_4A32_D192_ED03 &+ 1)
            var state = try scatter(&random)
            try settle(&state, &random)
            let spots = try seat(state)
            let cost = quality(spots)
            if cost < (best?.cost ?? .infinity) - 1e-6 { best = (state, spots, cost) }
        }
        return try refine(best!.state, best!.spots, turn: turn)
    }

    private func gap(_ one: Int, _ other: Int) -> Double {
        let (first, second) = (blocks[one], blocks[other])
        guard first.isBridge || second.isBridge else { return Self.circleGap }
        return first.circle == second.circle ? 0 : Self.bridgeGap
    }

    private func overlaps(_ one: Int, at middle: Spot, _ shape: Shape, _ state: State, _ others: Range<Int>) -> Bool {
        for other in others where other != one {
            let second = blocks[other].shapes[state.shapes[other]], way = state.middles[other] - middle, gap = gap(one, other)
            guard abs(way.x) < shape.half.x + second.half.x + gap, abs(way.y) < shape.half.y + second.half.y + gap else { continue }
            for first in shape.taken {
                for second in second.taken {
                    let between = way + second.middle - first.middle
                    if abs(between.x) < first.half.x + second.half.x + gap, abs(between.y) < first.half.y + second.half.y + gap { return true }
                }
            }
        }
        return false
    }

    /// Everybody somewhere on a wide grid, in a random order.
    private func scatter(_ random: inout Random) throws -> State {
        var order = Array(blocks.indices)
        for place in order.indices.reversed().dropLast() { order.swapAt(place, random.below(place + 1)) }
        let shapes = blocks.map { random.below($0.shapes.count) }
        let widest = blocks.flatMap { $0.shapes.map(\.half.x) }.max()! * 2 + Self.circleGap, highest = blocks.flatMap { $0.shapes.map(\.half.y) }.max()! * 2 + Self.circleGap
        let columns = max(1, Int((Double(blocks.count) * aspect * highest / widest).squareRoot().rounded(.up)))
        var middles = Array(repeating: Spot.zero, count: blocks.count)
        for (number, block) in order.enumerated() { middles[block] = Spot(Double(number % columns) * widest, Double(number / columns) * highest) }
        let middle = middles.reduce(.zero, +) / Double(middles.count)
        return State(middles: middles.map { $0 - middle }, shapes: shapes)
    }

    /// Simulated annealing: moves that make the map worse are allowed less and less often.
    private func settle(_ state: inout State, _ random: inout Random) throws {
        guard blocks.count > 1 else {
            func size(_ shape: Shape) -> Double { max(shape.half.x / aspect, shape.half.y) }
            state = State(middles: [.zero], shapes: [blocks[0].shapes.indices.min { size(blocks[0].shapes[$0]) < size(blocks[0].shapes[$1]) }!])
            return
        }
        let steps = min(60_000, 3000 + blocks.count * 700)
        let total = max(blockLinks.reduce(0) { $0 + $1.weight }, 1e-9)
        let reach = (blocks.reduce(0) { $0 + $1.shapes[0].half.x * $1.shapes[0].half.y * 4 }).squareRoot()

        func extent(_ state: State) -> Double {
            var (low, high) = (Spot(repeating: .infinity), Spot(repeating: -.infinity))
            for place in blocks.indices {
                let half = blocks[place].shapes[state.shapes[place]].half
                low = Spot(min(low.x, state.middles[place].x - half.x), min(low.y, state.middles[place].y - half.y))
                high = Spot(max(high.x, state.middles[place].x + half.x), max(high.y, state.middles[place].y + half.y))
            }
            // The shorter side counts a little too, otherwise it would not matter how it is used.
            let (width, height) = ((high.x - low.x) / aspect, high.y - low.y)
            return max(width, height) + min(width, height) * 0.15
        }
        func cost(_ place: Int, _ state: State) -> Double {
            let own = state.middles[place]
            var sum = Self.length(Spot(own.x / aspect, own.y)) * 0.6 / Double(blocks.count)
            for number in blockLinksOf[place] {
                let link = blockLinks[number], other = link.one == place ? link.other : link.one
                sum += Self.length(state.middles[other] - own) * (link.weight / total * 1.6)
                if blocks.count <= 30 {
                    for third in blocks.indices where third != place && third != other { if passes(own, state.middles[other], third, state) { sum += 60 } }
                }
            }
            if blocks.count <= 30 {
                for link in blockLinks where link.one != place && link.other != place { if passes(state.middles[link.one], state.middles[link.other], place, state) { sum += 60 } }
            }
            return sum
        }

        var size = extent(state)
        for step in 0..<steps {
            if step.isMultiple(of: 256) { try Task.checkCancellation() }
            let left = 1 - Double(step) / Double(steps), heat = reach * 0.12 * left * left + 0.05
            let place = random.below(blocks.count), old = state
            var second: Int?
            switch random.below(10) {
            case 0:
                second = random.below(blocks.count)
                state.middles.swapAt(place, second!)
            case 1, 2:
                state.shapes[place] = random.below(blocks[place].shapes.count)
            case 3 where !blockLinksOf[place].isEmpty:
                let link = blockLinks[blockLinksOf[place][random.below(blockLinksOf[place].count)]], other = link.one == place ? link.other : link.one
                let angle = random.next() * 2 * .pi, way = blocks[place].shapes[state.shapes[place]].half + blocks[other].shapes[state.shapes[other]].half + Spot(repeating: Self.circleGap)
                state.middles[place] = state.middles[other] + Spot(cos(angle), sin(angle)) * way
            default:
                let far = reach * (0.02 + 0.5 * left)
                state.middles[place] += Spot(random.next() - 0.5, random.next() - 0.5) * far * (random.below(4) == 0 ? 0.2 : 1)
            }
            func isFree(_ place: Int) -> Bool { !overlaps(place, at: state.middles[place], blocks[place].shapes[state.shapes[place]], state, blocks.indices) }
            guard isFree(place), second.map(isFree) ?? true else { state = old; continue }
            let newSize = extent(state)
            var change = newSize - size + cost(place, state) - cost(place, old)
            if let second, second != place { change += cost(second, state) - cost(second, old) }
            if change <= 0 || random.next() < exp(-change / heat) { size = newSize } else { state = old }
        }
    }

    /// Whether the line between two blocks runs through the middle of a third one.
    private func passes(_ one: Spot, _ other: Spot, _ block: Int, _ state: State) -> Bool {
        let half = blocks[block].shapes[state.shapes[block]].half
        return Self.away(state.middles[block], from: one, to: other) < min(half.x, half.y) * 0.9
    }

    /// Swaps people inside their circle until those with the most in common, and the way to other circles, are short.
    private func seat(_ state: State) throws -> [Spot] {
        var spots = Array(repeating: Spot.zero, count: radii.count)
        for (number, block) in blocks.enumerated() {
            let slots = blocks[number].shapes[state.shapes[number]].slots
            for (member, slot) in zip(block.members, slots) { spots[member] = state.middles[number] + slot }
        }
        func ways(_ person: Int, without other: Int) -> Double {
            var sum = 0.0
            for number in linksOf[person] {
                let link = links[number], second = link.one == person ? link.other : link.one
                guard second != other else { continue }
                // Lines to other circles count more, there are few of them and they are long.
                sum += Self.length(spots[second] - spots[person]) * link.weight * (blockOf[second] == blockOf[person] ? 1 : 3)
            }
            return sum
        }
        for _ in 0..<8 {
            var hasChanged = false
            for block in blocks where block.members.count > 1 {
                for (number, one) in block.members.enumerated() {
                    try Task.checkCancellation()
                    for other in block.members.dropFirst(number + 1) {
                        let before = ways(one, without: other) + ways(other, without: one)
                        spots.swapAt(one, other)
                        if ways(one, without: other) + ways(other, without: one) < before - 1e-6 { hasChanged = true } else { spots.swapAt(one, other) }
                    }
                }
            }
            if !hasChanged { break }
        }
        return spots
    }

    /// `settle` only knows circles as a whole. With a few people there is time to look at every single line as well.
    private func refine(_ start: State, _ seated: [Spot], turn: Int) throws -> [Spot] {
        guard blocks.count > 1, radii.count <= Self.fewPeople else { return seated }
        var random = Random(state: UInt64(truncatingIfNeeded: turn) &+ 7)
        var state = start, spots = seated, cost = quality(spots)
        var best = (spots: spots, cost: cost)
        let steps = min(3000, 6_000_000 / max(1, links.count * (links.count + radii.count)))
        for step in 0..<steps {
            try Task.checkCancellation()
            let left = 1 - Double(step) / Double(steps), heat = 12 * left * left + 0.05
            let (oldState, oldSpots) = (state, spots)
            let one = random.below(blocks.count), members = blocks[one].members
            func move(_ block: Int, to middle: Spot) {
                for member in blocks[block].members { spots[member] += middle - state.middles[block] }
                state.middles[block] = middle
            }
            switch random.below(5) {
            case 0 where members.count > 1:
                spots.swapAt(members[random.below(members.count)], members[random.below(members.count)])
            case 1:
                let other = random.below(blocks.count), (from, to) = (state.middles[one], state.middles[other])
                move(one, to: to)
                if other != one { move(other, to: from) }
                if overlaps(other, at: state.middles[other], blocks[other].shapes[state.shapes[other]], state, blocks.indices) { (state, spots) = (oldState, oldSpots); continue }
            default:
                move(one, to: state.middles[one] + Spot(random.next() - 0.5, random.next() - 0.5) * (20 + 240 * left))
            }
            guard !overlaps(one, at: state.middles[one], blocks[one].shapes[state.shapes[one]], state, blocks.indices) else { (state, spots) = (oldState, oldSpots); continue }
            let new = quality(spots)
            if new <= cost || random.next() < exp((cost - new) / heat) {
                cost = new
                if cost < best.cost - 1e-6 { best = (spots, cost) }
            } else { (state, spots) = (oldState, oldSpots) }
        }
        return best.spots
    }

    /// Lower is better: short lines, few crossings, nobody in front of a line that is not theirs, a well filled screen.
    private func quality(_ spots: [Spot]) -> Double {
        let width = spots.map(\.x).max()! - spots.map(\.x).min()!, height = spots.map(\.y).max()! - spots.map(\.y).min()!
        let total = max(links.reduce(0) { $0 + $1.weight }, 1e-9)
        var sum = max(width / aspect, height) * 1.2 + links.reduce(0) { $0 + Self.length(spots[$1.one] - spots[$1.other]) * $1.weight } / total * 1.5
        guard spots.count <= Self.fewPeople else { return sum }
        for (number, link) in links.enumerated() {
            for person in spots.indices where person != link.one && person != link.other {
                if Self.away(spots[person], from: spots[link.one], to: spots[link.other]) < radii[person] + 3 { sum += 150 }
            }
            for second in links.dropFirst(number + 1) where link.one != second.one && link.one != second.other && link.other != second.one && link.other != second.other {
                func side(_ point: Int, _ link: Link) -> Double {
                    let (way, to) = (spots[link.other] - spots[link.one], spots[point] - spots[link.one])
                    return way.x * to.y - way.y * to.x
                }
                if side(second.one, link) * side(second.other, link) < 0, side(link.one, second) * side(link.other, second) < 0 { sum += 6 }
            }
        }
        return sum
    }

    static func length(_ way: Spot) -> Double { (way.x * way.x + way.y * way.y).squareRoot() }

    static func away(_ point: Spot, from one: Spot, to other: Spot) -> Double {
        let way = other - one, to = point - one
        let part = max(0, min(1, (way.x * to.x + way.y * to.y) / max(way.x * way.x + way.y * way.y, 1e-9)))
        return length(to - way * part)
    }

    /// SplitMix64. The generator of the system gives other numbers every time.
    private struct Random {
        var state: UInt64

        mutating func next() -> Double {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double((mixed ^ (mixed >> 31)) >> 11) / Double(1 << 53)
        }

        mutating func below(_ count: Int) -> Int { min(count - 1, Int(next() * Double(count))) }
    }
}
