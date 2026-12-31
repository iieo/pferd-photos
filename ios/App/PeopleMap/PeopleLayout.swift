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
    /// Free room around every face with its name.
    static let gap = 10.0
    /// The part of a small phone that shows the map. Larger ones only have more room.
    static let phone = CGSize(width: 375, height: 590)
    /// Up to this many people all names can be read without zooming in.
    static let mostNamed = 24
    private static let edge = 6.0

    @concurrent
    static func make(_ network: PeopleNetwork, _ options: PeopleMapOptions, _ labels: PeopleLabels = .usual) async throws -> PeopleLayout { try arrange(network, options, labels) }

    static func arrange(_ network: PeopleNetwork, _ options: PeopleMapOptions, _ labels: PeopleLabels = .usual) throws -> PeopleLayout {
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
        let strongest = max(links.map(\.weight).max() ?? 1, .leastNormalMagnitude)

        let found = try PeopleCircles.find(count: people.count, links: links)
        var groups: [[Int]] = Array(repeating: [], count: (found.max() ?? -1) + 1)
        for (place, circle) in found.enumerated() { groups[circle].append(place) }
        groups = groups.enumerated().filter { $1.count > 1 }.sorted { ($1.element.count, $0.offset) < ($0.element.count, $1.offset) }.map(\.element)
        var circleOf: [Int?] = Array(repeating: nil, count: people.count)
        for (number, group) in groups.enumerated() { for place in group { circleOf[place] = number } }

        // They stand below in rows, so that the map above stays as it is.
        let lonely = network.people.filter { !linked.contains($0.id) && (!options.hidesLonely || linked.isEmpty || $0.id == options.kept) }
        let shown = people + lonely
        // Coarse steps for sizes and distances: one more photo should not rearrange the whole map.
        let radii = shown.map { 16 + 2 * (7 * (Double($0.photos) / most).squareRoot()).rounded() }
        let blockLinks = links.map { PeopleBlocks.Link(one: $0.one, other: $0.other, weight: 0.2 + 0.2 * (4 * $0.weight / strongest).rounded()) }
        let names = labels.names(shown.map(\.name)), full = names.map(\.fullSize), short = names.map(\.shortSize)

        /// With names of the given size, seen from the corner of the map.
        func map(_ names: [CGSize], _ scale: Double) throws -> (centers: [CGPoint], size: CGSize) {
            let cells = zip(radii, names).map { SIMD2(max(2 * $0, (($1.width * scale) / 6).rounded(.up) * 6) + gap, 2 * $0 + $1.height * scale + PeopleMapNames.space + gap) }
            let row = (cells.dropFirst(people.count).map(\.x).max() ?? 0, cells.dropFirst(people.count).map(\.y).max() ?? 0)
            // Room for the rows below is only taken from the map if they were asked for.
            let columnsHere = max(1, Int(phone.width * max(1, scale) / max(row.0, 1)))
            let rows = options.hidesLonely || lonely.isEmpty ? 0 : (lonely.count - 1) / columnsHere + 1
            let aspect = phone.width / max(phone.height * 0.4, phone.height - Double(rows) * row.1 / max(1, scale))

            let blocks = PeopleBlocks(cells: Array(cells.prefix(people.count)), radii: Array(radii.prefix(people.count)), circles: circleOf, links: blockLinks, aspect: aspect)
            var spots = try blocks.arrange(turn: options.arrangement)
            var size = CGSize.zero
            if !spots.isEmpty {
                func box() -> (low: SIMD2<Double>, high: SIMD2<Double>) {
                    (SIMD2(zip(spots, cells).map { $0.x - $1.x / 2 }.min()!, zip(spots, cells).map { $0.y - $1.y / 2 }.min()!), SIMD2(zip(spots, cells).map { $0.x + $1.x / 2 }.max()!, zip(spots, cells).map { $0.y + $1.y / 2 }.max()!))
                }
                // The side with room left is stretched. Nobody can get closer to anybody by that.
                let taken = box().high - box().low
                spots = spots.map { SIMD2($0.x * min(1.6, max(1, taken.y * aspect / taken.x)), $0.y * min(1.6, max(1, taken.x / aspect / taken.y))) }
                let (low, high) = box()
                spots = spots.map { $0 - low + edge }
                size = CGSize(width: high.x - low.x + edge * 2, height: high.y - low.y + edge * 2)
            }
            if !lonely.isEmpty {
                let columns = max(1, min(lonely.count, max(Int(size.width / row.0), min(columnsHere, Int(Double(lonely.count).squareRoot().rounded(.up))))))
                let width = max(size.width, Double(columns) * row.0 + edge * 2)
                spots = spots.map { SIMD2($0.x + (width - size.width) / 2, $0.y) }
                size = CGSize(width: width, height: max(size.height, edge))
                for number in lonely.indices {
                    let inRow = Double(min(columns, lonely.count - number / columns * columns))
                    spots.append(SIMD2(width / 2 + (Double(number % columns) - (inRow - 1) / 2) * row.0, size.height + (Double(number / columns) + 0.5) * row.1))
                }
                size.height += Double((lonely.count - 1) / columns + 1) * row.1 + edge
            }
            // The face stands at the top of its cell, the name below.
            return (zip(spots, cells).enumerated().map { place, both in CGPoint(x: both.0.x, y: both.0.y - both.1.y / 2 + gap / 2 + radii[place]) }, size)
        }

        var best: (centers: [CGPoint], size: CGSize)
        if shown.count <= mostNamed {
            // Names keep their size on the screen, so the smaller the map is shown the more room they need on it.
            func fits(_ map: (centers: [CGPoint], size: CGSize), _ scale: Double) -> Double { min(phone.width / map.size.width, phone.height / map.size.height) * scale }
            best = try map(full, 1)
            var most = fits(best, 1)
            search: for names in [full, short] {
                for scale in [1, 1.12, 1.25, 1.4, 1.6] {
                    if most >= 0.99 { break search }
                    let next = try map(names, scale), fit = fits(next, scale)
                    if fit > most || names == short && scale == 1 { (best, most) = (next, fit) }
                }
            }
        } else {
            // There are too many to read all names at once, the room for them comes with zooming in.
            best = try map(full, max(0.3, (Double(mostNamed) / Double(shown.count)).squareRoot()))
        }

        return PeopleLayout(
            nodes: shown.enumerated().map { place, person in Node(id: person.id, name: person.name, center: best.centers[place], radius: radii[place], circle: place < people.count ? circleOf[place] : nil) },
            lines: links.map { Line(one: $0.one, other: $0.other, strength: $0.weight / strongest) },
            circles: groups.map { $0.map { people[$0].id } }, size: best.size)
    }
}
