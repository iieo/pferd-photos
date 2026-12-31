import CoreGraphics

/// The part of the map that can be seen, and how far it may move without losing everybody.
nonisolated struct PeopleMapWindow {
    struct Face {
        let center: CGPoint
        let radius: CGFloat
    }

    /// Free of the bar above and the edge of the screen below, measured from the corner of the view.
    let area: CGRect
    /// Around a face, below it also for the name.
    static let margin = 8.0
    static let name = 22.0

    var middle: CGPoint { CGPoint(x: area.midX, y: area.midY) }

    /// The nearest place to `offset` where at least one whole face with its name can be seen.
    func keepingSomebody(_ offset: CGPoint, _ faces: [Face]) -> CGPoint {
        var best: (place: CGPoint, distance: CGFloat)?
        for face in faces {
            let (center, reach) = (face.center, face.radius + Self.margin)
            let place = CGPoint(
                x: Self.limit(offset.x, from: center.x + reach - area.maxX, to: center.x - reach - area.minX),
                y: Self.limit(offset.y, from: center.y + reach + Self.name - area.maxY, to: center.y - reach - area.minY))
            let distance = hypot(place.x - offset.x, place.y - offset.y)
            if distance < best?.distance ?? .infinity { best = (place, distance) }
        }
        return best?.place ?? offset
    }

    /// Whoever stands closest to the middle, as an index into `faces`.
    func nearest(_ offset: CGPoint, _ faces: [Face]) -> Int? {
        faces.indices.min {
            hypot(faces[$0].center.x - offset.x - middle.x, faces[$0].center.y - offset.y - middle.y) < hypot(faces[$1].center.x - offset.x - middle.x, faces[$1].center.y - offset.y - middle.y)
        }
    }

    /// The middle of both where a face is larger than the room for it.
    private static func limit(_ value: CGFloat, from low: CGFloat, to high: CGFloat) -> CGFloat {
        low > high ? (low + high) / 2 : min(high, max(low, value))
    }
}
