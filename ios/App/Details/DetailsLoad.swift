import AVFoundation
import PhotoClient
import Photos
import UniformTypeIdentifiers

/// Collects what is known about a photo. Opening the information never downloads anything.
nonisolated enum DetailsLoad {
    struct Found: Sendable {
        var file = FileFacts()
        var kept = KeptFacts()
    }

    @concurrent
    static func facts(of asset: PHAsset) async -> Found {
        var found = Found()
        let resources = PHAssetResource.assetResources(for: asset)
        found.file.name = Clean.text(resources.first?.originalFilename, limit: 200)
        found.kept.isOnDevice = true
        found.kept.kinds = kinds(of: asset)
        found.kept.changed = asset.modificationDate
        found.kept.origin = switch asset.sourceType {
        case .typeCloudShared: String(localized: "Geteiltes iCloud-Album")
        case .typeiTunesSynced: String(localized: "Von einem Computer übertragen")
        default: nil
        }
        if asset.mediaType == .video {
            let (film, isInCloud) = await film(asset)
            found.kept.isInCloud = isInCloud
            if let film { await found.file.read(film: film) }
        } else {
            let (input, isInCloud) = await picture(asset)
            found.kept.isInCloud = isInCloud
            if let input, let url = input.fullSizeImageURL { withExtendedLifetime(input) { found.file.read(pictureAt: url) } }
        }
        if asset.mediaSubtypes.contains(.photoHDR) { found.file.isHDR = true }
        // The library knows these also about what is not here.
        let shown = AssetExport.resources(of: asset).first { $0.part == nil }?.resource
        if found.file.format == nil { found.file.format = shown.flatMap { UTType($0.uniformTypeIdentifier) }.flatMap(FileFacts.format) }
        if found.file.bytes == nil, #available(iOS 27, *) { found.file.bytes = shown?.__dataSize?.int64Value }
        if resources.contains(where: { $0.type == .alternatePhoto }), let format = found.file.format, !format.hasPrefix("RAW") { found.file.format = "\(format) + RAW" }
        (found.file.width, found.file.height) = (asset.pixelWidth, asset.pixelHeight)
        return found
    }

    static func facts(of details: FileDetails) -> Found {
        var found = Found()
        found.file.name = Clean.text(details.name, limit: 200)
        found.file.format = UTType(mimeType: details.mime).flatMap(FileFacts.format)
        found.file.bytes = details.originalBytes.map { Int64(clamping: $0) }
        (found.file.width, found.file.height) = (Int(details.width), Int(details.height))
        if details.kind == .video { found.file.seconds = details.durationMs.map { Double($0) / 1000 } }
        found.file.make = Clean.text(details.camera?.make)
        found.file.model = Clean.text(details.camera?.model)
        found.file.lens = Clean.text(details.camera?.lens)
        found.file.caption = Clean.caption(details.caption)
        found.file.offsetMinutes = details.tzOffsetMin.map(Int.init).flatMap { abs($0) <= 14 * 60 ? $0 : nil }
        if details.livePartnerId != nil { found.kept.kinds.append("Live Photo") }
        if details.savedEdit != nil { found.kept.kinds.append(String(localized: "Bearbeitet")) }
        return found
    }

    private static func kinds(of asset: PHAsset) -> [String] {
        let known: [(PHAssetMediaSubtype, String)] = [
            (.photoLive, "Live Photo"), (.photoDepthEffect, String(localized: "Porträt")), (.photoPanorama, "Panorama"), (.photoScreenshot, String(localized: "Bildschirmfoto")),
            (.videoHighFrameRate, String(localized: "Zeitlupe")), (.videoTimelapse, String(localized: "Zeitraffer")), (.videoCinematic, String(localized: "Kinomodus")),
            (.videoScreenRecording, String(localized: "Bildschirmaufnahme")), (.spatialMedia, String(localized: "Räumliche Aufnahme")),
        ]
        var kinds = known.filter { asset.mediaSubtypes.contains($0.0) }.map(\.1)
        if asset.representsBurst || asset.burstIdentifier != nil { kinds.append(String(localized: "Serie")) }
        if asset.playbackStyle == .imageAnimated { kinds.append(String(localized: "Animation")) }
        if asset.hasAdjustments { kinds.append(String(localized: "Bearbeitet")) }
        return kinds
    }

    // MARK: What is on this device

    /// As a file instead of its bytes, because a photo can be larger than what the app may use.
    private static func picture(_ asset: PHAsset) async -> (input: PHContentEditingInput?, isInCloud: Bool?) {
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = false
        // The finished photo, not the one before the edit.
        options.canHandleAdjustmentData = { _ in false }
        return await withCheckedContinuation { continuation in
            asset.requestContentEditingInput(with: options) { input, info in
                let isInCloud = info[PHContentEditingInputResultIsInCloudKey] as? Bool == true
                nonisolated(unsafe) let found = (input, isInCloud ? true : input?.fullSizeImageURL != nil ? false : nil)
                continuation.resume(returning: found)
            }
        }
    }

    private static func film(_ asset: PHAsset) async -> (film: AVAsset?, isInCloud: Bool?) {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .highQualityFormat
        // Slow motion is otherwise put together from pieces and no longer has the rate it was taken with.
        options.version = asset.mediaSubtypes.contains(.videoHighFrameRate) ? .original : .current
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { @Sendable film, _, info in
                let isInCloud = info?[PHImageResultIsInCloudKey] as? Bool == true
                nonisolated(unsafe) let found = (film, film != nil ? false : isInCloud ? true : nil)
                continuation.resume(returning: found)
            }
        }
    }
}
