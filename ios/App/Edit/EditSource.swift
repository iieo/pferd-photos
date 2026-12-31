import AVFoundation
import PhotoClient
import Photos
import UniformTypeIdentifiers

/// A photo or video that is open for editing, with the recipe of an earlier edit.
nonisolated struct EditSource: @unchecked Sendable {
    let item: PhotoItem
    let url: URL
    let type: UTType
    /// Only for photos of this device.
    let input: PHContentEditingInput?
    let recipe: EditRecipe
    /// Changed in another app. That version is the start here, the original stays as it is.
    let isForeign: Bool
    /// The film of a Live Photo of this device.
    var film: URL?
    /// The file in the backup the recipe starts from. For photos of this device the library knows it.
    var base: String?
    /// Edited before, but only the finished version can be opened.
    var isFinished = false
    fileprivate let folder: URL?

    var isLive: Bool { film != nil }

    func close() { if let folder { try? FileManager.default.removeItem(at: folder) } }

    enum Failure: LocalizedError {
        case unsupported
        var errorDescription: String? { String(localized: "Dieses Format lässt sich hier nicht bearbeiten.") }
    }

    // MARK: What can be edited

    /// Only where the result is right. Slow motion, films with depth, 3D and raw files would lose what makes them special.
    @concurrent
    static func canEdit(_ item: PhotoItem) async -> Bool {
        switch item {
        case .device(let asset):
            let special: PHAssetMediaSubtype = [.videoHighFrameRate, .videoCinematic, .videoStreamed, .spatialMedia, .photoAnimation]
            guard asset.canPerform(.content), asset.mediaSubtypes.isDisjoint(with: special), asset.playbackStyle != .imageAnimated else { return false }
            guard let shown = PHAssetResource.assetResources(for: asset).first(where: { $0.type == (asset.mediaType == .video ? .video : .photo) }) else { return false }
            return isSupported(UTType(shown.uniformTypeIdentifier), isVideo: asset.mediaType == .video)
        case .backup(let photo):
            guard photo.isOwn, let details = try? await Account.shared.openSession()?.file(id: photo.fileID) else { return false }
            return isSupported(UTType(mimeType: details.mime), isVideo: photo.isVideo)
        }
    }

    private static func isSupported(_ type: UTType?, isVideo: Bool) -> Bool {
        guard let type else { return false }
        return isVideo ? type.conforms(to: .movie) : type.conforms(to: .image) && !type.conforms(to: .rawImage) && !type.conforms(to: .gif) && !type.conforms(to: .svg)
    }

    // MARK: Opening

    static func open(_ item: PhotoItem, onProgress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> EditSource {
        switch item {
        case .device(let asset): try await open(asset, onProgress)
        case .backup(let photo): try await open(photo)
        }
    }

    @concurrent
    private static func open(_ asset: PHAsset, _ onProgress: @escaping @Sendable (Double) -> Void) async throws -> EditSource {
        // The one from the list can be older than the last edit.
        guard let asset = PhotoSource.items(ids: [asset.localIdentifier]).fetch().firstObject else { throw AssetExport.Failure.gone }
        let input = try await input(asset, onProgress)
        let recipe = input.adjustmentData.flatMap { EditRecipe.decode(identifier: $0.formatIdentifier, version: $0.formatVersion, data: $0.data) }
        let isForeign = recipe == nil && asset.hasAdjustments
        if asset.mediaType == .video {
            guard let video = input.audiovisualAsset as? AVURLAsset else { throw Failure.unsupported }
            return EditSource(item: .device(asset), url: video.url, type: UTType(filenameExtension: video.url.pathExtension) ?? .quickTimeMovie, input: input, recipe: recipe ?? EditRecipe(), isForeign: isForeign, folder: nil)
        }
        guard let url = input.fullSizeImageURL, let type = UTType(filenameExtension: url.pathExtension) ?? UTType(input.uniformTypeIdentifier ?? ""), isSupported(type, isVideo: false) else { throw Failure.unsupported }
        var film: URL?
        var folder: URL?
        if let live = input.livePhoto, let part = PHAssetResource.assetResources(for: live).first(where: { $0.type == .pairedVideo || $0.type == .fullSizePairedVideo }) {
            let place = try BackupMedia.temporaryFolder()
            let target = place.appending(path: "film.mov")
            folder = place
            do {
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true
                try await PHAssetResourceManager.default().writeData(for: part, toFile: target, options: options)
                film = target
            } catch {
                try? FileManager.default.removeItem(at: place)
                throw AssetExport.failure(error)
            }
        }
        return EditSource(item: .device(asset), url: url, type: type, input: input, recipe: recipe ?? EditRecipe(), isForeign: isForeign, film: film, folder: folder)
    }

    /// What was set in this app, or `nil`.
    @concurrent
    static func recipe(of asset: PHAsset) async -> EditRecipe? {
        guard asset.hasAdjustments, let edit = try? await input(asset, { _ in }).adjustmentData else { return nil }
        return EditRecipe.decode(identifier: edit.formatIdentifier, version: edit.formatVersion, data: edit.data)
    }

    private static func input(_ asset: PHAsset, _ onProgress: @escaping @Sendable (Double) -> Void) async throws -> PHContentEditingInput {
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = true
        options.canHandleAdjustmentData = { EditRecipe.decode(identifier: $0.formatIdentifier, version: $0.formatVersion, data: $0.data) != nil }
        options.progressHandler = { progress, _ in onProgress(progress) }
        let box = InputRequest(asset)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let id = asset.requestContentEditingInput(with: options) { input, info in
                    let isCancelled = info[PHContentEditingInputCancelledKey] as? Bool == true
                    let error = info[PHContentEditingInputErrorKey] as? any Error
                    if let input {
                        nonisolated(unsafe) let input = input
                        continuation.resume(returning: input)
                    } else {
                        continuation.resume(throwing: isCancelled ? CancellationError() : AssetExport.failure(error ?? AssetExport.Failure.notDownloaded))
                    }
                }
                box.set(id)
            }
        } onCancel: { box.cancel() }
    }

    @concurrent
    private static func open(_ photo: BackupPhoto) async throws -> EditSource {
        guard let session = await Account.shared.openSession() else { throw ClientError.Unauthorized }
        let details = try await session.file(id: photo.fileID)
        guard details.isOwn else { throw ClientError.Forbidden }
        guard let kept = details.savedEdit else { return try await download(photo, details, session) }
        // The chosen moment of a film cannot be found again here, only the photo is loaded.
        if let recipe = EditRecipe.read(kept: kept.data), recipe.film.keyTime == nil, let original = kept.originalFileId {
            do {
                return try await download(photo, try await session.file(id: original), session, recipe: recipe)
            } catch ClientError.NotFound {
                // Deleted for good in the meantime.
            } catch Failure.unsupported {}
        }
        return try await download(photo, details, session, isFinished: true)
    }

    private static func download(_ photo: BackupPhoto, _ details: FileDetails, _ session: PhotoSession, recipe: EditRecipe = EditRecipe(), isFinished: Bool = false) async throws -> EditSource {
        guard let type = UTType(mimeType: details.mime), isSupported(type, isVideo: photo.isVideo) else { throw Failure.unsupported }
        guard BackupFiles.hasRoom(for: (details.originalBytes ?? 0) * 2) else { throw AssetExport.Failure.deviceFull }
        let folder = try BackupMedia.temporaryFolder()
        do {
            let target = folder.appending(path: "original").appendingPathExtension(type.preferredFilenameExtension ?? "")
            try await session.downloadOriginal(fileId: details.id, destination: target.path, withLocation: true, listener: nil)
            return EditSource(item: .backup(photo), url: target, type: type, input: nil, recipe: recipe, isForeign: false, base: details.id, isFinished: isFinished, folder: folder)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}

/// Connects the request with the cancellation of its task.
private nonisolated final class InputRequest: @unchecked Sendable {
    private let asset: PHAsset
    private let lock = NSLock()
    private var id: PHContentEditingInputRequestID?
    private var isCancelled = false

    init(_ asset: PHAsset) { self.asset = asset }

    func set(_ id: PHContentEditingInputRequestID) {
        let isLate = lock.withLock { self.id = id; return isCancelled }
        if isLate { asset.cancelContentEditingInputRequest(id) }
    }

    func cancel() {
        let id = lock.withLock { isCancelled = true; return self.id }
        if let id { asset.cancelContentEditingInputRequest(id) }
    }
}
