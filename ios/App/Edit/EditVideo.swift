import AVFoundation
import CoreImage
import Photos
import UniformTypeIdentifiers

/// Cuts and changes films. What only needs a shorter or turned film is copied without touching a single picture.
nonisolated enum EditVideo {
    static let shortest = 0.5

    /// Seconds, always inside the film.
    static func range(_ film: EditFilm, of duration: Double) -> ClosedRange<Double> {
        let start = min(max(0, film.start ?? 0), max(0, duration - shortest))
        return start...max(min(duration, max(start + shortest, film.end ?? duration)), start)
    }

    static func needsNewPictures(_ recipe: EditRecipe) -> Bool {
        recipe.look.total(.exposure) != 0 || recipe.frame.isFlipped || recipe.frame.angle != 0 || recipe.frame.isWarped || recipe.frame.crop != EditFrame.whole
    }

    // MARK: Pictures

    /// Turned, cut and brightened while it is played. `isCut` is off as long as somebody still chooses the part.
    @concurrent
    static func composition(_ recipe: EditRecipe, for asset: AVAsset, isCut: Bool = true) async throws -> AVVideoComposition {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditRender.Failure.unreadable }
        let size = try await upright(track)
        let area = isCut ? EditRender.result(recipe.frame, of: size) : recipe.frame.box(size)
        // The video chips only take even sizes.
        let target = CGSize(width: max(2, (area.width / 2).rounded(.down) * 2), height: max(2, (area.height / 2).rounded(.down) * 2))
        let exposure = recipe.look.total(.exposure)
        let frame = recipe.frame
        let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            var image = request.sourceImage.atZero
            if exposure != 0 { image = EditLook.exposed(image, exposure) }
            image = EditRender.place(image, frame, isCut: isCut).cropped(to: CGRect(origin: .zero, size: target))
            request.finish(with: image, context: nil)
        }
        composition.renderSize = target
        // Bright films stay bright.
        if let format = try await track.load(.formatDescriptions).first {
            let facts = CMFormatDescriptionGetExtensions(format) as? [CFString: Any]
            composition.colorPrimaries = facts?[kCMFormatDescriptionExtension_ColorPrimaries] as? String
            composition.colorTransferFunction = facts?[kCMFormatDescriptionExtension_TransferFunction] as? String
            composition.colorYCbCrMatrix = facts?[kCMFormatDescriptionExtension_YCbCrMatrix] as? String
        }
        return composition
    }

    static func upright(_ track: AVAssetTrack) async throws -> CGSize {
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        let area = CGRect(origin: .zero, size: size).applying(transform)
        return CGSize(width: abs(area.width).rounded(), height: abs(area.height).rounded())
    }

    // MARK: Export

    @concurrent
    static func write(_ recipe: EditRecipe, from url: URL, to target: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        let source = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await source.load(.duration)
        let range = range(recipe.film, of: duration.seconds)
        let isWhole = range.lowerBound <= 0 && range.upperBound >= duration.seconds
        let part = isWhole ? CMTimeRange(start: .zero, duration: duration) : CMTimeRange(start: CMTime(seconds: range.lowerBound, preferredTimescale: 6000), end: CMTime(seconds: range.upperBound, preferredTimescale: 6000))

        let composition = AVMutableComposition()
        for type in [AVMediaType.video, .audio] where type == .video || !recipe.film.isMuted {
            for track in try await source.loadTracks(withMediaType: type) {
                let (isEnabled, whole, transform, size) = try await track.load(.isEnabled, .timeRange, .preferredTransform, .naturalSize)
                let piece = part.intersection(whole)
                guard isEnabled, piece.duration > .zero, let copy = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                try copy.insertTimeRange(piece, of: track, at: piece.start - part.start)
                copy.preferredTransform = type == .video && !needsNewPictures(recipe) ? turned(transform, size, recipe.frame.turns) : transform
            }
        }
        guard let track = composition.tracks(withMediaType: .video).first else { throw EditRender.Failure.unreadable }

        let isNew = needsNewPictures(recipe)
        let isPlain = try await track.load(.formatDescriptions).allSatisfy { $0.mediaSubType == .h264 }
        let preset = !isNew ? AVAssetExportPresetPassthrough : isPlain ? AVAssetExportPresetHighestQuality : AVAssetExportPresetHEVCHighestQuality
        guard let made = AVAssetExportSession(asset: composition, presetName: preset) else { throw EditRender.Failure.notWritten }
        // Its progress may be read from elsewhere while it writes.
        nonisolated(unsafe) let session = made
        if isNew { session.videoComposition = try await Self.composition(recipe, for: composition) }
        session.metadata = try await source.load(.metadata)
        let progress = Task {
            for await state in session.states(updateInterval: 0.2) { if case .exporting(let progress) = state { onProgress(progress.fractionCompleted) } }
        }
        defer { progress.cancel() }
        try? FileManager.default.removeItem(at: target)
        try await session.export(to: target, as: .mov)
        try Task.checkCancellation()
        let written = AVURLAsset(url: target)
        guard try await !written.loadTracks(withMediaType: .video).isEmpty, try await abs(written.load(.duration).seconds - part.duration.seconds) < 0.5 else { throw EditRender.Failure.notWritten }
    }

    /// The same turn as `EditFrame`, written into the transform of the track.
    private static func turned(_ transform: CGAffineTransform, _ size: CGSize, _ turns: Int) -> CGAffineTransform {
        var transform = transform
        for _ in 0..<turns {
            let area = CGRect(origin: .zero, size: size).applying(transform)
            transform = transform.concatenating(CGAffineTransform(translationX: -area.minX, y: -area.minY))
                .concatenating(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: abs(area.height), ty: 0))
        }
        return transform
    }

    // MARK: Single pictures

    static func picture(of asset: AVAsset, at seconds: Double, pixels: CGFloat? = nil, isExact: Bool = true) async throws -> CGImage {
        nonisolated(unsafe) let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        if let pixels { generator.maximumSize = CGSize(width: pixels, height: pixels) }
        if isExact { (generator.requestedTimeToleranceBefore, generator.requestedTimeToleranceAfter) = (.zero, .zero) }
        return try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 6000)).image
    }

    /// Only exposure, the rest of the automatic could not keep the brightness range of a film.
    @concurrent
    static func automatic(for url: URL) async throws -> [EditControl: Double] {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        var sum = 0.0
        for part in [0.15, 0.5, 0.85] {
            let picture = CIImage(cgImage: try await picture(of: asset, at: duration * part, pixels: 320, isExact: false))
            sum += EditAuto.values(for: EditAuto.measure(picture, in: EditRender.context))[.exposure] ?? 0
        }
        return [.exposure: sum / 3]
    }

    /// A new photo in the library, dated to the moment of the film.
    @concurrent
    static func savePicture(of url: URL, at seconds: Double, _ recipe: EditRecipe, item: PhotoItem) async throws {
        let picture = try await picture(of: AVURLAsset(url: url), at: seconds)
        var plain = EditRecipe()
        plain.frame = recipe.frame
        var image = CIImage(cgImage: picture)
        let space = image.colorSpace.flatMap { $0.model == .rgb && !CGColorSpaceUsesITUR_2100TF($0) && !CGColorSpaceUsesExtendedRange($0) ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.displayP3)
        if recipe.look.total(.exposure) != 0 { image = EditLook.exposed(image, recipe.look.total(.exposure)) }
        guard let space, let data = EditRender.context.jpegRepresentation(of: EditRender.apply(plain, to: image), colorSpace: space, options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95]) else { throw EditRender.Failure.notWritten }
        let place: CLLocation?
        switch item {
        case .device(let asset): place = asset.location
        case .backup(let photo): place = try await Account.shared.openSession()?.file(id: photo.fileID).location.map { CLLocation(latitude: $0.lat, longitude: $0.lon) }
        }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: data, options: nil)
            request.creationDate = item.date?.addingTimeInterval(seconds)
            request.location = place
        }
    }
}
