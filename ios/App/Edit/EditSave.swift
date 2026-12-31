import AVFoundation
import PhotoClient
import Photos
import UniformTypeIdentifiers

/// Stores the finished version next to the original, in the photo library or in the backup.
enum EditSave {
    enum Outcome {
        case saved
        /// The old version is still in albums others may see.
        case stillShared(albums: Int)
        /// In the queue, the server did not answer.
        case waiting
    }

    typealias Progress = @Sendable (Double) -> Void

    static func save(_ recipe: EditRecipe, _ source: EditSource, onProgress: @escaping Progress) async throws -> Outcome {
        switch source.item {
        case .device(let asset):
            let output = try await render(recipe, source, onProgress)
            guard try await commit([(asset, output)]) else { throw CancellationError() }
            return await afterwards(asset)
        case .backup(let photo): return try await saveInBackup(recipe, source, photo, onProgress)
        }
    }

    /// Albums with other people in which the edited file takes the place of the old one.
    static func sharedAlbums(_ item: PhotoItem) async -> Int {
        let account = Account.shared
        guard let session = account.session, let file = account.fileID(item), let albums = try? await session.file(id: file).albumIds else { return 0 }
        return (account.snapshot?.albums ?? []).count { $0.isShared && albums.contains($0.id) }
    }

    // MARK: Photo library

    /// Whether the film of a Live Photo stays. A covered face would move out from under its cover, so then only the photo is kept.
    nonisolated static func keepsFilm(_ recipe: EditRecipe) -> Bool { !recipe.film.isStill && recipe.film.keyTime == nil && recipe.covers.isEmpty }

    @concurrent
    nonisolated static func render(_ recipe: EditRecipe, _ source: EditSource, _ onProgress: @escaping Progress = { _ in }) async throws -> PHContentEditingOutput {
        guard let input = source.input else { throw EditRender.Failure.unreadable }
        let output = PHContentEditingOutput(contentEditingInput: input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: EditRecipe.identifier, formatVersion: EditRecipe.version, data: try recipe.encoded())
        do {
            if source.item.isVideo {
                try await EditVideo.write(recipe, from: source.url, to: try output.renderedContentURL(for: .quickTimeMovie), onProgress: onProgress)
            } else if source.isLive, keepsFilm(recipe) {
                guard let context = PHLivePhotoEditingContext(livePhotoEditingInput: input) else { throw EditRender.Failure.unreadable }
                let ink = EditInk()
                context.frameProcessor = { frame, _ in EditRender.apply(recipe, to: frame.image.atZero, ink: ink) }
                try await context.saveLivePhoto(to: output)
            } else {
                let type: UTType = source.type.conforms(to: .heic) && output.supportedRenderedContentTypes.contains(.heic) ? .heic : .jpeg
                try await picture(recipe, source).write(recipe, to: try output.renderedContentURL(for: type), as: type)
            }
        } catch {
            throw failure(error)
        }
        return output
    }

    /// The photo itself, or the chosen moment of its film.
    @concurrent
    nonisolated static func picture(_ recipe: EditRecipe, _ source: EditSource) async throws -> EditPicture {
        let picture = try EditPicture(source.url)
        guard let film = source.film, let time = recipe.film.keyTime else { return picture }
        return EditPicture(CIImage(cgImage: try await EditVideo.picture(of: AVURLAsset(url: film), at: time)), like: picture)
    }

    /// `false` when the person says no to iOS, which asks before an app changes photos.
    nonisolated static func commit(_ changes: [(asset: PHAsset, output: PHContentEditingOutput)]) async throws -> Bool {
        do {
            nonisolated(unsafe) let changes = changes
            try await PHPhotoLibrary.shared().performChanges {
                for change in changes { PHAssetChangeRequest(for: change.asset).contentEditingOutput = change.output }
            }
            return true
        } catch let error as PHPhotosError where error.code == .userCancelled {
            return false
        }
    }

    /// Everything as the camera took it. All its files have to be on this device before.
    static func revert(_ asset: PHAsset) async throws -> Outcome {
        try await restore(asset)
        return await afterwards(asset)
    }

    /// Nonisolated, because PhotoKit runs these blocks on its own queue.
    @concurrent
    nonisolated private static func restore(_ asset: PHAsset) async throws {
        for resource in PHAssetResource.assetResources(for: asset) where [.photo, .video, .pairedVideo, .alternatePhoto].contains(resource.type) {
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                PHAssetResourceManager.default().requestData(for: resource, options: options) { _ in } completionHandler: { error in
                    if let error { continuation.resume(throwing: AssetExport.failure(error)) } else { continuation.resume() }
                }
            }
        }
        do {
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: asset).revertAssetContentToOriginal() }
        } catch let error as PHPhotosError where error.code == .userCancelled {
            throw CancellationError()
        }
    }

    static func afterwards(_ asset: PHAsset) async -> Outcome {
        MemoryPictures.remove([.device(asset)])
        let account = Account.shared
        guard let session = account.session, let old = account.fileID(.device(asset)), let fresh = PhotoSource.items(ids: [asset.localIdentifier]).fetch().firstObject else { return .saved }
        // Outside of albums the usual backup is early enough.
        guard let albums = try? await session.file(id: old).albumIds, !albums.isEmpty else { return .saved }
        do {
            try await account.engine.saveNow([fresh], albums: [])
            if await EditSwaps.run(session) == 0 {
                await account.changed()
                return .saved
            }
        } catch {
            // The swap stays noted. It is done as soon as the new version has arrived.
        }
        return .stillShared(albums: albums.count)
    }

    // MARK: Backup

    /// A file cannot be replaced there. The new version becomes a file of its own that is shown for the whole stack.
    private static func saveInBackup(_ recipe: EditRecipe, _ source: EditSource, _ photo: BackupPhoto, _ onProgress: @escaping Progress) async throws -> Outcome {
        let account = Account.shared
        let session = try account.signedIn()
        let base = source.base ?? photo.fileID
        if recipe.isEmpty, base != photo.fileID { return try await revert(photo, to: base) }
        let details = try await session.file(id: photo.fileID)
        let edit = try kept(recipe, in: session).map { SavedEdit(data: $0, originalFileId: base) }
        let type: UTType = photo.isVideo ? .quickTimeMovie : source.type.conforms(to: .heic) ? .heic : .jpeg
        let url = BackupFiles.exports.appending(path: UUID().uuidString).appendingPathExtension(type.preferredFilenameExtension ?? "")
        let id: String
        do {
            do {
                if photo.isVideo { try await EditVideo.write(recipe, from: source.url, to: url, onProgress: onProgress) } else { try await picture(recipe, source).write(recipe, to: url, as: type) }
            } catch { throw failure(error) }
            let stem = URL(filePath: details.name).deletingPathExtension().lastPathComponent
            let file = try await AssetExport.describe(url, name: "\(stem).\(type.preferredFilenameExtension ?? "")", type: type)
            let request = UploadRequest(
                path: url.path, deleteWhenDone: true, name: file.name, mime: file.mime, kind: details.kind, takenAt: details.takenAt, tzOffsetMin: details.tzOffsetMin,
                width: UInt32(clamping: file.width), height: UInt32(clamping: file.height), durationMs: file.milliseconds, camera: details.camera, location: details.location,
                tiny: file.tiny, thumbnail: file.thumbnail, preview: file.preview, caption: details.caption, savedEdit: edit)
            switch try await session.queue(request) {
            case .upload(let new, _): id = new
            case .alreadyThere(let new, _):
                id = new
                if new != photo.fileID, new != base { try await session.setSavedEdit(fileId: new, edit: edit) }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        guard id != photo.fileID else { return .saved }
        try await PhotoQueueing.arrange([id, photo.fileID], in: session)
        EditSwaps.note(id, instead: [photo.fileID])
        if details.isFavorite { try await session.setFavorite(fileIds: [id], isFavorite: true) }
        if details.isArchived { try await session.setArchived(fileIds: [id], isArchived: true) }
        do { _ = try await session.runUploads(listener: nil) } catch ClientError.Network, ClientError.RateLimited {
            await account.changed()
            return details.albumIds.isEmpty ? .waiting : .stillShared(albums: details.albumIds.count)
        }
        if let stuck = try await session.uploads().first(where: { $0.fileId == id && $0.state == .blocked }) {
            // Nothing of it stays behind, the photo is as it was.
            try await session.cancelUpload(fileId: id)
            EditSwaps.forget(id)
            try await PhotoQueueing.arrange([photo.fileID, id], in: session)
            throw stuck.error == "quota_exceeded" ? ClientError.QuotaExceeded : ClientError.Conflict
        }
        let open = await EditSwaps.run(session)
        await account.changed()
        return open == 0 ? .saved : .stillShared(albums: details.albumIds.count)
    }

    /// `nil` when a drawing makes it too large. Without its drawing it would not be what the person made.
    private static func kept(_ recipe: EditRecipe, in session: PhotoSession) throws -> String? {
        let text = try recipe.kept()
        return text.utf8.count <= Int(session.maxSavedEditBytes()) ? text : nil
    }

    /// Whether the sliders can be opened again later. In the photo library they always can.
    static func canReopen(_ recipe: EditRecipe, _ item: PhotoItem) -> Bool {
        guard item.backup != nil, let session = Account.shared.session else { return true }
        return (try? kept(recipe, in: session)) != nil
    }

    /// The first version of a photo that is only in the backup, or `nil` when there is no other.
    static func original(of photo: BackupPhoto) async -> String? {
        guard let session = Account.shared.session else { return nil }
        // An edit can start from an earlier edit.
        var (first, seen): (String?, Set<String>) = (nil, [photo.fileID])
        while let next = try? await session.file(id: first ?? photo.fileID).savedEdit?.originalFileId, seen.insert(next).inserted { first = next }
        if let first { return first }
        guard let stack = photo.stackID, let files = try? await session.stacks().first(where: { $0.id == stack && $0.source == .manual })?.fileIds else { return nil }
        let names = Account.shared.snapshot?.names.saved ?? [:]
        if let known = names.first(where: { AssetPart.part(of: $0.key) == .original && files.contains($0.value) })?.value { return known == photo.fileID ? nil : known }
        var oldest: FileDetails?
        for file in files { if let details = try? await session.file(id: file), details.trashedAt == nil, oldest.map({ details.uploadedAt < $0.uploadedAt }) ?? true { oldest = details } }
        return oldest?.id == photo.fileID ? nil : oldest?.id
    }

    /// Shows the first version again. The edited one goes into the trash for 30 days.
    static func revert(_ photo: BackupPhoto, to original: String) async throws -> Outcome {
        let account = Account.shared
        let session = try account.signedIn()
        let albums = try await session.file(id: photo.fileID).albumIds
        if try await session.file(id: original).trashedAt != nil { _ = try await session.restoreFromTrash(fileIds: [original]) }
        try await PhotoQueueing.arrange([original, photo.fileID], in: session)
        EditSwaps.note(original, instead: [photo.fileID])
        let open = await EditSwaps.run(session)
        if photo.isFavorite { try await session.setFavorite(fileIds: [original], isFavorite: true) }
        if open == 0 { try await session.trash(fileIds: [photo.fileID]) }
        await account.changed()
        return open == 0 ? .saved : .stillShared(albums: albums.count)
    }

    nonisolated static func failure(_ error: any Error) -> any Error {
        if error is CancellationError || error is EditSource.Failure { return error }
        if error is EditRender.Failure { return CannotFinish() }
        let known = AssetExport.failure(error)
        if case AssetExport.Failure.deviceFull = known { return known }
        return CannotFinish()
    }

    private nonisolated struct CannotFinish: LocalizedError {
        var errorDescription: String? { String(localized: "Die Bearbeitung ließ sich nicht fertigstellen. Dein Original ist unverändert.") }
    }
}
