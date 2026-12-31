import AVFoundation
import Photos

/// Writes copies for the share sheet into a private temporary folder. No copy ever contains where it was taken.
nonisolated enum ShareExport {
    struct Result: Sendable {
        var urls: [URL] = []
        /// Files that stay out because their location could not be removed for certain.
        var heldBack = 0
    }

    private static var root: URL { URL.temporaryDirectory.appending(path: "share", directoryHint: .isDirectory) }

    static func removeOldFiles() {
        try? FileManager.default.removeItem(at: root)
    }

    @concurrent
    static func files(for items: [PhotoItem]) async throws -> Result {
        let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete])
        do {
            var result = Result()
            for (index, item) in items.enumerated() {
                try Task.checkCancellation()
                // A folder per item keeps equal file names apart.
                let target = folder.appending(path: String(index), directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                do {
                    result.urls.append(try await file(for: item, in: target))
                } catch LibraryError.locationNotRemovable {
                    try? FileManager.default.removeItem(at: target)
                    result.heldBack += 1
                }
            }
            return result
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private static func file(for item: PhotoItem, in folder: URL) async throws -> URL {
        let untouched = folder.appending(path: "original", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: untouched, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: untouched) }
        let original = switch item {
        case .device(let asset): try await write(asset, into: untouched)
        case .backup(let photo): try await LibraryExport.download(photo.fileID, into: untouched, withLocation: false)
        }

        // Always, because the file can contain a location even when the library shows none.
        let copy = folder.appending(path: original.lastPathComponent)
        if item.isVideo {
            try await LocationRemoval.cleanVideo(original, to: copy)
        } else {
            try LocationRemoval.cleanImage(original, to: copy)
        }
        return copy
    }

    private static func write(_ asset: PHAsset, into folder: URL) async throws -> URL {
        let resources = PHAssetResource.assetResources(for: asset)
        // Live Photos are shared as a still picture, their video part never leaves the library.
        let wanted: [PHAssetResourceType] = asset.mediaType == .video ? [.fullSizeVideo, .video] : [.fullSizePhoto, .photo]
        if AssetExport.lacksEdit(asset, resources) { throw AssetExport.Failure.notDownloaded }
        guard let resource = wanted.lazy.compactMap({ type in resources.first { $0.type == type } }).first else {
            throw LibraryError.exportFailed
        }
        let name = URL(filePath: resource.originalFilename).lastPathComponent
        let original = folder.appending(path: name.isEmpty ? "photo" : name)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await PHAssetResourceManager.default().writeData(for: resource, toFile: original, options: options)
        return original
    }
}
