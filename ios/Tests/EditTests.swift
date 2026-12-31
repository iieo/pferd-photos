import CoreImage
import Foundation
import ImageIO
import PencilKit
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import PhotosApp

@Suite struct EditGeometryTests {
    private let size = CGSize(width: 4000, height: 3000)

    private func warped() -> EditFrame {
        var frame = EditFrame()
        (frame.angle, frame.vertical, frame.horizontal) = (12, 0.6, -0.4)
        frame.crop = CGRect(x: 0.2, y: 0.3, width: 0.4, height: 0.35)
        return frame
    }

    private func isClose(_ one: CGPoint, _ other: CGPoint) -> Bool { hypot(one.x - other.x, one.y - other.y) < 1e-9 }

    @Test func pointsComeBack() {
        var frame = warped()
        for step in 0..<8 {
            for point in [CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.9, y: 0.7), CGPoint(x: 0.5, y: 0.5)] {
                #expect(isClose(frame.toOriginal(frame.toBox(point, of: size), of: size), point))
            }
            if step == 3 { frame.flip() } else { frame.turn() }
        }
    }

    /// A quarter turn has to turn what is on the screen, whatever was straightened before.
    @Test func turningTurnsWhatIsShown() {
        let frame = warped()
        var turned = frame, flipped = frame
        turned.turn()
        flipped.flip()
        for point in [CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.8, y: 0.6)] {
            let before = frame.toBox(point, of: size)
            #expect(isClose(turned.toBox(point, of: size), CGPoint(x: 1 - before.y, y: before.x)))
            #expect(isClose(flipped.toBox(point, of: size), CGPoint(x: 1 - before.x, y: before.y)))
        }
        for _ in 0..<3 { turned.turn() }
        flipped.flip()
        for other in [turned, flipped] {
            #expect(other.turns == 0 && !other.isFlipped && abs(other.angle - 12) < 1e-9 && abs(other.vertical - 0.6) < 1e-9 && abs(other.horizontal + 0.4) < 1e-9)
            #expect(isClose(other.crop.origin, frame.crop.origin))
        }
    }

    @Test func straighteningLeavesNoEmptyCorner() {
        for angle in stride(from: -45.0, through: 45, by: 7.5) {
            for tilt in [-1.0, 0, 1] {
                var frame = EditFrame()
                (frame.angle, frame.vertical, frame.horizontal) = (angle, tilt, -tilt)
                #expect(frame.isFilled(frame.cut(of: size), of: size))
                #expect(frame.cut(of: size).width > 0.1)
            }
        }
        var frame = EditFrame()
        frame.crop = CGRect(x: 0, y: 0, width: 0.3, height: 0.3)
        frame.angle = 20
        #expect(frame.cut(of: size) != frame.crop)
        frame.angle = 0
        #expect(frame.cut(of: size) == frame.crop)
    }

    @Test(arguments: EditFrame.Aspect.allCases, [true, false]) func shapes(aspect: EditFrame.Aspect, isPortrait: Bool) throws {
        var frame = EditFrame()
        frame.angle = 5
        frame.choose(aspect, isPortrait: isPortrait, of: size)
        let cut = frame.cut(of: size)
        #expect(frame.isFilled(cut, of: size))
        let shape = cut.width * size.width / (cut.height * size.height)
        let wanted: Double? = aspect == .original ? 4.0 / 3 : aspect.ratio.map { isPortrait ? 1 / $0 : $0 }
        if let wanted { #expect(abs(shape - wanted) < 0.001) }
        // Pulling any corner far out keeps shape and picture.
        guard let wanted else { return }
        for edges in [EditFrame.Edges.left, .top, [.right, .bottom], [.left, .top], []] {
            var pulled = frame
            pulled.pull(edges, from: cut, by: CGSize(width: -0.3, height: -0.2), of: size)
            #expect(pulled.isFilled(pulled.crop, of: size))
            #expect(abs(pulled.crop.width * size.width / (pulled.crop.height * size.height) - wanted) < 0.001)
        }
    }

    @Test func pullingStaysInside() {
        var frame = EditFrame()
        frame.pull([.left, .top], from: EditFrame.whole, by: CGSize(width: 0.25, height: 0.1), of: size)
        #expect(abs(frame.crop.minX - 0.25) < 1e-9 && abs(frame.crop.minY - 0.1) < 1e-9 && abs(frame.crop.maxX - 1) < 1e-9)
        frame.pull([.left], from: frame.crop, by: CGSize(width: 5, height: 0), of: size)
        #expect(abs(frame.crop.width - EditFrame.smallest) < 1e-9)
        frame.pull([], from: frame.crop, by: CGSize(width: 5, height: 5), of: size)
        #expect(frame.crop.maxX <= 1 + 1e-9 && frame.crop.maxY <= 1 + 1e-9)
    }
}

@Suite struct EditRecipeTests {
    @Test func comesBackTheSame() throws {
        var recipe = EditRecipe()
        recipe.look[.exposure] = 0.4
        recipe.look.auto = .init(strength: 0.7, values: [.contrast: 0.2])
        recipe.frame.angle = 3.5
        recipe.frame.turn()
        recipe.covers = [EditCover(corners: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2).corners, style: .mosaic)]
        recipe.markup.texts = [.init(text: "Straße ä", center: CGPoint(x: 100, y: 200))]
        (recipe.film.start, recipe.film.isMuted) = (1.5, true)
        let data = try recipe.encoded()
        #expect(EditRecipe.decode(identifier: EditRecipe.identifier, version: EditRecipe.version, data: data) == recipe)
        #expect(try recipe.encoded() == data)
        #expect(EditRecipe.decode(identifier: "com.apple.photo", version: EditRecipe.version, data: data) == nil)
        #expect(EditRecipe.decode(identifier: EditRecipe.identifier, version: "2", data: data) == nil)
        #expect(EditRecipe.decode(identifier: EditRecipe.identifier, version: EditRecipe.version, data: data.dropLast(4)) == nil)
    }

    @Test func comesBackFromTheBackup() throws {
        var recipe = EditRecipe()
        recipe.look[.shadows] = 0.25
        recipe.markup.drawing = Data([1, 2, 3])
        let text = try recipe.kept()
        #expect(EditRecipe.read(kept: text) == recipe)
        #expect(EditRecipe.read(kept: text.replacing(EditRecipe.identifier, with: "other")) == nil)
        #expect(EditRecipe.read(kept: "") == nil && EditRecipe.read(kept: "{}") == nil)
        // Every slider and many covers and words fit.
        for control in EditControl.allCases { recipe.look[control] = 0.123456789 }
        recipe.covers = (0..<20).map { _ in EditCover(corners: CGRect(x: 0.123456789, y: 0.2, width: 0.3, height: 0.3).corners) }
        recipe.markup.texts = (0..<10).map { .init(text: "Hallo \($0)", center: CGPoint(x: 1.0 / 3, y: 2.0 / 3)) }
        #expect(try recipe.kept().utf8.count < 16_384)
    }

    @Test func refusesNonsense() throws {
        var recipe = EditRecipe()
        recipe.covers = [EditCover(corners: [.zero])]
        #expect(EditRecipe.decode(identifier: EditRecipe.identifier, version: EditRecipe.version, data: try recipe.encoded()) == nil)
        recipe = EditRecipe()
        recipe.frame.crop = .zero
        #expect(EditRecipe.decode(identifier: EditRecipe.identifier, version: EditRecipe.version, data: try recipe.encoded()) == nil)
    }

    @Test func oneMovementIsOneStep() {
        var history = EditHistory(EditRecipe())
        for value in [0.1, 0.2, 0.3] {
            var new = history.now
            new.look[.contrast] = value
            history.change(to: new, isFinal: value == 0.3)
        }
        #expect(history.past.count == 1)
        history.undo()
        #expect(history.now.isEmpty && history.canRedo && !history.canUndo)
        history.redo()
        #expect(history.now.look[.contrast] == 0.3)
        history.change(to: history.now, isFinal: true)
        #expect(history.past.count == 1)
    }

    @Test func toneAlwaysRises() {
        let extremes: [EditControl] = [.blackPoint, .brightness, .shadows, .highlights, .contrast]
        for signs in 0..<(1 << extremes.count) {
            var look = EditLook()
            for (index, control) in extremes.enumerated() { look[control] = signs & (1 << index) == 0 ? -1 : 1 }
            var last = -1.0
            for step in 0...200 {
                let value = look.tone(Double(step) / 200)
                #expect(value >= last - 1e-9 && value >= 0 && value <= 1)
                last = value
            }
        }
        #expect(abs(EditLook().tone(0.37) - 0.37) < 1e-9)
    }

    @Test func automaticLightensOnlyWhatIsDark() {
        func picture(_ range: Range<Int>) -> EditAuto.Picture {
            EditAuto.Picture(brightness: (0..<256).map { range.contains($0) ? 1 / Double(range.count) : 0 }, color: 0.2)
        }
        #expect(EditAuto.values(for: picture(5..<90))[.exposure] ?? 0 > 0.1)
        #expect(EditAuto.values(for: picture(180..<256))[.exposure] ?? 0 <= 0)
        #expect(abs(EditAuto.values(for: picture(0..<256))[.exposure] ?? 0) < 0.1)
    }

    @Test func trimStaysInside() {
        #expect(EditVideo.range(EditFilm(), of: 10) == 0...10)
        #expect(EditVideo.range(EditFilm(start: 9.9, end: 3), of: 10) == 9.5...10)
        #expect(EditVideo.range(EditFilm(start: -4, end: 99), of: 10) == 0...10)
        #expect(EditVideo.range(EditFilm(start: 2), of: 0.2) == 0...0.2)
        var recipe = EditRecipe()
        recipe.film.start = 1
        recipe.frame.turn()
        #expect(!EditVideo.needsNewPictures(recipe))
        recipe.frame.crop = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        #expect(EditVideo.needsNewPictures(recipe))
    }
}

/// Renders real files and looks at the pixels that come out.
@Suite(.serialized) struct EditRenderTests {
    #if targetEnvironment(simulator)
    nonisolated static let readsBright = false
    #else
    nonisolated static let readsBright = true
    #endif

    private let folder = URL.temporaryDirectory.appending(path: "edit-tests-\(UUID())", directoryHint: .isDirectory)

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    /// Left top red, right top green, left bottom blue, right bottom white.
    private func quarters(_ width: Int = 400, _ height: Int = 300) -> CIImage {
        let (w, h) = (Double(width), Double(height))
        func part(_ color: CIColor, _ x: Double, _ y: Double) -> CIImage { CIImage(color: color).cropped(to: CGRect(x: x, y: y, width: w / 2, height: h / 2)) }
        return part(.red, 0, h / 2).composited(over: part(.green, w / 2, h / 2)).composited(over: part(.blue, 0, 0)).composited(over: part(.white, w / 2, 0))
    }

    /// From the top left, 0 to 1.
    private func color(_ image: CIImage, _ x: Double, _ y: Double) -> SIMD3<Int> {
        var bytes = [UInt8](repeating: 0, count: 4)
        let point = CGRect(x: (image.extent.width * x).rounded(.down), y: (image.extent.height * (1 - y)).rounded(.down), width: 1, height: 1)
        EditRender.context.render(image, toBitmap: &bytes, rowBytes: 4, bounds: point, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return SIMD3(Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
    }

    private func isNear(_ one: SIMD3<Int>, _ other: SIMD3<Int>, _ slack: Int = 12) -> Bool { (0..<3).allSatisfy { abs(one[$0] - other[$0]) <= slack } }

    private let red = SIMD3(255, 0, 0), green = SIMD3(0, 255, 0), blue = SIMD3(0, 0, 255), white = SIMD3(255, 255, 255)

    @Test func turnsAndMirrorsPixels() {
        var recipe = EditRecipe()
        recipe.frame.turn()
        var image = EditRender.apply(recipe, to: quarters())
        #expect(image.extent == CGRect(x: 0, y: 0, width: 300, height: 400))
        #expect(isNear(color(image, 0.1, 0.1), blue) && isNear(color(image, 0.9, 0.1), red) && isNear(color(image, 0.9, 0.9), green))
        recipe = EditRecipe()
        recipe.frame.flip()
        image = EditRender.apply(recipe, to: quarters())
        #expect(isNear(color(image, 0.1, 0.1), green) && isNear(color(image, 0.9, 0.9), blue))
        // The same through the filter for perspective.
        recipe.frame.vertical = 0.0001
        recipe.frame.turn()
        image = EditRender.apply(recipe, to: quarters())
        #expect(isNear(color(image, 0.9, 0.1), green) && isNear(color(image, 0.1, 0.9), blue))
    }

    @Test func cutsTheChosenPart() {
        var recipe = EditRecipe()
        recipe.frame.crop = CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)
        let image = EditRender.apply(recipe, to: quarters())
        #expect(image.extent.size == CGSize(width: 200, height: 150))
        #expect(isNear(color(image, 0.02, 0.98), green))
        #expect(EditRender.result(recipe.frame, of: CGSize(width: 400, height: 300)) == image.extent.size)
    }

    @Test func straightenedPhotoIsFilled() {
        for tilt in [0, 0.8] {
            var recipe = EditRecipe()
            (recipe.frame.angle, recipe.frame.vertical) = (17, tilt)
            let image = EditRender.apply(recipe, to: CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 400, height: 300)))
            for corner in [(0.0, 0.004), (0.997, 0.004), (0.0, 1.0), (0.997, 1.0)] { #expect(isNear(color(image, corner.0, corner.1), white, 3)) }
        }
    }

    // MARK: Covers

    /// A photo whose middle carries a pattern that is found nowhere else, with everything a camera adds to it.
    private func secret(_ type: UTType) throws -> URL {
        let area = CGRect(x: 0, y: 0, width: 1200, height: 900), middle = CGRect(x: 400, y: 300, width: 400, height: 300)
        let pattern = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputColor0": CIColor(red: 1, green: 0, blue: 1), "inputColor1": CIColor(red: 0, green: 1, blue: 1), "inputWidth": 20])?.outputImage?.cropped(to: middle)
        let grey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: area)
        let image = try #require(pattern).composited(over: grey)
        let bright = CIImage(color: CIColor(red: 4, green: 4, blue: 4, colorSpace: try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB)))!).cropped(to: middle).composited(over: grey)
        let url = folder.appending(path: "\(UUID()).\(type.preferredFilenameExtension ?? "")")
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        if type == .heic {
            try EditRender.context.writeHEIFRepresentation(of: image, to: url, format: .RGBA8, colorSpace: space, options: [.hdrImage: bright])
        } else {
            try EditRender.context.writeJPEGRepresentation(of: image, to: url, colorSpace: space, options: [.hdrImage: bright])
        }
        // With a small picture inside, the date and the place.
        let data = NSMutableData()
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let writer = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(writer, source, 0, [
            kCGImageDestinationEmbedThumbnail: true,
            kCGImageDestinationPreserveGainMap: Self.readsBright,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 48.1, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 11.5, kCGImagePropertyGPSLongitudeRef: "E"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2024:05:02 10:00:00"],
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(writer))
        try (data as Data).write(to: url)
        return url
    }

    @Test(arguments: [UTType.heic, .jpeg], [EditCover.Style.solid, .mosaic]) func coveredPixelsAreGoneEverywhere(type: UTType, style: EditCover.Style) async throws {
        let url = try secret(type)
        let picture = try EditPicture(url)
        #expect(picture.bright != nil || !Self.readsBright)
        var recipe = EditRecipe()
        recipe.covers = [EditCover(corners: CGRect(x: 1.0 / 3, y: 1.0 / 3, width: 1.0 / 3, height: 1.0 / 3).corners, style: style)]
        // Things that spread colors or make black lighter.
        (recipe.look[.clarity], recipe.look[.sharpness], recipe.look[.noise], recipe.look[.blackPoint], recipe.look[.brightness]) = (1, 1, 1, -1, 0.5)
        let target = folder.appending(path: "covered.\(type.preferredFilenameExtension ?? "")")
        try await picture.write(recipe, to: target, as: type)

        let file = try #require(CGImageSourceCreateWithURL(target as CFURL, nil))
        #expect(CGImageSourceGetCount(file) == 1)
        let facts = try #require(CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any])
        #expect(facts[kCGImagePropertyThumbnailImages] == nil)
        // Of a JPEG without a small picture this returns the whole one.
        if let small = CGImageSourceCreateThumbnailAtIndex(file, 0, nil) { #expect(small.width == 1200 && small.height == 900) }
        for kind in [kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypePortraitEffectsMatte, kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte] {
            #expect(CGImageSourceCopyAuxiliaryDataInfoAtIndex(file, 0, kind) == nil)
        }
        let plain = try #require(CIImage(contentsOf: target))
        let bright = try #require(CIImage(contentsOf: target, options: [.expandToHDR: true]))
        for image in [plain, bright] {
            var seen: Set<SIMD3<Int>> = []
            for x in stride(from: 0.34, to: 0.66, by: 0.02) { for y in stride(from: 0.34, to: 0.66, by: 0.02) { seen.insert(color(image, x, y) / 32) } }
            if style == .solid { #expect(seen == [SIMD3(0, 0, 0)]) } else { #expect(seen.count <= 6, "\(seen)") }
        }
        // Around it nothing of the strong colors leaked out.
        let beside = color(plain, 0.31, 0.5)
        #expect(beside.max() - beside.min() < 12)
        // The map of the bright spots says nothing about the covered one either.
        let map = CIImage(contentsOf: target, options: [.auxiliaryHDRGainMap: true])
        if let map, style == .solid { #expect(isNear(color(map, 0.5, 0.5), color(map, 0.1, 0.1), 40)) }
        // What belongs to the photo stays in the library.
        let gps = facts[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        #expect(abs((gps?[kCGImagePropertyGPSLatitude] as? Double ?? 0) - 48.1) < 0.001)
        let exif = facts[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == "2024:05:02 10:00:00")
    }

    @Test func coverStaysOnItsPlace() {
        var recipe = EditRecipe()
        recipe.covers = [EditCover(corners: CGRect(x: 0.05, y: 0.05, width: 0.3, height: 0.3).corners)]
        recipe.frame.flip()
        recipe.frame.turn()
        let image = EditRender.apply(recipe, to: quarters())
        let place = recipe.frame.toBox(CGPoint(x: 0.2, y: 0.2), of: CGSize(width: 400, height: 300))
        #expect(isNear(color(image, place.x, place.y), .zero, 2))
        #expect(isNear(color(image, 1 - place.x, 1 - place.y), white))
    }

    // MARK: Brightness and color

    @Test(.enabled(if: readsBright, "The simulator reads no photo brighter than white")) func brightSpotsAndColorsStay() async throws {
        let picture = try EditPicture(secret(.heic))
        var recipe = EditRecipe()
        recipe.look[.contrast] = 0.1
        recipe.frame.crop = CGRect(x: 0, y: 0, width: 1, height: 0.9)
        let target = folder.appending(path: "bright.heic")
        try await picture.write(recipe, to: target, as: .heic)
        let bright = try #require(CIImage(contentsOf: target, options: [.expandToHDR: true]))
        #expect(bright.contentHeadroom > 1.5, "\(bright.contentHeadroom)")
        #expect(CIImage(contentsOf: target)?.colorSpace?.name == CGColorSpace.displayP3)
        #expect(bright.extent.size == CGSize(width: 1200, height: 810))
    }

    @Test func largePhoto() async throws {
        let url = folder.appending(path: "large.jpg")
        let image = quarters(8064, 6048)
        try EditRender.context.writeJPEGRepresentation(of: image, to: url, colorSpace: try #require(CGColorSpace(name: CGColorSpace.displayP3)), options: [:])
        var recipe = EditRecipe()
        (recipe.look[.clarity], recipe.look[.shadows], recipe.frame.angle) = (0.5, 0.5, 2)
        recipe.look.auto = .init(strength: 1, values: [.exposure: 0.1])
        let target = folder.appending(path: "large.heic")
        try await EditPicture(url).write(recipe, to: target, as: .heic)
        let size = EditRender.result(recipe.frame, of: image.extent.size)
        #expect(CIImage(contentsOf: target)?.extent.size == size)
        #expect(size.width > 7000)
    }

    // MARK: Lines and words

    @Test func linesFollowATurn() {
        let area = CGSize(width: 1000, height: 750)
        let points = [CGPoint(x: 100, y: 100), CGPoint(x: 300, y: 100)].map { PKStrokePoint(location: $0, timeOffset: 0, size: CGSize(width: 60, height: 60), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2) }
        let stroke = PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: .now))
        var recipe = EditRecipe()
        recipe.markup.drawing = PKDrawing(strokes: [stroke]).dataRepresentation()
        recipe.markup.texts = [.init(text: "I", center: CGPoint(x: 800, y: 600), isLight: false)]
        let base = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 400, height: 300))
        var image = EditRender.apply(recipe, to: base)
        #expect(color(image, 0.2, 0.13).max() < 90)
        #expect(isNear(color(image, 0.2, 0.5), white))
        recipe.markup.turn(area)
        recipe.frame.turn()
        image = EditRender.apply(recipe, to: base)
        #expect(color(image, 0.87, 0.2).max() < 90)
        #expect(isNear(color(image, 0.2, 0.13), white))
        #expect(recipe.markup.texts[0].center == CGPoint(x: 150, y: 800) && recipe.markup.texts[0].angle == 90)
    }
}
