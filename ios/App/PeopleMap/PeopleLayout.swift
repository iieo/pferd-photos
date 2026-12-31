import CoreGraphics
import Foundation

/// Where everybody stands on the map. The same people and options always give the same map.
nonisolated struct PeopleLayout: Sendable {
    struct Node: Identifiable, Sendable {
        let id: String
        let name: String
        let center: CGPoint
        let radius: CGFloat
        /// Index into `circles`, `nil` for people who belong to none.
        let circle: Int?
    }

    struct Line: Sendable {
        /// Indexes into `nodes`.
        let one: Int
        let other: Int
        /// From 0 to 1, compared with the closest pair.
        let strength: Double
    }

    let version = UUID()
    let nodes: [Node]
    let lines: [Line]
    /// Largest first, everybody by their identifier.
    let circles: [[String]]
    let size: CGSize

    static let empty = PeopleLayout(nodes: [], lines: [], circles: [], size: .zero)
    /// Free room around every face.
    static let gap = 14.0
    /// How much more of it there is above and below, for the names.
    static let rise = 1.4
    /// Between groups that share no photo.
    static let groupGap = 20.0
    /// Width divided by height of a map on a phone.
    private static let phoneShape = 0.6

    @concurrent
    static func make(_ network: PeopleNetwork, _ options: PeopleMapOptions) async throws -> PeopleLayout { try arrange(network, options) }

    static func arrange(_ network: PeopleNetwork, _ options: PeopleMapOptions) throws -> PeopleLayout {
        let everyone = network.people.sorted { $0.id < $1.id }
        let most = Double(max(1, everyone.map(\.photos).max() ?? 1))
        let mostShared = Double(max(1, network.pairs.first?.photos ?? 1))
        let all = Dictionary(uniqueKeysWithValues: everyone.map { ($0.id, $0) })
        let pairs = network.pairs.filter { $0.photos >= options.fewestShared }.sorted { $0.id < $1.id }
        let linked = Set(pairs.flatMap { [$0.one, $0.other] })

        let people = everyone.filter { linked.contains($0.id) }
        let places = Dictionary(uniqueKeysWithValues: people.enumerated().map { ($1.id, $0) })
        let links = pairs.map { pair in
            let shared = Double(pair.photos)
            let weight = options.closeness == .manyPhotos ? shared / mostShared : shared / (Double(max(1, all[pair.one]!.photos)) * Double(max(1, all[pair.other]!.photos))).squareRoot()
            return PeopleCircles.Link(one: places[pair.one]!, other: places[pair.other]!, weight: weight)
        }

        func radius(_ person: PeopleNetwork.Person) -> Double { 15 + 19 * (Double(person.photos) / most).squareRoot() }
        let radii = people.map(radius)
        var spots = Array(repeating: SIMD2<Double>.zero, count: people.count)
        // Without a line nothing holds two groups together, they would push each other to the ends of the map.
        let parts = try separate(count: people.count, links: links).map { part in
            let inPart = Dictionary(uniqueKeysWithValues: part.enumerated().map { ($1, $0) })
            let own = links.compactMap { link in inPart[link.one].map { PeopleCircles.Link(one: $0, other: inPart[link.other]!, weight: link.weight) } }
            let shape = try Forces.arrange(part.map { start(people[$0].id, options.arrangement) }, links: own)
            return (people: part, spots: try spread(upright(shape), radii: part.map { radii[$0] }))
        }
        for (part, moved) in zip(parts, try pack(parts.map { part in zip(part.spots, part.people).map { Disk(center: $0, radius: radii[$1]) } })) {
            for (person, spot) in zip(part.people, moved) { spots[person] = spot }
        }

        let found = try PeopleCircles.find(count: people.count, links: links)
        var groups: [[Int]] = Array(repeating: [], count: (found.max() ?? -1) + 1)
        for (place, circle) in found.enumerated() { groups[circle].append(place) }
        groups = groups.enumerated().filter { $1.count > 1 }.sorted { ($1.element.count, $0.offset) < ($0.element.count, $1.offset) }.map(\.element)
        var circleOf: [Int: Int] = [:]
        for (number, group) in groups.enumerated() { for place in group { circleOf[place] = number } }

        let edge = 40.0
        let left = zip(spots, people).map { $0.x - radius($1) }.min() ?? 0, top = zip(spots, people).map { $0.y - radius($1) }.min() ?? 0
        let right = zip(spots, people).map { $0.x + radius($1) }.max() ?? 0, bottom = zip(spots, people).map { $0.y + radius($1) }.max() ?? 0
        var nodes = people.enumerated().map { place, person in
            Node(id: person.id, name: person.name, center: CGPoint(x: spots[place].x - left + edge, y: spots[place].y - top + edge), radius: radius(person), circle: circleOf[place])
        }
        var size = people.isEmpty ? CGSize(width: edge * 2, height: edge) : CGSize(width: right - left + edge * 2, height: bottom - top + edge * 2)

        // They stand below in rows, so that the map above stays as it is.
        let lonely = network.people.filter { !linked.contains($0.id) && (!options.hidesLonely || linked.isEmpty || $0.id == options.kept) }
        if !lonely.isEmpty {
            let cell = 96.0
            let columns = max(1, min(lonely.count, max(Int((size.width - edge) / cell), Int(Double(lonely.count).squareRoot().rounded(.up)))))
            size.width = max(size.width, Double(columns) * cell + edge)
            for (number, person) in lonely.enumerated() {
                let row = Double(number / columns), inRow = Double(min(columns, lonely.count - number / columns * columns))
                let x = size.width / 2 + (Double(number % columns) - (inRow - 1) / 2) * cell
                nodes.append(Node(id: person.id, name: person.name, center: CGPoint(x: x, y: size.height + row * cell + cell / 2 - edge / 2), radius: radius(person), circle: nil))
            }
            size.height += (Double((lonely.count - 1) / columns) + 1) * cell
        }

        let strongest = max(links.map(\.weight).max() ?? 1, .leastNormalMagnitude)
        return PeopleLayout(
            nodes: nodes, lines: links.map { Line(one: $0.one, other: $0.other, strength: $0.weight / strongest) },
            circles: groups.map { $0.map { people[$0].id } }, size: size)
    }

    /// Everybody who is connected by lines, the largest group first.
    private static func separate(count: Int, links: [PeopleCircles.Link]) -> [[Int]] {
        var neighbours: [[Int]] = Array(repeating: [], count: count)
        for link in links { neighbours[link.one].append(link.other); neighbours[link.other].append(link.one) }
        var isSeen = Array(repeating: false, count: count)
        var parts: [[Int]] = []
        for first in 0..<count where !isSeen[first] {
            isSeen[first] = true
            var part = [first], next = 0
            while next < part.count {
                for other in neighbours[part[next]] where !isSeen[other] { isSeen[other] = true; part.append(other) }
                next += 1
            }
            parts.append(part.sorted())
        }
        return parts.sorted { ($1.count, $0[0]) < ($0.count, $1[0]) }
    }

    private struct Disk {
        var center: SIMD2<Double>
        let radius: Double
    }

    /// Puts each group as close to the others as it can get, so that all of them fill a screen as well as possible.
    private static func pack(_ parts: [[Disk]]) throws -> [[SIMD2<Double>]] {
        func box(_ disks: [Disk]) -> (low: SIMD2<Double>, high: SIMD2<Double>) {
            (SIMD2(disks.map { $0.center.x - $0.radius }.min()!, disks.map { $0.center.y - $0.radius * rise }.min()!), SIMD2(disks.map { $0.center.x + $0.radius }.max()!, disks.map { $0.center.y + $0.radius * rise }.max()!))
        }
        func middle(_ disks: [Disk]) -> SIMD2<Double> { let box = box(disks); return (box.low + box.high) / 2 }

        var placed: [Disk] = []
        var result: [[SIMD2<Double>]] = []
        for part in parts {
            try Task.checkCancellation()
            let from = placed.isEmpty ? .zero : middle(placed), own = middle(part)
            var disks = part.map { Disk(center: $0.center - own + from, radius: $0.radius) }
            if !placed.isEmpty {
                let (taken, new) = (box(placed), box(disks))
                var best: (way: SIMD2<Double>, cost: Double)?
                for step in 0..<24 {
                    let angle = Double(step) * .pi / 12, direction = SIMD2(cos(angle), sin(angle))
                    let way = direction * reach(disks, placed, direction)
                    let size = SIMD2(max(taken.high.x, new.high.x + way.x) - min(taken.low.x, new.low.x + way.x), max(taken.high.y, new.high.y + way.y) - min(taken.low.y, new.low.y + way.y))
                    let cost = max(size.x / phoneShape, size.y) + (way.x * way.x + way.y * way.y).squareRoot() / 100
                    if cost < (best?.cost ?? .infinity) - 1e-6 { best = (way, cost) }
                }
                for place in disks.indices { disks[place].center += best!.way }
            }
            placed += disks
            result.append(disks.map(\.center))
        }
        return result
    }

    /// How far `disks` have to go in one direction until they no longer touch the others.
    private static func reach(_ disks: [Disk], _ others: [Disk], _ direction: SIMD2<Double>) -> Double {
        // Names need more room above and below, so heights are compared in a flattened map.
        let (x, y) = (direction.x, direction.y / rise)
        let square = x * x + y * y
        var blocked: [(from: Double, to: Double)] = []
        for one in disks {
            for other in others {
                let (wayX, wayY) = (one.center.x - other.center.x, (one.center.y - other.center.y) / rise)
                let needed = one.radius + other.radius + gap + groupGap
                let half = (wayX * x + wayY * y) / square
                let inside = half * half - (wayX * wayX + wayY * wayY - needed * needed) / square
                guard inside > 0, -half + inside.squareRoot() > 0 else { continue }
                blocked.append((-half - inside.squareRoot(), -half + inside.squareRoot()))
            }
        }
        blocked.sort { $0.from < $1.from }
        var free = 0.0
        for block in blocked {
            if block.from > free { break }
            free = max(free, block.to)
        }
        return free + 0.01
    }

    /// A first place that depends on nothing but the person. `Hasher` would give another one after every launch.
    private static func start(_ id: String, _ arrangement: Int) -> SIMD2<Double> {
        var state: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in id.utf8 { state = (state ^ UInt64(byte)) &* 0x100_0000_01B3 }
        state ^= UInt64(truncatingIfNeeded: arrangement) &* 0x9E37_79B9_7F4A_7C15
        func next() -> Double {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double((mixed ^ (mixed >> 31)) >> 11) / Double(1 << 53)
        }
        return SIMD2(next() - 0.5, next() - 0.5) * 100
    }

    /// Turns the longest side upwards, that fits a phone best.
    private static func upright(_ spots: [SIMD2<Double>]) -> [SIMD2<Double>] {
        guard spots.count > 1 else { return spots }
        let middle = spots.reduce(.zero, +) / Double(spots.count)
        var (xx, xy, yy) = (0.0, 0.0, 0.0)
        for spot in spots {
            let way = spot - middle
            xx += way.x * way.x; xy += way.x * way.y; yy += way.y * way.y
        }
        let turn = .pi / 2 - atan2(2 * xy, xx - yy) / 2
        let (sine, cosine) = (sin(turn), cos(turn))
        return spots.map { let way = $0 - middle; return SIMD2(way.x * cosine - way.y * sine, way.x * sine + way.y * cosine) }
    }

    /// Gives everybody enough room and pushes faces apart that would cover each other.
    private static func spread(_ start: [SIMD2<Double>], radii: [Double]) throws -> [SIMD2<Double>] {
        guard start.count > 1 else { return start }
        var spots = start.map { SIMD2($0.x, $0.y / rise) }
        let (left, right) = (spots.map(\.x).min()!, spots.map(\.x).max()!), (top, bottom) = (spots.map(\.y).min()!, spots.map(\.y).max()!)
        let room = radii.reduce(0) { $0 + pow(2 * $1 + gap * 2, 2) } * 1.7
        let area = max((right - left) * (bottom - top), pow(max(right - left, bottom - top), 2) / 4, 1e-9)
        // A few people need no more room than it takes to keep them apart.
        var enough = 0.0
        for one in spots.indices {
            for other in spots.indices.dropFirst(one + 1) {
                let way = spots[other] - spots[one]
                enough = max(enough, (radii[one] + radii[other] + gap + 10) / max((way.x * way.x + way.y * way.y).squareRoot(), 1e-9))
            }
        }
        spots = spots.map { $0 * min((room / area).squareRoot(), enough) }
        var round = 0
        while true {
            try Task.checkCancellation()
            var isClear = true
            for one in spots.indices {
                for other in (one + 1)..<max(one + 1, spots.count) {
                    let needed = radii[one] + radii[other] + gap
                    var way = spots[other] - spots[one]
                    let square = way.x * way.x + way.y * way.y
                    guard square < needed * needed - 1e-6 else { continue }
                    isClear = false
                    var distance = square.squareRoot()
                    if distance < 1e-6 { way = SIMD2(cos(Double(other)), sin(Double(other))); distance = 1 }
                    let push = way / distance * (needed - square.squareRoot() + 0.01) / 2
                    spots[one] -= push
                    spots[other] += push
                }
            }
            if isClear { return spots.map { SIMD2($0.x, $0.y * rise) } }
            round += 1
            // Too crowded to sort itself out, so everybody gets a little more room.
            if round.isMultiple(of: 40) { spots = spots.map { $0 * 1.06 } }
        }
    }
}

/// ForceAtlas2 (Jacomy, Venturini, Heymann and Bastian, 2014): everybody pushes everybody away, shared photos pull
/// together, and a weak pull to the middle keeps circles from drifting off. People who swing back and forth slow down.
private nonisolated enum Forces {
    static func arrange(_ start: [SIMD2<Double>], links: [PeopleCircles.Link], rounds: Int = 500) throws -> [SIMD2<Double>] {
        let count = start.count
        guard count > 1 else { return start }
        var mass = Array(repeating: 1.0, count: count)
        for link in links { mass[link.one] += 1; mass[link.other] += 1 }
        // Only the differences between the links matter, not in what unit they are measured.
        let usual = links.reduce(0) { $0 + $1.weight } / Double(max(1, links.count))
        let pull = links.map { $0.weight / usual }

        var spots = start
        var forces = Array(repeating: SIMD2<Double>.zero, count: count)
        var before = forces
        var speed = 1.0
        for _ in 0..<rounds {
            try Task.checkCancellation()
            for place in 0..<count {
                let distance = max(length(spots[place]), 1e-6)
                forces[place] = spots[place] / distance * (-0.5 * mass[place])
            }
            spots.withUnsafeBufferPointer { spots in
                mass.withUnsafeBufferPointer { mass in
                    forces.withUnsafeMutableBufferPointer { forces in
                        for one in 0..<count {
                            let (x, y) = (spots[one].x, spots[one].y)
                            var (ownX, ownY) = (0.0, 0.0)
                            for other in (one + 1)..<max(one + 1, count) {
                                let (wayX, wayY) = (x - spots[other].x, y - spots[other].y)
                                let push = 4 * mass[one] * mass[other] / max(wayX * wayX + wayY * wayY, 1e-4)
                                ownX += wayX * push; ownY += wayY * push
                                forces[other].x -= wayX * push; forces[other].y -= wayY * push
                            }
                            forces[one].x += ownX; forces[one].y += ownY
                        }
                    }
                }
            }
            for (link, pull) in zip(links, pull) {
                let force = (spots[link.other] - spots[link.one]) * pull
                forces[link.one] += force
                forces[link.other] -= force
            }

            var (swinging, traction) = (0.0, 0.0)
            for place in 0..<count {
                swinging += mass[place] * length(forces[place] - before[place])
                traction += mass[place] * length(forces[place] + before[place]) / 2
            }
            speed = min(traction / max(swinging, 1e-9), speed * 1.5)
            for place in 0..<count {
                let force = length(forces[place])
                guard force > 1e-9 else { continue }
                let swing = length(forces[place] - before[place])
                spots[place] += forces[place] * min(0.1 * speed / (1 + speed * swing.squareRoot()), 10 / force)
            }
            swap(&before, &forces)
        }
        return spots
    }

    private static func length(_ way: SIMD2<Double>) -> Double { (way.x * way.x + way.y * way.y).squareRoot() }
}
