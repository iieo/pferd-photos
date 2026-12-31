import AVFoundation
import Photos

/// A few pictures from the course of a video that is on this device.
nonisolated enum VideoFrames {
    static func some(of asset: PHAsset, pixels: CGFloat) async -> [CGImage] {
        guard asset.duration >= 4 else { return [] }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .fastFormat
        let once = RequestBox()
        let film: AVAsset? = await withCheckedContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { @Sendable film, _, _ in
                nonisolated(unsafe) let film = film
                once.finish { continuation.resume(returning: film) }
            }
        }
        guard let film else { return [] }
        let generator = AVAssetImageGenerator(asset: film)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: pixels, height: pixels)
        var images: [CGImage] = []
        for part in [0.25, 0.5, 0.75] {
            // The nearest whole picture is good enough and quick.
            if let image = try? await generator.image(at: CMTime(seconds: asset.duration * part, preferredTimescale: 600)).image { images.append(image) }
        }
        return images
    }
}
