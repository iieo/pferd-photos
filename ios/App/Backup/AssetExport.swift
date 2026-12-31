import AVFoundation
import ImageIO
import PhotoClient
import Photos
import UniformTypeIdentifiers

/// One file of a photo, copied out of the library byte by byte, with everything the backup stores next to it.
nonisolated struct ExportedFile: Sendable {
    let url: URL
    let name: String
    let mime: String
    let isVideo: Bool
    var width = 0
    var height = 0
    var milliseconds: UInt32?
    var offsetMinutes: Int32?
    var camera: Camera?
    var thumbnail = Data()
    var preview: Data?
    var tiny: Data?
}

nonisolated enum AssetExport {
    static let thumbnailPixels = 512
    static let previewPixels = 2048

    enum Failure: Error {
        case gone
        /// Only in iCloud and not reachable now.
        case notDownloaded
        case unreadable
        case deviceFull
    }

    /// The edited version is not on this device yet. The original must not take its place, because something could be covered in it.
    static func lacksEdit(_ asset: PHAsset, _ resources: [PHAssetResource]) -> Bool {
        // These count as edited as soon as the camera has made them.
        guard asset.hasAdjustments, asset.mediaSubtypes.isDisjoint(with: [.videoHighFrameRate, .videoCinematic]) else { return false }
        return !resources.contains { $0.type == (asset.mediaType == .video ? .fullSizeVideo : .fullSizePhoto) }
    }

    /// Which file of the library stands for which part. The visible version comes first.
    static func resources(of asset: PHAsset) -> [(part: AssetPart?, resource: PHAssetResource)] {
        let all = PHAssetResource.assetResources(for: asset)
        func first(_ type: PHAssetResourceType) -> PHAssetResource? { all.first { $0.type == type } }
        var result: [(AssetPart?, PHAssetResource)] = []
        func add(_ part: AssetPart?, _ resource: PHAssetResource?) { if let resource { result.append((part, resource)) } }
        if asset.mediaType == .video {
            let edited = first(.fullSizeVideo)
            add(nil, edited ?? first(.video))
            if edited != nil { add(.original, first(.video)) }
        } else {
            let edited = first(.fullSizePhoto)
            add(nil, edited ?? first(.photo) ?? first(.alternatePhoto))
            add(.video, edited == nil ? first(.pairedVideo) : first(.fullSizePairedVideo))
            if edited != nil {
                add(.original, first(.photo) ?? first(.alternatePhoto))
                add(.originalVideo, first(.pairedVideo))
            }
            if first(.photo) != nil { add(.raw, first(.alternatePhoto)) }
        }
        return result
    }

    /// The names a photo has to be saved under before it may leave this device. `nil` when the library itself does not list
    /// everything, or something the backup does not know. Such a photo stays here.
    static func names(of asset: PHAsset) -> Set<String>? {
        let types = PHAssetResource.assetResources(for: asset).map(\.type)
        // Steps between the original and the finished edit. Both ends are saved.
        let between: Set<PHAssetResourceType> = [.adjustmentData, .adjustmentBasePhoto, .adjustmentBasePairedVideo, .adjustmentBaseVideo, .photoProxy]
        let files = types.filter { !between.contains($0) }
        let known: Set<PHAssetResourceType> = [.photo, .video, .alternatePhoto, .pairedVideo, .fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo]
        guard !files.isEmpty, Set(files).count == files.count, known.isSuperset(of: files) else { return nil }
        let parts = resources(of: asset).map(\.part)
        guard parts.contains(nil), parts.count == files.count else { return nil }
        if asset.mediaSubtypes.contains(.photoLive), !parts.contains(.video) { return nil }
        if asset.hasAdjustments, !parts.contains(.original) { return nil }
        return Set(parts.map { $0?.name(of: asset.localIdentifier) ?? asset.localIdentifier })
    }

    /// Changes when the photo is edited or put back to its original, and not when only its data changes.
    static func signature(of asset: PHAsset) async -> String {
        guard asset.hasAdjustments, let edit = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .adjustmentData }) else { return "" }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let hash = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let hasher = StreamHasher()
            PHAssetResourceManager.default().requestData(for: edit, options: options) { hasher.add($0) } completionHandler: { error in
                continuation.resume(returning: error == nil ? String(hasher.finish().prefix(32)) : nil)
            }
        }
        return hash ?? asset.modificationDate.map { String($0.milliseconds) } ?? "edited"
    }

    @concurrent
    static func export(_ resource: PHAssetResource, into folder: URL) async throws -> ExportedFile {
        let type = UTType(resource.uniformTypeIdentifier) ?? .data
        let name = URL(filePath: resource.originalFilename).lastPathComponent
        let url = folder.appending(path: UUID().uuidString).appendingPathExtension(type.preferredFilenameExtension ?? URL(filePath: name).pathExtension)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
            return try await describe(url, name: name, type: type, needsPicture: false)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw failure(error)
        }
    }

    /// Reads size, camera and pictures out of a file that is already in a folder of the app.
    /// Without `needsPicture` a file that cannot be shown gets a plain one, because the original has to be saved in any case.
    @concurrent
    static func describe(_ url: URL, name: String, type: UTType, needsPicture: Bool = true) async throws -> ExportedFile {
        let isVideo = type.conforms(to: .movie)
        var file = ExportedFile(url: url, name: name.isEmpty ? "photo" : name, mime: mime(type), isVideo: isVideo)
        do {
            if isVideo { try await describeVideo(&file) } else { try describePicture(&file) }
        } catch {
            if needsPicture || isPassing(error) { throw error }
            file.thumbnail = plainPicture
            file.preview = nil
            file.tiny = nil
        }
        return file
    }

    /// A later attempt can still get the picture.
    private static func isPassing(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        guard let code = (error as? AVError)?.code else { return false }
        return [.operationInterrupted, .mediaServicesWereReset, .outOfMemory, .diskFull, .sessionWasInterrupted].contains(code)
    }

    /// The backup needs a small picture for every file.
    static let plainPicture: Data = {
        let side = 64
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return Data() }
        context.setFillColor(CGColor(red: 0.6, green: 0.6, blue: 0.62, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return context.makeImage().flatMap { jpeg($0, quality: 0.8) } ?? Data()
    }()

    static func failure(_ error: any Error) -> any Error {
        let error = error as NSError
        if error is CancellationError || error is Failure { return error }
        if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError || error.domain == NSPOSIXErrorDomain && error.code == ENOSPC { return Failure.deviceFull }
        if error.domain == PHPhotosErrorDomain || error.domain == NSURLErrorDomain || error.domain.contains("CloudPhoto") { return Failure.notDownloaded }
        return Failure.unreadable
    }

    private static func mime(_ type: UTType) -> String {
        if let known = type.preferredMIMEType { return known }
        return type.conforms(to: .rawImage) ? "image/x-raw" : "application/octet-stream"
    }

    // MARK: Pictures

    private static func describePicture(_ file: inout ExportedFile) throws {
        guard let source = CGImageSourceCreateWithURL(file.url as CFURL, nil) else { throw Failure.unreadable }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int else { throw Failure.unreadable }
        let isTurned = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        (file.width, file.height) = isTurned ? (height, width) : (width, height)
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        file.camera = camera(make: tiff?[kCGImagePropertyTIFFMake] as? String, model: tiff?[kCGImagePropertyTIFFModel] as? String, lens: exif?[kCGImagePropertyExifLensModel] as? String)
        file.offsetMinutes = ((exif?[kCGImagePropertyExifOffsetTimeOriginal] ?? exif?[kCGImagePropertyExifOffsetTime]) as? String).flatMap(offset)
        guard let large = scaled(source, index, previewPixels) else { throw Failure.unreadable }
        try addPictures(large, to: &file)
    }

    private static func scaled(_ source: CGImageSource, _ index: Int, _ pixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary)
    }

    private static func addPictures(_ large: CGImage, to file: inout ExportedFile) throws {
        guard let small = resize(large, to: thumbnailPixels), let thumbnail = jpeg(small, quality: 0.7), let preview = jpeg(large, quality: 0.8) else { throw Failure.unreadable }
        file.thumbnail = thumbnail
        file.preview = preview
        file.tiny = ThumbHash.encode(small)
    }

    /// Always redrawn in sRGB on white. JPEG because every browser and phone can show it.
    private static func resize(_ image: CGImage, to pixels: Int) -> CGImage? {
        let scale = min(1, Double(pixels) / Double(max(image.width, image.height)))
        let (width, height) = (max(1, Int(Double(image.width) * scale)), max(1, Int(Double(image.height) * scale)))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(area)
        context.interpolationQuality = .high
        context.draw(image, in: area)
        return context.makeImage()
    }

    private static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        guard let opaque = resize(image, to: max(image.width, image.height)) else { return nil }
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(writer, opaque, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(writer) ? data as Data : nil
    }

    // MARK: Videos

    private static func describeVideo(_ file: inout ExportedFile) async throws {
        let asset = AVURLAsset(url: file.url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.unreadable }
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        let area = CGRect(origin: .zero, size: size).applying(transform)
        (file.width, file.height) = (Int(abs(area.width).rounded()), Int(abs(area.height).rounded()))
        let duration = try await asset.load(.duration).seconds
        file.milliseconds = duration.isFinite && duration > 0 ? UInt32(min(duration * 1000, Double(UInt32.max))) : nil

        let metadata = try await asset.load(.metadata)
        func text(_ ids: AVMetadataIdentifier...) async -> String? {
            for id in ids {
                if let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: id).first, let value = try? await item.load(.stringValue) { return value }
            }
            return nil
        }
        file.camera = camera(
            make: await text(.quickTimeMetadataMake, .quickTimeUserDataMake), model: await text(.quickTimeMetadataModel, .quickTimeUserDataModel),
            lens: nil)
        file.offsetMinutes = await text(.quickTimeMetadataCreationDate).flatMap { offset(String($0.suffix($0.hasSuffix("Z") ? 1 : 6))) ?? offset(String($0.suffix(5))) }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: previewPixels, height: previewPixels)
        try addPictures(try await generator.image(at: .zero).image, to: &file)
    }

    private static func camera(make: String?, model: String?, lens: String?) -> Camera? {
        make == nil && model == nil && lens == nil ? nil : Camera(make: make, model: model, lens: lens)
    }

    /// Reads `+02:00`, `-0330` and `Z`.
    static func offset(_ text: String) -> Int32? {
        if text == "Z" { return 0 }
        guard let sign = text.first, sign == "+" || sign == "-" else { return nil }
        let digits = text.dropFirst().filter(\.isNumber)
        guard digits.count == 4, let hours = Int32(digits.prefix(2)), let minutes = Int32(digits.suffix(2)), hours <= 18, minutes < 60 else { return nil }
        return (sign == "-" ? -1 : 1) * (hours * 60 + minutes)
    }
}
