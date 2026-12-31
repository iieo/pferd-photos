import PhotoClient
import Photos

/// Deletes only what the server confirmed, asked again right before.
enum FreeSpace {
    struct Candidates {
        var assets: [PHAsset] = []
        var bytes: Int64 = 0
    }

    /// One question to iOS and a bearable time for asking the server.
    private static let maximum = 500

    static func candidates(_ account: Account, before date: Date) async -> Candidates {
        guard let session = account.session, let safe = try? await session.safeToRemoveLocalIds() else { return Candidates() }
        let confirmed = Set(safe)
        let assets = PhotoSource.items(ids: safe.filter { !AssetPart.isPart($0) }).fetch().allObjects.reversed()
        let locked = LockedAlbums.shared.photos
        var found = Candidates()
        var sizes: [String: Int64] = [:]
        for asset in assets where (asset.creationDate ?? .distantPast) < date && !locked.contains(asset.localIdentifier) {
            guard found.assets.count < maximum, !Task.isCancelled else { break }
            guard await account.engine.isComplete(asset, safe: confirmed) else { continue }
            found.assets.append(asset)
            for name in account.engine.ledger[asset.localIdentifier]?.names ?? [] {
                guard let id = account.snapshot?.names.saved[name], let details = try? await session.file(id: id) else { continue }
                let bytes = Int64(clamping: details.originalBytes ?? 0)
                found.bytes += bytes
                sizes[asset.localIdentifier, default: 0] += bytes
            }
        }
        let whole = Set(Bursts.onlyWhole(found.assets).map(\.localIdentifier))
        for asset in found.assets where !whole.contains(asset.localIdentifier) { found.bytes -= sizes[asset.localIdentifier] ?? 0 }
        found.assets.removeAll { !whole.contains($0.localIdentifier) }
        return found
    }

    /// Returns `nil` when the person cancels the question of iOS.
    static func delete(_ assets: [PHAsset], _ account: Account, onProgress: (Int) -> Void) async throws -> Int? {
        let confirmed = try await confirmed(assets, account, onProgress: onProgress)
        guard !confirmed.isEmpty else { throw Nothing() }
        guard try await LibraryEdits.delete(confirmed) else { return nil }
        await account.reload()
        return confirmed.count
    }

    /// Photos of which every single file is on the server: both halves of a Live Photo, the edited and the original version,
    /// every shot of a burst.
    static func confirmed(_ assets: [PHAsset], _ account: Account, onProgress: (Int) -> Void = { _ in }) async throws -> [PHAsset] {
        guard let session = account.session else { throw ClientError.Unauthorized }
        try await account.sync(session)
        let names = try await BackupNames.load(session)
        let safe = Set(try await session.safeToRemoveLocalIds())
        var readable: [String] = []
        for (index, asset) in present(assets).enumerated() {
            try Task.checkCancellation()
            onProgress(index)
            guard await account.engine.isComplete(asset, safe: safe), let parts = account.engine.ledger[asset.localIdentifier]?.names, names.hasAll(parts) else { continue }
            var isThere = true
            for part in parts where isThere {
                guard let id = names.saved[part] else { isThere = false; break }
                let isVideo = AssetPart.part(of: part)?.isMovingHalf ?? false || asset.mediaType == .video
                isThere = try await isReadable(id, isVideo ? .video : .photo, session)
            }
            if isThere { readable.append(asset.localIdentifier) }
        }
        // Asking took a while. What was edited or changed on another device meanwhile stays here.
        try await account.sync(session)
        let stillSafe = Set(try await session.safeToRemoveLocalIds())
        var confirmed: [PHAsset] = []
        for asset in PhotoSource.items(ids: readable).fetch().allObjects where await account.engine.isComplete(asset, safe: stillSafe) { confirmed.append(asset) }
        return Bursts.onlyWhole(confirmed)
    }

    /// Edited or removed since the list was made.
    private static func present(_ assets: [PHAsset]) -> [PHAsset] { PhotoSource.items(ids: assets.map(\.localIdentifier)).fetch().allObjects }

    /// Loads and decrypts the beginning and the end of the original and compares its size with what was recorded.
    private static func isReadable(_ id: String, _ kind: FileKind, _ session: PhotoSession) async throws -> Bool {
        do {
            let file = try await session.file(id: id)
            guard file.kind == kind, let bytes = file.originalBytes, bytes > 0 else { return false }
            let original = try await session.openMedia(fileId: id, kind: .original)
            guard original.size() == bytes, try await original.read(offset: 0, length: 1).count == 1 else { return false }
            return try await original.read(offset: bytes - 1, length: 1).count == 1
        } catch let error as ClientError {
            switch error {
            case .Network, .RateLimited, .Unauthorized: throw error
            default: return false
            }
        }
    }

    private struct Nothing: LocalizedError {
        var errorDescription: String? { String(localized: "Der Server hat keines dieser Fotos bestätigt. Es wurde nichts gelöscht.") }
    }
}
