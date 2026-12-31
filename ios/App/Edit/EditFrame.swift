import CoreGraphics

/// How the picture is turned, straightened and cut. All points go from 0 to 1 with the origin at the top left.
///
/// Order: mirror, quarter turns, then straightening and perspective around the center. The result lies in the "box", which has the
/// size of the turned picture. `crop` is a part of the box.
nonisolated struct EditFrame: Codable, Equatable, Sendable {
    enum Aspect: String, Codable, CaseIterable, Sendable, Identifiable {
        case free, original, square, fourThree, threeTwo, sixteenNine
        var id: String { rawValue }

        /// Longer side by shorter side.
        var ratio: Double? {
            switch self {
            case .free, .original: nil
            case .square: 1
            case .fourThree: 4.0 / 3
            case .threeTwo: 3.0 / 2
            case .sixteenNine: 16.0 / 9
            }
        }
    }

    static let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
    static let smallest = 0.05

    private(set) var turns = 0
    private(set) var isFlipped = false
    /// Degrees, clockwise.
    var angle = 0.0
    var vertical = 0.0
    var horizontal = 0.0
    /// What was chosen. `cut` is what is possible after straightening.
    var crop = whole
    var aspect = Aspect.free
    var isPortrait = false

    var isEmpty: Bool { self == EditFrame() }
    var isWarped: Bool { vertical != 0 || horizontal != 0 }

    func box(_ size: CGSize) -> CGSize { turns.isMultiple(of: 2) ? size : CGSize(width: size.height, height: size.width) }

    // MARK: Between the original and the box

    func toBox(_ point: CGPoint, of size: CGSize) -> CGPoint {
        var point = isFlipped ? CGPoint(x: 1 - point.x, y: point.y) : point
        for _ in 0..<turns { point = CGPoint(x: 1 - point.y, y: point.x) }
        let box = box(size), side = max(box.width, box.height) / 2
        let (x, y) = ((point.x - 0.5) * box.width, (point.y - 0.5) * box.height)
        let (sine, cosine) = (sin(angle * .pi / 180), cos(angle * .pi / 180))
        let turned = CGPoint(x: x * cosine - y * sine, y: x * sine + y * cosine)
        let depth = 1 + (horizontal * turned.x + vertical * turned.y) * Self.strength / side
        return CGPoint(x: turned.x / depth / box.width + 0.5, y: turned.y / depth / box.height + 0.5)
    }

    func toOriginal(_ point: CGPoint, of size: CGSize) -> CGPoint {
        let box = box(size), side = max(box.width, box.height) / 2
        let (x, y) = ((point.x - 0.5) * box.width, (point.y - 0.5) * box.height)
        let depth = 1 / (1 - (horizontal * x + vertical * y) * Self.strength / side)
        let (sine, cosine) = (sin(angle * .pi / 180), cos(angle * .pi / 180))
        let (across, down) = (x * depth, y * depth)
        var result = CGPoint(x: (across * cosine + down * sine) / box.width + 0.5, y: (down * cosine - across * sine) / box.height + 0.5)
        for _ in 0..<turns { result = CGPoint(x: result.y, y: 1 - result.x) }
        return isFlipped ? CGPoint(x: 1 - result.x, y: result.y) : result
    }

    private static let strength = 0.35

    // MARK: Crop

    /// Whether the picture fills this part of the box, without an empty corner.
    func isFilled(_ rect: CGRect, of size: CGSize) -> Bool {
        let slack = 1e-6
        guard rect.minX >= -slack, rect.minY >= -slack, rect.maxX <= 1 + slack, rect.maxY <= 1 + slack else { return false }
        return rect.corners.allSatisfy { corner in
            let point = toOriginal(corner, of: size)
            return point.x >= -slack && point.y >= -slack && point.x <= 1 + slack && point.y <= 1 + slack
        }
    }

    /// The chosen part, as large as it can be after straightening.
    func cut(of size: CGSize) -> CGRect { fit(crop, of: size) }

    private func fit(_ rect: CGRect, of size: CGSize) -> CGRect {
        if isFilled(rect, of: size) { return rect }
        var best = (score: 0.0, rect: CGRect(x: 0.45, y: 0.45, width: 0.1, height: 0.1))
        for step in 0...10 {
            let move = Double(step) / 10
            let center = CGPoint(x: rect.midX + (0.5 - rect.midX) * move, y: rect.midY + (0.5 - rect.midY) * move)
            var (small, large) = (0.0, 1.0)
            for _ in 0..<18 {
                let middle = (small + large) / 2
                if isFilled(rect.scaled(middle, around: center), of: size) { small = middle } else { large = middle }
            }
            // Rather a bit smaller than somewhere else.
            let score = small * (1 - move * 0.1)
            if score > best.score { best = (score, rect.scaled(small, around: center)) }
        }
        return best.rect
    }

    /// Width by height in the units of the box, for the chosen shape.
    func ratio(of size: CGSize) -> Double? {
        let box = box(size)
        let wanted: Double
        switch aspect {
        case .free: return nil
        case .original: wanted = box.width / box.height
        default:
            guard let ratio = aspect.ratio else { return nil }
            wanted = isPortrait ? 1 / ratio : ratio
        }
        return wanted * box.height / box.width
    }

    mutating func choose(_ aspect: Aspect, isPortrait: Bool, of size: CGSize) {
        self.aspect = aspect
        self.isPortrait = isPortrait
        guard let ratio = ratio(of: size) else { return }
        let now = cut(of: size)
        let (width, height) = ratio >= 1 ? (1, 1 / ratio) : (ratio, 1)
        let x = min(1 - width / 2, max(width / 2, now.midX)), y = min(1 - height / 2, max(height / 2, now.midY))
        crop = fit(CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height), of: size)
    }

    struct Edges: OptionSet, Sendable {
        let rawValue: Int
        static let left = Edges(rawValue: 1), right = Edges(rawValue: 2), top = Edges(rawValue: 4), bottom = Edges(rawValue: 8)
    }

    /// Pulls at some edges of `start`, or moves everything when no edge is given.
    mutating func pull(_ edges: Edges, from start: CGRect, by way: CGSize, of size: CGSize) {
        let smallest = Self.smallest
        var (left, right, top, bottom) = (start.minX, start.maxX, start.minY, start.maxY)
        if edges.isEmpty {
            let x = min(1 - right, max(-left, way.width)), y = min(1 - bottom, max(-top, way.height))
            crop = limit(from: start, to: start.offsetBy(dx: x, dy: y), of: size)
            return
        }
        if edges.contains(.left) { left = min(right - smallest, max(0, left + way.width)) }
        if edges.contains(.right) { right = max(left + smallest, min(1, right + way.width)) }
        if edges.contains(.top) { top = min(bottom - smallest, max(0, top + way.height)) }
        if edges.contains(.bottom) { bottom = max(top + smallest, min(1, bottom + way.height)) }
        var target = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        if let ratio = ratio(of: size) {
            // The side that is pulled decides, the opposite corner or the middle of the other edge stays.
            let isSideways = !edges.isDisjoint(with: [.left, .right])
            var width = isSideways ? target.width : target.height * ratio
            let isUpright = !edges.isDisjoint(with: [.top, .bottom])
            if isSideways, isUpright { width = max(target.width, target.height * ratio) }
            let roomAcross = edges.contains(.left) ? start.maxX : edges.contains(.right) ? 1 - start.minX : 2 * min(start.midX, 1 - start.midX)
            let roomDown = edges.contains(.top) ? start.maxY : edges.contains(.bottom) ? 1 - start.minY : 2 * min(start.midY, 1 - start.midY)
            width = min(width, roomAcross, roomDown * ratio)
            let height = width / ratio
            let x = edges.contains(.left) ? start.maxX - width : edges.contains(.right) ? start.minX : start.midX - width / 2
            let y = edges.contains(.top) ? start.maxY - height : edges.contains(.bottom) ? start.minY : start.midY - height / 2
            target = CGRect(x: x, y: y, width: width, height: height)
        }
        crop = limit(from: start, to: target, of: size)
    }

    /// As far towards `target` as the picture reaches.
    private func limit(from start: CGRect, to target: CGRect, of size: CGSize) -> CGRect {
        if isFilled(target, of: size) { return target }
        guard isFilled(start, of: size) else { return fit(target, of: size) }
        var (near, far) = (0.0, 1.0)
        for _ in 0..<18 {
            let middle = (near + far) / 2
            if isFilled(start.blended(with: target, middle), of: size) { near = middle } else { far = middle }
        }
        return start.blended(with: target, near)
    }

    // MARK: Turning everything

    /// A quarter to the right. What is already cut and straightened turns along.
    mutating func turn() {
        turns = (turns + 1) % 4
        (horizontal, vertical) = (-vertical, horizontal)
        crop = CGRect(x: 1 - crop.maxY, y: crop.minX, width: crop.height, height: crop.width)
        isPortrait.toggle()
    }

    mutating func flip() {
        turns = (4 - turns) % 4
        isFlipped.toggle()
        angle = -angle
        horizontal = -horizontal
        crop.origin.x = 1 - crop.maxX
    }
}

nonisolated extension CGRect {
    /// From the top left clockwise.
    var corners: [CGPoint] { [CGPoint(x: minX, y: minY), CGPoint(x: maxX, y: minY), CGPoint(x: maxX, y: maxY), CGPoint(x: minX, y: maxY)] }

    func scaled(_ scale: Double, around center: CGPoint) -> CGRect {
        CGRect(x: center.x - width * scale / 2, y: center.y - height * scale / 2, width: width * scale, height: height * scale)
    }

    func blended(with other: CGRect, _ part: Double) -> CGRect {
        CGRect(x: minX + (other.minX - minX) * part, y: minY + (other.minY - minY) * part, width: width + (other.width - width) * part, height: height + (other.height - height) * part)
    }

    init(around points: [CGPoint]) {
        let (x, y) = (points.map(\.x), points.map(\.y))
        let (left, top) = (x.min() ?? 0, y.min() ?? 0)
        self.init(x: left, y: top, width: (x.max() ?? 0) - left, height: (y.max() ?? 0) - top)
    }
}
