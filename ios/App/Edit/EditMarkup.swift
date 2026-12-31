import CoreImage
import PencilKit
import Synchronization
import UIKit

/// Drawn lines and words. They lie on the box of `EditFrame`, whose longer side is `side` long, with the origin at the top left.
nonisolated struct EditMarkup: Codable, Equatable, Sendable {
    static let side = 1000.0

    struct Words: Codable, Equatable, Sendable, Identifiable {
        var id = UUID()
        var text: String
        var center: CGPoint
        var size = 60.0
        /// Degrees, clockwise.
        var angle = 0.0
        var isLight = true
        /// A plain area behind the words, black for light words and white for dark ones.
        var hasPlate = true
        /// Without it white or black, which is all that older versions knew.
        var color: EditColor?

        var shownColor: EditColor { color ?? (isLight ? .white : .black) }

        mutating func paint(_ new: EditColor) {
            isLight = new.isLight
            color = new == .white || new == .black ? nil : new
        }
    }

    /// A `PKDrawing`.
    var drawing: Data?
    var texts: [Words] = []

    var isEmpty: Bool { self == EditMarkup() }

    static func area(_ frame: EditFrame, of size: CGSize) -> CGSize {
        let box = frame.box(size)
        let scale = side / max(box.width, box.height)
        return CGSize(width: box.width * scale, height: box.height * scale)
    }

    // MARK: Follows the picture

    /// `before` is the area before the turn.
    mutating func turn(_ before: CGSize) {
        move(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: before.height, ty: 0))
        for index in texts.indices { texts[index].angle += 90 }
    }

    mutating func flip(_ area: CGSize) {
        move(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: area.width, ty: 0))
        for index in texts.indices { texts[index].angle = -texts[index].angle }
    }

    mutating func straighten(by degrees: Double, _ area: CGSize) {
        guard degrees != 0, !isEmpty else { return }
        move(CGAffineTransform(translationX: -area.width / 2, y: -area.height / 2)
            .concatenating(CGAffineTransform(rotationAngle: degrees * .pi / 180))
            .concatenating(CGAffineTransform(translationX: area.width / 2, y: area.height / 2)))
        for index in texts.indices { texts[index].angle += degrees }
    }

    private mutating func move(_ transform: CGAffineTransform) {
        if let drawing, let lines = try? PKDrawing(data: drawing) { self.drawing = lines.transformed(using: transform).dataRepresentation() }
        for index in texts.indices { texts[index].center = texts[index].center.applying(transform) }
    }

    // MARK: Picture

    private static let tile = 2048.0

    /// Only what lies in `part`, on nothing. In tiles, because one picture for the lines of a 48 megapixel photo would be too large for PencilKit.
    func layer(of part: CGRect, pixels: CGSize) -> CIImage? {
        let lines = drawing.flatMap { try? PKDrawing(data: $0) }.flatMap { $0.strokes.isEmpty ? nil : $0 }
        guard lines != nil || !texts.isEmpty, part.width > 0, pixels.width >= 1, pixels.height >= 1 else { return nil }
        let scale = pixels.width / part.width
        let used = texts.reduce(lines?.bounds ?? .null) { $0.union($1.reach) }
            .applying(CGAffineTransform(translationX: -part.minX, y: -part.minY).concatenating(CGAffineTransform(scaleX: scale, y: scale)))
            .insetBy(dx: -2, dy: -2).intersection(CGRect(origin: .zero, size: pixels)).integral
        guard !used.isEmpty else { return nil }
        var layer = CIImage.empty()
        for y in stride(from: used.minY, to: used.maxY, by: Self.tile) {
            for x in stride(from: used.minX, to: used.maxX, by: Self.tile) {
                let tile = CGRect(x: x, y: y, width: min(Self.tile, used.maxX - x), height: min(Self.tile, used.maxY - y))
                let area = CGRect(x: part.minX + x / scale, y: part.minY + y / scale, width: tile.width / scale, height: tile.height / scale)
                guard let image = autoreleasepool(invoking: { image(lines, area, scale, tile.size) }) else { continue }
                layer = CIImage(cgImage: image).transformed(by: CGAffineTransform(translationX: tile.minX, y: pixels.height - tile.maxY)).composited(over: layer)
            }
        }
        return layer
    }

    private func image(_ lines: PKDrawing?, _ part: CGRect, _ scale: Double, _ pixels: CGSize) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        format.preferredRange = .standard
        var result: UIImage?
        // PencilKit swaps black and white in the dark appearance.
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            let ink = lines?.image(from: part, scale: scale)
            result = UIGraphicsImageRenderer(size: pixels, format: format).image { canvas in
                ink?.draw(in: CGRect(origin: .zero, size: pixels))
                let canvas = canvas.cgContext
                canvas.scaleBy(x: scale, y: scale)
                canvas.translateBy(x: -part.minX, y: -part.minY)
                for words in texts { words.draw(in: canvas) }
            }
        }
        return result?.cgImage
    }
}

nonisolated extension EditMarkup.Words {
    private var letters: NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let font = UIFont(name: BrandFont.name(.semibold), size: size) ?? .systemFont(ofSize: size, weight: .semibold)
        return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: shownColor.ui, .paragraphStyle: style])
    }

    private var margin: CGFloat { hasPlate ? size * 0.3 : size * 0.1 }

    private var inner: CGSize {
        let area = letters.boundingRect(with: CGSize(width: EditMarkup.side * 0.9, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        return CGSize(width: area.width.rounded(.up), height: area.height.rounded(.up))
    }

    /// With the plate, before it is turned.
    var bounds: CGSize { CGSize(width: inner.width + margin * 2, height: inner.height + margin) }

    /// Also next to small words, up to `reach` from their middle.
    func isHit(at place: CGPoint, reach: Double) -> Bool {
        let point = CGPoint(x: place.x - center.x, y: place.y - center.y).applying(CGAffineTransform(rotationAngle: -angle * .pi / 180))
        return abs(point.x) <= max(reach, bounds.width / 2) && abs(point.y) <= max(reach, bounds.height / 2)
    }

    /// Everything they can cover, however they are turned.
    fileprivate var reach: CGRect {
        let radius = hypot(bounds.width, bounds.height) / 2
        return CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }

    func draw(in canvas: CGContext) {
        let (inner, bounds) = (inner, bounds)
        canvas.saveGState()
        canvas.translateBy(x: center.x, y: center.y)
        canvas.rotate(by: angle * .pi / 180)
        if hasPlate {
            canvas.setFillColor(isLight ? UIColor.black.cgColor : UIColor.white.cgColor)
            canvas.addPath(CGPath(roundedRect: CGRect(x: -bounds.width / 2, y: -bounds.height / 2, width: bounds.width, height: bounds.height), cornerWidth: min(size * 0.25, bounds.height / 2), cornerHeight: min(size * 0.25, bounds.height / 2), transform: nil))
            canvas.fillPath()
        }
        UIGraphicsPushContext(canvas)
        letters.draw(with: CGRect(x: -inner.width / 2, y: -inner.height / 2, width: inner.width, height: inner.height), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        UIGraphicsPopContext()
        canvas.restoreGState()
    }
}

/// The last lines and words that were painted. They stay the same while a slider moves, and for all pictures of a film.
nonisolated final class EditInk: Sendable {
    private struct Painted {
        let markup: EditMarkup
        let part: CGRect
        let pixels: CGSize
        let layer: CIImage?
    }

    private let last = Mutex<Painted?>(nil)

    func layer(_ markup: EditMarkup, of part: CGRect, pixels: CGSize) -> CIImage? {
        if let known = last.withLock({ $0 }), known.pixels == pixels, known.part == part, known.markup == markup { return known.layer }
        let new = Painted(markup: markup, part: part, pixels: pixels, layer: markup.layer(of: part, pixels: pixels))
        last.withLock { $0 = new }
        return new.layer
    }
}
