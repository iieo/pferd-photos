import CoreLocation
import PhotoClient
import Photos

/// Brings photos from the backup back into the photo library of this device.
nonisolated enum LibraryExport {
    @concurrent
    static func save(_ photo: BackupPhoto) async throws {
        guard let session = await Account.shared.openSession() else { throw ClientError.Unauthorized }
        let folder = try BackupMedia.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let details = try await session.file(id: photo.fileID)
        let file = try await download(photo.fileID, into: folder, withLocation: true)
        var video: URL?
        if let partner = details.livePartnerId, !photo.isVideo {
            let place = folder.appending(path: "video", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            video = try await download(partner, into: place, withLocation: true)
        }
        try Task.checkCancellation()
        let moving = video
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = details.name
            request.addResource(with: photo.isVideo ? .video : .photo, fileURL: file, options: options)
            if let moving { request.addResource(with: .pairedVideo, fileURL: moving, options: nil) }
            request.creationDate = photo.date
            request.isFavorite = photo.isFavorite
            if let place = details.location { request.location = CLLocation(latitude: place.lat, longitude: place.lon) }
        }
    }

    static func download(_ id: String, into folder: URL, withLocation: Bool) async throws -> URL {
        guard let session = await Account.shared.openSession() else { throw ClientError.Unauthorized }
        // The name was chosen by another device and must not lead out of the folder.
        let name = URL(filePath: try await session.file(id: id).name).lastPathComponent
        let target = folder.appending(path: name.isEmpty || name.hasPrefix(".") || name == "/" ? "photo" : name)
        try await session.downloadOriginal(fileId: id, destination: target.path, withLocation: withLocation, listener: nil)
        return target
    }
}
