import PencilKit
import UIKit

/// A color of the editor in sRGB, as 0xRRGGBB.
nonisolated struct EditColor: RawRepresentable, Codable, Hashable, Sendable {
    let rawValue: Int
    init(rawValue: Int) { self.rawValue = rawValue }

    static let white = EditColor(rawValue: 0xFFFFFF)
    static let black = EditColor(rawValue: 0)
    static let red = EditColor(rawValue: 0xE5352B)

    init(_ color: UIColor) {
        var (red, green, blue, alpha): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func part(_ value: CGFloat) -> Int { Int((min(1, max(0, value)) * 255).rounded()) }
        rawValue = part(red) << 16 | part(green) << 8 | part(blue)
    }

    /// The average of a few pixels around a point that goes from 0 to 1, with the origin at the top left.
    init?(of image: CGImage, at point: CGPoint) {
        let x = min(image.width - 1, max(0, Int(point.x * Double(image.width)))), y = min(image.height - 1, max(0, Int(point.y * Double(image.height))))
        guard let part = image.cropping(to: CGRect(x: x - 1, y: y - 1, width: 3, height: 3)),
              let canvas = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        canvas.interpolationQuality = .high
        canvas.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let data = canvas.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        rawValue = Int(data[0]) << 16 | Int(data[1]) << 8 | Int(data[2])
    }

    var isSound: Bool { (0...0xFFFFFF).contains(rawValue) }
    var ui: UIColor { UIColor(red: Double(rawValue >> 16 & 0xFF) / 255, green: Double(rawValue >> 8 & 0xFF) / 255, blue: Double(rawValue & 0xFF) / 255, alpha: 1) }
    /// Whether black is easier to read on it than white.
    var isLight: Bool { Brand.contrast(rawValue, 0) >= Brand.contrast(rawValue, 0xFFFFFF) }
}

/// What a finger draws with. The last one is used again the next time.
nonisolated struct EditPen: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable, CodingKeyRepresentable {
        case pen, marker, pencil, fountain, eraser, shape, lasso, words

        var ink: PKInkingTool.InkType? {
            switch self {
            case .pen: .pen
            case .marker: .marker
            case .pencil: .pencil
            case .fountain: .fountainPen
            default: nil
            }
        }

        var hasColor: Bool { self != .eraser && self != .lasso }

        /// Points on the screen while the whole picture is shown. PencilKit allows no others.
        fileprivate var widths: ClosedRange<CGFloat> { ink?.validWidthRange ?? (self == .eraser ? PKEraserTool.EraserType.fixedWidthBitmap.validWidthRange : 1.5...30) }
    }

    struct Line: Codable, Equatable, Sendable {
        /// From the thinnest to the widest, 0 to 1.
        var width = 0.4
        var opacity = 1.0
        static let opacities = 0.1...1.0
    }

    var kind = Kind.pen
    var color = EditColor.red
    var shape = EditShape.Kind.arrow
    /// Only what the finger touches, otherwise the whole line.
    var erasesParts = false
    private var lines: [Kind: Line] = [.marker: Line(width: 0.5, opacity: 0.5)]

    var line: Line {
        get { lines[kind] ?? Line() }
        set { lines[kind] = newValue }
    }

    var width: CGFloat {
        let widths = kind.widths
        // Finer steps where a line is thin.
        return widths.lowerBound + (widths.upperBound - widths.lowerBound) * line.width * line.width
    }

    var tool: any PKTool {
        if let ink = kind.ink { return PKInkingTool(ink, color: color.ui.withAlphaComponent(line.opacity), width: width) }
        if kind == .lasso { return PKLassoTool() }
        return erasesParts ? PKEraserTool(.fixedWidthBitmap, width: width) : PKEraserTool(.vector)
    }

    // MARK: Kept

    private static let key = "edit-pen"

    static var last: EditPen {
        guard let data = UserDefaults.standard.data(forKey: key), var pen = try? JSONDecoder().decode(EditPen.self, from: data), pen.isSound else { return EditPen() }
        // Nothing is erased or moved by a finger that only wants to draw.
        if pen.kind.ink == nil { pen.kind = .pen }
        return pen
    }

    func keep() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key) }

    var isSound: Bool { color.isSound && lines.values.allSatisfy { (0...1).contains($0.width) && Line.opacities.contains($0.opacity) } }
}

/// A straight shape. It is kept as a line of the drawing, so it can be erased and moved like one.
nonisolated struct EditShape: Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable { case arrow, line, rectangle, ellipse }

    var kind: Kind
    var from: CGPoint
    var to: CGPoint

    var length: Double { hypot(to.x - from.x, to.y - from.y) }

    /// Almost straight becomes straight, almost a square becomes one.
    var snapped: EditShape {
        var shape = self
        let (across, down) = (to.x - from.x, to.y - from.y)
        switch kind {
        case .arrow, .line:
            if abs(down) < abs(across) * 0.05 { shape.to.y = from.y } else if abs(across) < abs(down) * 0.05 { shape.to.x = from.x }
        case .rectangle, .ellipse:
            let side = max(abs(across), abs(down))
            if abs(abs(across) - abs(down)) < side * 0.06 { shape.to = CGPoint(x: from.x + (across < 0 ? -side : side), y: from.y + (down < 0 ? -side : side)) }
        }
        return shape
    }

    /// Corners in the order in which a pen would draw them, without lifting it.
    private func corners(_ width: CGFloat) -> [CGPoint] {
        switch kind {
        case .line: return [from, to]
        case .arrow:
            let angle = atan2(to.y - from.y, to.x - from.x), head = min(max(14, width * 4), length * 0.6)
            let sides = [-1.0, 1].map { side in CGPoint(x: to.x - head * cos(angle + side * 0.55), y: to.y - head * sin(angle + side * 0.55)) }
            return [from, to, sides[0], to, sides[1]]
        case .rectangle:
            let corners = CGRect(around: [from, to]).corners
            return corners + [corners[0]]
        case .ellipse:
            let area = CGRect(around: [from, to]), count = 72
            return (0...count).map { step in
                let angle = Double(step) / Double(count) * 2 * .pi
                return CGPoint(x: area.midX + area.width / 2 * cos(angle), y: area.midY + area.height / 2 * sin(angle))
            }
        }
    }

    func path(_ width: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: corners(width))
        return path
    }

    func stroke(_ color: EditColor, opacity: Double, width: CGFloat) -> PKStroke {
        // Three times the same point makes a sharp corner in the soft line of PencilKit.
        let places = kind == .ellipse ? corners(width) : corners(width).flatMap { [$0, $0, $0] }
        // How wide PencilKit draws a point of this size.
        let side = width / 2 + 2
        let points = places.enumerated().map { index, place in
            PKStrokePoint(location: place, timeOffset: Double(index) * 0.01, size: CGSize(width: side, height: side), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKStroke(ink: PKInk(.pen, color: color.ui.withAlphaComponent(opacity)), path: PKStrokePath(controlPoints: points, creationDate: .now))
    }

    // MARK: Found in a line

    /// The shape somebody tried to draw, or `nil` when it is not clear.
    static func find(in points: [CGPoint]) -> EditShape? {
        guard points.count > 4, let first = points.first, let last = points.last else { return nil }
        let area = CGRect(around: points)
        let way = zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        let gap = hypot(last.x - first.x, last.y - first.y)
        guard hypot(area.width, area.height) >= 40 else { return nil }
        if gap > way * 0.88 {
            let (across, down) = ((last.x - first.x) / gap, (last.y - first.y) / gap)
            let farthest = points.map { point in abs((point.x - first.x) * down - (point.y - first.y) * across) }.max() ?? 0
            return farthest < gap * 0.08 ? EditShape(kind: .line, from: first, to: last).snapped : nil
        }
        guard gap < way * 0.2, min(area.width, area.height) >= 24 else { return nil }
        let (across, down) = (area.width / 2, area.height / 2)
        var (round, square) = (0.0, 0.0)
        for point in points {
            let (x, y) = (abs(point.x - area.midX) / across, abs(point.y - area.midY) / down)
            round += abs(hypot(x, y) - 1)
            square += 1 - max(x, y)
        }
        let isRound = round < square
        guard min(round, square) / Double(points.count) < 0.1 else { return nil }
        // Once around, not a scribble.
        let around = isRound ? 2 * Double.pi * ((across * across + down * down) / 2).squareRoot() : 4 * (across + down)
        guard (0.8...1.25).contains(way / around) else { return nil }
        return EditShape(kind: isRound ? .ellipse : .rectangle, from: area.origin, to: CGPoint(x: area.maxX, y: area.maxY)).snapped
    }
}
