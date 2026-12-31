import PhotoClient
import Photos

/// Copies one photo out of the library and hands all its files to the upload queue.
nonisolated enum PhotoQueueing {
    private struct Piece {
        let part: AssetPart?
        let file: ExportedFile
        var video: ExportedFile?
        var videoPart: AssetPart?
    }

    /// `isLeftOut` means that it is saved, but not in a shared album, because it could tell its place.
    @concurrent
    static func queue(_ id: String, albums: [String] = [], known: [String: String], in session: PhotoSession) async throws -> (entry: BackupLedger.Entry, isLeftOut: Bool) {
        guard let asset = PhotoSource.items(ids: [id]).fetch().firstObject else { throw AssetExport.Failure.gone }
        let signature = await AssetExport.signature(of: asset)
        let resources = AssetExport.resources(of: asset)
        if AssetExport.lacksEdit(asset, resources.map(\.resource)) { throw AssetExport.Failure.notDownloaded }
        guard resources.first?.part == nil, !resources.isEmpty else { throw AssetExport.Failure.unreadable }

        // Everything first, so that no half of a Live Photo is sent alone.
        var exported: [ExportedFile] = []
        var pieces: [Piece] = []
        do {
            for (part, resource) in resources {
                try Task.checkCancellation()
                let file = try await AssetExport.export(resource, into: BackupFiles.exports)
                exported.append(file)
                if part == .video || part == .originalVideo, let last = pieces.indices.last {
                    pieces[last].video = file
                    pieces[last].videoPart = part
                } else {
                    pieces.append(Piece(part: part, file: file))
                }
            }
            var names: [String] = []
            var stills: [String] = []
            var isLeftOut = false
            for piece in pieces {
                let name = piece.part?.name(of: id) ?? id
                let ids = piece.video == nil ? nil : (photo: try session.newId(), video: try session.newId())
                let still = try await send(piece.file, name: name, albums: piece.part == nil ? albums : [], fileID: ids?.photo, partner: ids?.video, asset, session)
                names.append(name)
                stills.append(still.id)
                if piece.part == nil { isLeftOut = still.isLeftOut }
                if let video = piece.video, let ids, let videoName = piece.videoPart?.name(of: id) {
                    _ = try await send(video, name: videoName, albums: [], fileID: ids.video, partner: still.id, asset, session)
                    names.append(videoName)
                }
            }
            if let before = known[id], !stills.contains(before) { stills.append(before) }
            try await arrange(stills, in: session)
            await EditSwaps.note(stills[0], instead: Array(stills.dropFirst()))
            if let index = pieces.firstIndex(where: { $0.part == .original }), stills[index] != stills[0] { try await keepEdit(of: asset, on: stills[0], original: stills[index], session) }
            return (BackupLedger.Entry(id: id, signature: signature, modified: asset.modificationDate, names: names), isLeftOut)
        } catch {
            // Files that were already queued are found again by their content.
            let queued = Set((try? await session.uploads().compactMap(\.localId)) ?? [])
            if !resources.contains(where: { queued.contains($0.part?.name(of: id) ?? id) }) {
                for file in exported { try? FileManager.default.removeItem(at: file.url) }
            }
            throw AssetExport.failure(error)
        }
    }

    /// With it the sliders can be opened again when the photo is only in the backup.
    private static func keepEdit(of asset: PHAsset, on file: String, original: String, _ session: PhotoSession) async throws {
        guard let text = try? await EditSource.recipe(of: asset)?.kept() else { return }
        do {
            try await session.setSavedEdit(fileId: file, edit: SavedEdit(data: text, originalFileId: original))
        } catch ClientError.InvalidInput {
            // A drawing can be too large. The photo itself is complete without it.
        }
    }

    /// Copies the file again after the system removed the first copy.
    @concurrent
    static func renew(_ upload: UploadStatus, in session: PhotoSession) async throws {
        guard let name = upload.localId,
              let asset = PhotoSource.items(ids: [AssetPart.photo(of: name)]).fetch().firstObject,
              let resource = AssetExport.resources(of: asset).first(where: { $0.part == AssetPart.part(of: name) })?.resource
        else { throw AssetExport.Failure.gone }
        let file = try await AssetExport.export(resource, into: BackupFiles.exports)
        do {
            try await session.replaceUploadSource(fileId: upload.fileId, path: file.url.path, deleteWhenDone: true)
        } catch {
            try? FileManager.default.removeItem(at: file.url)
            throw error
        }
    }

    /// An edited photo is kept in both versions. In the backup they form a stack that shows the edited one.
    /// The shots of a burst form one, too, and the versions of its shots belong to it.
    static func arrange(_ files: [String], as source: StackSource = .manual, in session: PhotoSession) async throws {
        guard let shown = files.first else { return }
        let stacks = try await session.stacks().filter { $0.source != .similar }
        if let stack = stacks.first(where: { $0.fileIds.contains(shown) }), Set(files).isSubset(of: stack.fileIds) {
            if stack.bestFileId != shown { try await session.setBestInStack(stackId: stack.id, fileId: shown) }
            return
        }
        let related = stacks.filter { !Set($0.fileIds).isDisjoint(with: files) }
        let members = Set(files + related.flatMap(\.fileIds))
        if members.count > 1 { _ = try await session.createStack(fileIds: members.sorted(), bestFileId: shown, source: related.contains { $0.source == .burst } ? .burst : source) }
    }

    private static func send(_ file: ExportedFile, name: String, albums: [String], fileID: String?, partner: String?, _ asset: PHAsset, _ session: PhotoSession) async throws -> (id: String, isLeftOut: Bool) {
        let place = asset.location.flatMap { place -> Location? in
            guard CLLocationCoordinate2DIsValid(place.coordinate) else { return nil }
            return Location(lat: place.coordinate.latitude, lon: place.coordinate.longitude, alt: place.verticalAccuracy > 0 ? place.altitude : nil, place: nil)
        }
        let request = UploadRequest(
            path: file.url.path, deleteWhenDone: true, name: file.name, mime: file.mime, kind: file.isVideo ? .video : .photo,
            takenAt: (asset.creationDate ?? asset.modificationDate ?? .now).milliseconds, tzOffsetMin: file.offsetMinutes,
            width: UInt32(clamping: file.width > 0 ? file.width : asset.pixelWidth), height: UInt32(clamping: file.height > 0 ? file.height : asset.pixelHeight), durationMs: file.milliseconds,
            camera: file.camera, location: place, tiny: file.tiny, thumbnail: file.thumbnail, preview: file.preview,
            albumIds: albums, fileId: fileID, livePartnerId: partner, localId: name)
        return switch try await session.queue(request) {
        case .upload(let id, let isLeftOut), .alreadyThere(let id, let isLeftOut): (id, isLeftOut)
        }
    }
}

nonisolated extension PhotoSession {
    /// The original counts. It is saved with a plain picture when the client does not take the small ones.
    func queue(_ request: UploadRequest) async throws -> Queued {
        do {
            return try await queueUpload(request: request)
        } catch ClientError.InvalidInput(field: "picture") {
            var request = request
            request.thumbnail = AssetExport.plainPicture
            request.preview = nil
            request.tiny = nil
            return try await queueUpload(request: request)
        }
    }
}
