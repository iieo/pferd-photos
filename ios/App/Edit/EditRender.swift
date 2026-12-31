import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers

/// Applies a recipe with Core Image on the graphics chip. The same steps for the small preview and for the full size.
nonisolated enum EditRender {
    enum Failure: Error { case unreadable, notWritten }

    /// Results are never reused, and a large photo must not fill the memory with steps in between.
    static let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) as Any])

    /// What of the recipe is shown.
    struct Parts: Sendable {
        var hasLook = true
        var isCut = true
        var hasLines = true
        var hasWords = true
        static let all = Parts()
    }

    static func apply(_ recipe: EditRecipe, to source: CIImage, parts: Parts = .all) -> CIImage {
        var image = source
        if parts.hasLook {
            // First, so that nothing of it bleeds into its surroundings, and once more at the end.
            image = EditCover.apply(recipe.covers, to: image, in: context)
            image = recipe.look.apply(to: image)
            image = EditCover.apply(recipe.covers, to: image, isLast: true, in: context)
        }
        image = place(image, recipe.frame, isCut: parts.isCut)
        if parts.hasLook { image = recipe.look.vignetted(image) }
        return marked(image, recipe, source.extent.size, parts)
    }

    // MARK: Geometry

    /// Turned, straightened and cut, with its lower left corner at zero.
    static func place(_ image: CIImage, _ frame: EditFrame, isCut: Bool = true) -> CIImage {
        guard !frame.isEmpty else { return image }
        let size = image.extent.size
        let box = frame.box(size)
        let corners = EditFrame.whole.corners.map { corner in
            let point = frame.toBox(corner, of: size)
            return CGPoint(x: point.x * box.width, y: (1 - point.y) * box.height)
        }
        var placed: CIImage
        if frame.isWarped {
            let filter = CIFilter.perspectiveTransform()
            filter.inputImage = image
            (filter.topLeft, filter.topRight, filter.bottomRight, filter.bottomLeft) = (corners[0], corners[1], corners[2], corners[3])
            placed = filter.outputImage ?? image
        } else {
            let (left, right, low) = (corners[0], corners[1], corners[3])
            let across = CGPoint(x: (right.x - left.x) / size.width, y: (right.y - left.y) / size.width)
            let up = CGPoint(x: (left.x - low.x) / size.height, y: (left.y - low.y) / size.height)
            let transform = CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY)
                .concatenating(CGAffineTransform(a: across.x, b: across.y, c: up.x, d: up.y, tx: low.x, ty: low.y))
            placed = isCut ? image.clampedToExtent().transformed(by: transform) : image.transformed(by: transform)
        }
        let part = pixels(isCut ? frame.cut(of: size) : EditFrame.whole, of: box, isWarped: isCut && frame.isWarped)
        return placed.cropped(to: part).transformed(by: CGAffineTransform(translationX: -part.minX, y: -part.minY))
    }

    /// The size the finished picture has.
    static func result(_ frame: EditFrame, of size: CGSize) -> CGSize { pixels(frame.cut(of: size), of: frame.box(size), isWarped: frame.isWarped).size }

    private static func pixels(_ part: CGRect, of box: CGSize, isWarped: Bool) -> CGRect {
        // The soft edge of the warped picture stays outside.
        let margin = isWarped ? 1.0 : 0
        let left = (part.minX * box.width + margin).rounded(), right = (part.maxX * box.width - margin).rounded()
        let low = ((1 - part.maxY) * box.height + margin).rounded(), high = ((1 - part.minY) * box.height - margin).rounded()
        return CGRect(x: left, y: low, width: max(1, right - left), height: max(1, high - low))
    }

    // MARK: Lines and words

    private static let largestLines = 4096.0

    static func marked(_ image: CIImage, _ recipe: EditRecipe, _ size: CGSize, _ parts: Parts) -> CIImage {
        guard parts.hasLines || parts.hasWords, !recipe.markup.isEmpty else { return image }
        var markup = recipe.markup
        if !parts.hasWords { markup.texts = [] }
        let area = EditMarkup.area(recipe.frame, of: size)
        let cut = parts.isCut ? recipe.frame.cut(of: size) : EditFrame.whole
        let part = CGRect(x: cut.minX * area.width, y: cut.minY * area.height, width: cut.width * area.width, height: cut.height * area.height)
        let target = image.extent.size
        let scale = min(1, largestLines / max(target.width, target.height))
        guard let lines = markup.image(of: part, pixels: CGSize(width: (target.width * scale).rounded(), height: (target.height * scale).rounded()), hasLines: parts.hasLines) else { return image }
        let layer = CIImage(cgImage: lines)
        return layer.transformed(by: CGAffineTransform(scaleX: target.width / layer.extent.width, y: target.height / layer.extent.height))
            .composited(over: image).cropped(to: image.extent)
    }
}

// MARK: Files

/// A photo on the disk, upright and with its lower left corner at zero.
nonisolated struct EditPicture: Sendable {
    let url: URL
    let image: CIImage
    /// Brighter than white, where the file has that.
    let bright: CIImage?
    let space: CGColorSpace
    /// Only texts and numbers, never changed.
    nonisolated(unsafe) let properties: [String: Any]

    init(_ url: URL) throws {
        guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .toneMapHDRtoSDR: true]), !image.extent.isInfinite, !image.extent.isEmpty else { throw EditRender.Failure.unreadable }
        self.url = url
        self.image = image.atZero
        let bright = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .expandToHDR: true])
        self.bright = bright.flatMap { $0.contentHeadroom > 1.01 && $0.extent.size == image.extent.size ? $0.atZero : nil }
        let own = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput && !CGColorSpaceUsesExtendedRange($0) && !CGColorSpaceUsesITUR_2100TF($0) ? $0 : nil }
        space = own ?? CGColorSpace(name: self.bright == nil ? CGColorSpace.sRGB : CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        properties = Self.kept(image.properties)
    }

    /// Another picture of the same moment, with the facts of this photo.
    init(_ image: CIImage, like other: EditPicture) {
        (url, self.image, bright, space, properties) = (other.url, image.atZero, nil, image.colorSpace.flatMap { $0.model == .rgb && !CGColorSpaceUsesITUR_2100TF($0) && !CGColorSpaceUsesExtendedRange($0) ? $0 : nil } ?? other.space, other.properties)
    }

    var size: CGSize { image.extent.size }

    /// How the photo was taken stays with it. What describes the old pixels or belongs to one maker does not.
    private static func kept(_ all: [String: Any]) -> [String: Any] {
        var kept: [String: Any] = [:]
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] {
            guard var part = all[key as String] as? [String: Any] else { continue }
            for old in [kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension, kCGImagePropertyExifSubjectArea, kCGImagePropertyExifMakerNote, kCGImagePropertyTIFFOrientation] { part[old as String] = nil }
            kept[key as String] = part
        }
        for key in [kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] { if let value = all[key as String] as? Double { kept[key as String] = value } }
        kept[kCGImagePropertyOrientation as String] = 1
        return kept
    }

    /// Writes the finished photo in full size. Nothing but the recipe, applied to the pixels, gets into the file: no small picture,
    /// no depth and no film of the original.
    @concurrent
    func write(_ recipe: EditRecipe, to url: URL, as type: UTType, extra: [String: any Sendable] = [:]) async throws {
        let result = EditRender.apply(recipe, to: image).settingProperties(properties.merging(extra as [String: Any]) { $1 })
        var options: [CIImageRepresentationOption: Any] = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92]
        if let bright = brightResult(recipe) { options[.hdrImage] = bright }
        try? FileManager.default.removeItem(at: url)
        if type.conforms(to: .heic) || type.conforms(to: .heif) {
            try EditRender.context.writeHEIFRepresentation(of: result, to: url, format: .RGBA8, colorSpace: space, options: options)
        } else {
            try EditRender.context.writeJPEGRepresentation(of: result, to: url, colorSpace: space, options: options)
        }
        try Task.checkCancellation()
        guard let written = CGImageSourceCreateWithURL(url as CFURL, nil), let facts = CGImageSourceCopyPropertiesAtIndex(written, CGImageSourceGetPrimaryImageIndex(written), nil) as? [CFString: Any],
              facts[kCGImagePropertyPixelWidth] as? Int == Int(result.extent.width), facts[kCGImagePropertyPixelHeight] as? Int == Int(result.extent.height) else { throw EditRender.Failure.notWritten }
    }

    // MARK: Brighter than white

    private static let gainPixels = 1536.0

    /// Light and color only work up to white. How much brighter each spot was is measured before and put on top again.
    private func brightResult(_ recipe: EditRecipe) -> CIImage? {
        guard let bright, let gain = gain(EditCover.apply(recipe.covers, to: image, in: EditRender.context), EditCover.apply(recipe.covers, to: bright, in: EditRender.context), limit: bright.contentHeadroom) else { return nil }
        var parts = EditRender.Parts.all
        (parts.hasLines, parts.hasWords) = (false, false)
        let filter = CIFilter.multiplyCompositing()
        filter.inputImage = EditRender.place(gain, recipe.frame)
        filter.backgroundImage = EditRender.apply(recipe, to: image, parts: parts)
        return filter.outputImage.map { EditRender.marked($0, recipe, size, .all) }
    }

    private func gain(_ plain: CIImage, _ bright: CIImage, limit: Float) -> CIImage? {
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { return nil }
        let scale = min(1, Self.gainPixels / max(size.width, size.height))
        let (width, height) = (max(1, Int(size.width * scale)), max(1, Int(size.height * scale)))
        func pixels(_ image: CIImage) -> [SIMD4<Float>] {
            var pixels = [SIMD4<Float>](repeating: .zero, count: width * height)
            let small = image.transformed(by: CGAffineTransform(scaleX: Double(width) / size.width, y: Double(height) / size.height), highQualityDownsample: true)
            pixels.withUnsafeMutableBytes { buffer in
                guard let start = buffer.baseAddress else { return }
                EditRender.context.render(small, toBitmap: start, rowBytes: width * 16, bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAf, colorSpace: space)
            }
            return pixels
        }
        var values = pixels(plain)
        let other = pixels(bright)
        let weights = SIMD4<Float>(0.2126, 0.7152, 0.0722, 0)
        let floor: Float = 1 / 64
        values.withUnsafeMutableBufferPointer { values in
            other.withUnsafeBufferPointer { other in
                for index in values.indices {
                    let ratio = ((other[index] * weights).sum() + floor) / ((values[index] * weights).sum() + floor)
                    let gain = min(max(1, limit), max(0.25, ratio))
                    values[index] = SIMD4(gain, gain, gain, 1)
                }
            }
        }
        let data = values.withUnsafeBytes { Data($0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: space)
            .samplingLinear()
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: size.width / Double(width), y: size.height / Double(height)))
            .cropped(to: CGRect(origin: .zero, size: size))
    }
}

nonisolated extension CIImage {
    var atZero: CIImage { extent.origin == .zero ? self : transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)) }
}
