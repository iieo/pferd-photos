import CoreGraphics
import Foundation

/// How large the names are that the map has to leave room for.
nonisolated struct PeopleLabels: Sendable {
    struct Name: Sendable {
        let full: String
        let short: String
        let fullSize: CGSize
        let shortSize: CGSize
    }

    /// Longer names end with dots.
    private static let widest = 150.0
    let size: @Sendable (String) -> CGSize

    /// Close to the font of the map in its usual size, for places without fonts.
    static let usual = PeopleLabels { CGSize(width: Double($0.count) * 7.4, height: 16) }

    func names(_ names: [String]) -> [Name] {
        zip(names, Self.short(names)).map { full, short in
            func room(_ size: CGSize) -> CGSize { CGSize(width: min(size.width.rounded(.up), Self.widest) + 8, height: size.height.rounded(.up) + 2) }
            let fullSize = size(full), shortSize = size(short)
            // A whole first name says more than a cut off one.
            let isLong = fullSize.width > Self.widest
            return Name(full: isLong ? short : full, short: short, fullSize: room(isLong ? shortSize : fullSize), shortSize: room(shortSize))
        }
    }

    /// First names, with a letter of the last name where two people share one.
    private static func short(_ names: [String]) -> [String] {
        let parts = names.map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        let first = Dictionary(grouping: parts.compactMap(\.first)) { $0 }.mapValues(\.count)
        return zip(names, parts).map { name, parts in
            guard parts.count > 1 else { return name }
            guard first[parts[0], default: 0] > 1 else { return parts[0] }
            guard let letter = parts.last?.first, letter.isLetter else { return name }
            return "\(parts[0]) \(letter)."
        }
    }
}

/// Finds a place for as many names as possible without covering a face or another name.
nonisolated struct PeopleMapNames {
    struct Face {
        let center: CGPoint
        let radius: CGFloat
        let full: CGSize
        let short: CGSize
    }

    struct Place: Equatable {
        let frame: CGRect
        let isShort: Bool
    }

    static let space = 2.0
    private static let cell = 90.0
    private let faces: [Face]
    private let near: [Cell: [Int]]

    private struct Cell: Hashable {
        let x: Int
        let y: Int
    }

    init(_ faces: [Face]) {
        self.faces = faces
        near = Dictionary(grouping: faces.indices) { Cell(x: Int(faces[$0].center.x / Self.cell), y: Int(faces[$0].center.y / Self.cell)) }
    }

    /// `order` says who comes first, `always` who gets the whole name no matter what it covers. Names stay on a map of the given size.
    func places(order: [Int], always: Set<Int> = [], size: CGSize) -> [Int: Place] {
        var found: [Int: Place] = [:]
        var taken: [Cell: [(number: Int, frame: CGRect)]] = [:]
        let largest = faces.map(\.radius).max() ?? 0

        func place(_ number: Int, isShort: Bool, below: Bool) -> Place {
            let face = faces[number], name = isShort ? face.short : face.full
            let x = min(max(face.center.x - name.width / 2, 2), max(2, size.width - name.width - 2))
            let y = below ? face.center.y + face.radius + Self.space : face.center.y - face.radius - Self.space - name.height
            return Place(frame: CGRect(origin: CGPoint(x: x, y: y), size: name), isShort: isShort)
        }
        func isFree(_ frame: CGRect, for number: Int) -> Bool {
            frame.minY >= 0 && frame.maxY <= size.height
                && !cells(frame).contains { taken[$0]?.contains { $0.number != number && $0.frame.intersects(frame) } == true }
                && !cells(frame.insetBy(dx: -largest, dy: -largest)).contains { near[$0]?.contains { $0 != number && covers(frame, faces[$0]) } == true }
        }
        func take(_ place: Place, for number: Int) {
            if let old = found[number] { for cell in cells(old.frame) { taken[cell]?.removeAll { $0.number == number } } }
            found[number] = place
            for cell in cells(place.frame) { taken[cell, default: []].append((number, place.frame)) }
        }

        for number in order where always.contains(number) { take(place(number, isShort: false, below: true), for: number) }
        // First everybody gets a short name, then whoever has the room for it the whole one. So one long name does not cost others theirs.
        for number in order where found[number] == nil {
            if let free = [true, false].lazy.map({ place(number, isShort: true, below: $0) }).first(where: { isFree($0.frame, for: number) }) { take(free, for: number) }
        }
        for number in order {
            guard let old = found[number], old.isShort else { continue }
            let whole = place(number, isShort: false, below: old.frame.midY > faces[number].center.y)
            if faces[number].full == faces[number].short || isFree(whole.frame, for: number) { take(whole, for: number) }
        }
        return found
    }

    private func covers(_ frame: CGRect, _ face: Face) -> Bool {
        let nearest = CGPoint(x: min(max(face.center.x, frame.minX), frame.maxX), y: min(max(face.center.y, frame.minY), frame.maxY))
        return hypot(nearest.x - face.center.x, nearest.y - face.center.y) < face.radius
    }

    private func cells(_ frame: CGRect) -> [Cell] {
        func cell(_ value: CGFloat) -> Int { Int((value / Self.cell).rounded(.down)) }
        return (cell(frame.minY)...cell(frame.maxY)).flatMap { y in (cell(frame.minX)...cell(frame.maxX)).map { Cell(x: $0, y: y) } }
    }
}
