import CoreImage
import CoreImage.CIFilterBuiltins

/// Hides a part of the picture for good. The pixels under it do not get into the finished version, nor into anything stored with it.
nonisolated struct EditCover: Codable, Equatable, Sendable, Identifiable {
    enum Style: String, Codable, Sendable { case solid, mosaic }

    var id = UUID()
    /// In the original, so it stays on what it covers when the photo is cut or turned afterwards.
    var corners: [CGPoint]
    var style = Style.solid

    /// Squares along the longer side. So few that neither letters nor a face can be guessed.
    static let blocks = 6

    /// `isLast` paints the solid areas again after light and color, which would turn black into grey.
    static func apply(_ covers: [EditCover], to image: CIImage, isLast: Bool = false, in context: CIContext) -> CIImage {
        covers.reduce(image) { image, cover in
            let points = cover.points(in: image.extent)
            switch cover.style {
            case .solid: return area(points, .black).cropped(to: image.extent).composited(over: image)
            case .mosaic: return isLast ? image : mosaic(points, in: image, context)
            }
        }
    }

    /// In Core Image coordinates, a little larger, so that no soft edge lets something through.
    private func points(in area: CGRect) -> [CGPoint] {
        let points = corners.map { CGPoint(x: area.minX + $0.x * area.width, y: area.maxY - $0.y * area.height) }
        let middle = CGPoint(x: points.map(\.x).reduce(0, +) / 4, y: points.map(\.y).reduce(0, +) / 4)
        let margin = 2.0
        return points.map { point in
            let way = hypot(point.x - middle.x, point.y - middle.y)
            let scale = way > 0 ? (way + margin * 2.squareRoot()) / way : 1
            return CGPoint(x: middle.x + (point.x - middle.x) * scale, y: middle.y + (point.y - middle.y) * scale)
        }
    }

    private static func area(_ points: [CGPoint], _ color: CIColor) -> CIImage {
        let filter = CIFilter.perspectiveTransform()
        filter.inputImage = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        (filter.topLeft, filter.topRight, filter.bottomRight, filter.bottomLeft) = (points[0], points[1], points[2], points[3])
        return filter.outputImage ?? CIImage(color: color).cropped(to: CGRect(around: points))
    }

    private static func mosaic(_ points: [CGPoint], in image: CIImage, _ context: CIContext) -> CIImage {
        let box = CGRect(around: points).intersection(image.extent).integral
        // Without its real colors a part stays black, never readable.
        guard box.width >= 1, box.height >= 1, let tiles = tiles(box, of: image, context) else { return area(points, .black).cropped(to: image.extent).composited(over: image) }
        let filter = CIFilter.blendWithMask()
        filter.inputImage = tiles
        filter.backgroundImage = image
        filter.maskImage = area(points, .white).cropped(to: image.extent)
        return filter.outputImage?.cropped(to: image.extent) ?? image
    }

    /// One average color per square, calculated right away.
    private static func tiles(_ box: CGRect, of image: CIImage, _ context: CIContext) -> CIImage? {
        let block = max(box.width, box.height) / Double(blocks)
        let (columns, rows) = (max(1, Int((box.width / block).rounded(.up))), max(1, Int((box.height / block).rounded(.up))))
        let fine = 16
        let scale = Double(fine) / block
        let small = image.cropped(to: box).clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -box.minX, y: -box.minY).concatenating(CGAffineTransform(scaleX: scale, y: scale)))
        let (width, height) = (columns * fine, rows * fine)
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { return nil }
        var pixels = [SIMD4<Float>](repeating: SIMD4(0, 0, 0, 1), count: width * height)
        pixels.withUnsafeMutableBytes { buffer in
            guard let start = buffer.baseAddress else { return }
            context.render(small, toBitmap: start, rowBytes: width * 16, bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAf, colorSpace: space)
        }
        var averages: [SIMD4<Float>] = []
        for row in 0..<rows {
            for column in 0..<columns {
                var sum = SIMD4<Float>.zero
                for y in 0..<fine { for x in 0..<fine { sum += pixels[(row * fine + y) * width + column * fine + x] } }
                sum /= Float(fine * fine)
                sum.w = 1
                averages.append(sum)
            }
        }
        let data = averages.withUnsafeBytes { Data($0) }
        return CIImage(bitmapData: data, bytesPerRow: columns * 16, size: CGSize(width: columns, height: rows), format: .RGBAf, colorSpace: space)
            .samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: block, y: block).concatenating(CGAffineTransform(translationX: box.minX, y: box.minY)))
            .cropped(to: box)
    }
}
