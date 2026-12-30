import AVFoundation
import Photos

/// The 720p version for slow connections and browsers. Made by the video hardware of the phone.
nonisolated enum SmallVideo {
    /// `nil` when the video is already small enough and plays everywhere, or when it would not get smaller.
    @concurrent
    static func make(from id: String, into folder: URL) async throws -> URL? {
        guard let asset = PhotoSource.items(ids: [id]).fetch().firstObject else { throw AssetExport.Failure.gone }
        guard let video = await load(asset), let track = try await video.loadTracks(withMediaType: .video).first else { throw AssetExport.Failure.notDownloaded }
        let (size, formats) = try await track.load(.naturalSize, .formatDescriptions)
        let isH264 = formats.allSatisfy { $0.mediaSubType == .h264 }
        if isH264, min(abs(size.width), abs(size.height)) <= 720, (video as? AVURLAsset)?.url.pathExtension.lowercased() == "mp4" { return nil }
        guard let export = AVAssetExportSession(asset: video, presetName: AVAssetExportPreset1280x720) else { throw AssetExport.Failure.unreadable }
        // Nothing about the place gets into the copy.
        export.metadata = []
        export.metadataItemFilter = .forSharing()
        export.shouldOptimizeForNetworkUse = true
        let target = folder.appending(path: "\(UUID().uuidString).mp4")
        do {
            try await export.export(to: target, as: .mp4)
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw AssetExport.failure(error)
        }
        if isH264, let before = (video as? AVURLAsset).flatMap({ bytes(of: $0.url) }), let after = bytes(of: target), after >= before {
            try? FileManager.default.removeItem(at: target)
            return nil
        }
        return target
    }

    private static func bytes(of url: URL) -> Int? { try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize }

    private static func load(_ asset: PHAsset) async -> sending AVAsset? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.version = .current
        options.deliveryMode = .highQualityFormat
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { @Sendable video, _, _ in
                nonisolated(unsafe) let video = video
                continuation.resume(returning: video)
            }
        }
    }
}
