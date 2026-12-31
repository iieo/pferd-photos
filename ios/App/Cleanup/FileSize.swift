import AVFoundation
import Photos

/// How much room a photo takes in the library, with everything that belongs to it. Never an estimate.
nonisolated enum FileSize {
    /// `nil` when iOS does not name the size and a file is not on this device.
    @concurrent
    static func bytes(of asset: PHAsset) async -> Int64? {
        let resources = PHAssetResource.assetResources(for: asset)
        guard !resources.isEmpty else { return nil }
        if #available(iOS 27, *) {
            let sizes = resources.compactMap(\.__dataSize)
            if sizes.count == resources.count { return sizes.reduce(0) { $0 + $1.int64Value } }
        }
        // Large films do not have to be read, their size is known to the file system.
        if resources.count == 1, resources[0].type == .video, let bytes = await sizeOfFilm(asset) { return bytes }
        var total: Int64 = 0
        for resource in resources {
            guard !Task.isCancelled, let bytes = await count(resource) else { return nil }
            total += bytes
        }
        return total
    }

    private static func sizeOfFilm(_ asset: PHAsset) async -> Int64? {
        let options = PHVideoRequestOptions()
        options.version = .original
        options.isNetworkAccessAllowed = false
        let url: URL? = await withCheckedContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { @Sendable film, _, _ in continuation.resume(returning: (film as? AVURLAsset)?.url) }
        }
        return (try? url?.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
    }

    private static func count(_ resource: PHAssetResource) async -> Int64? {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        return await withCheckedContinuation { continuation in
            let counter = Counter()
            PHAssetResourceManager.default().requestData(for: resource, options: options) { counter.bytes += Int64($0.count) } completionHandler: { error in
                continuation.resume(returning: error == nil ? counter.bytes : nil)
            }
        }
    }

    /// PhotoKit calls on one queue, piece after piece.
    private final class Counter: @unchecked Sendable { var bytes: Int64 = 0 }
}

/// Sizes that were already found out, until the app ends.
actor FileSizes {
    static let shared = FileSizes()

    private struct Key: Hashable {
        let id: String
        let changed: Date?
    }

    private var known: [Key: Int64] = [:]

    func bytes(of asset: PHAsset) async -> Int64? {
        let key = Key(id: asset.localIdentifier, changed: asset.modificationDate)
        if let bytes = known[key] { return bytes }
        guard let bytes = await FileSize.bytes(of: asset) else { return nil }
        known[key] = bytes
        return bytes
    }
}
