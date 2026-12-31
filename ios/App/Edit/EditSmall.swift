import AVFoundation
import CoreImage
import ImageIO
import Vision

/// The open photo in the size of the screen, and what is found in it. Works away from the main thread.
actor EditSmall {
    private static let pixels = 2048
    private static let pixelsWhileMoving = 900.0

    let fullSize: CGSize
    private let large: CIImage
    private let small: CIImage
    private let ink = EditInk()

    init(_ source: EditSource, at moment: Double?) async throws {
        let picture: CGImage
        if let film = source.film, let moment {
            picture = try await EditVideo.picture(of: AVURLAsset(url: film), at: moment)
            fullSize = CGSize(width: picture.width, height: picture.height)
        } else {
            guard let file = CGImageSourceCreateWithURL(source.url as CFURL, nil) else { throw EditRender.Failure.unreadable }
            let index = CGImageSourceGetPrimaryImageIndex(file)
            guard let facts = CGImageSourceCopyPropertiesAtIndex(file, index, nil) as? [CFString: Any],
                  let width = facts[kCGImagePropertyPixelWidth] as? Int, let height = facts[kCGImagePropertyPixelHeight] as? Int,
                  let scaled = CGImageSourceCreateThumbnailAtIndex(file, index, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: Self.pixels, kCGImageSourceShouldCacheImmediately: true,
                  ] as CFDictionary) else { throw EditRender.Failure.unreadable }
            let isTurned = (5...8).contains(facts[kCGImagePropertyOrientation] as? Int ?? 1)
            fullSize = isTurned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
            picture = scaled
        }
        large = CIImage(cgImage: picture)
        let scale = min(1, Self.pixelsWhileMoving / max(large.extent.width, large.extent.height))
        let reduced = large.transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
        let area = CGRect(x: 0, y: 0, width: max(1, (large.extent.width * scale).rounded(.down)), height: max(1, (large.extent.height * scale).rounded(.down)))
        small = EditRender.context.createCGImage(reduced, from: area, format: .RGBA8, colorSpace: picture.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }).map { CIImage(cgImage: $0) } ?? large
    }

    func render(_ recipe: EditRecipe, _ parts: EditRender.Parts, isSmall: Bool) -> CGImage? {
        let image = EditRender.apply(recipe, to: isSmall ? small : large, parts: parts, ink: ink)
        return EditRender.context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
    }

    func automatic() -> [EditControl: Double] { EditAuto.values(for: EditAuto.measure(small, in: EditRender.context)) }

    /// How far the photo has to be turned to stand straight. Only when it is worth it and still looks like a mistake.
    func horizon() -> Double? {
        let request = VNDetectHorizonRequest()
        guard let picture, (try? VNImageRequestHandler(cgImage: picture).perform([request])) != nil, let found = request.results?.first, found.confidence > 0.5 else { return nil }
        let degrees = (found.angle * 180 / .pi * 10).rounded() / 10
        return (0.3...15).contains(abs(degrees)) ? degrees : nil
    }

    /// Unit rectangles with the origin at the top left, with some room for hair and chin.
    func faces() -> [CGRect] {
        let request = VNDetectFaceRectanglesRequest()
        guard let picture, (try? VNImageRequestHandler(cgImage: picture).perform([request])) != nil else { return [] }
        return (request.results ?? []).map { face in
            let box = face.boundingBox
            return CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height).insetBy(dx: -box.width * 0.12, dy: -box.height * 0.2).intersection(EditFrame.whole)
        }
    }

    private var picture: CGImage? { large.cgImage }
}
