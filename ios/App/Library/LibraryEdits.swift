import Photos

/// Every write to the photo library. Nonisolated because PhotoKit runs the change blocks on its own queue.
nonisolated enum LibraryEdits {
    static func setFavorite(_ isFavorite: Bool, for assets: [PHAsset]) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            for asset in assets where asset.canPerform(.properties) {
                PHAssetChangeRequest(for: asset).isFavorite = isFavorite
            }
        }
    }

    static func setDate(_ date: Date, for asset: PHAsset) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).creationDate = date
        }
    }

    /// iOS asks for confirmation and keeps the photos in "Recently Deleted" for 30 days.
    /// Returns `false` when the person cancels.
    static func delete(_ assets: [PHAsset]) async throws -> Bool {
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets as NSArray)
            }
            return true
        } catch let error as PHPhotosError where error.code == .userCancelled {
            return false
        }
    }

    static func createAlbum(named title: String, with assets: [PHAsset] = []) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            if !assets.isEmpty { request.addAssets(assets as NSArray) }
        }
    }

    static func add(_ assets: [PHAsset], toAlbum id: String) async throws {
        try await change(album: id) { $0.addAssets(assets as NSArray) }
    }

    static func remove(_ assets: [PHAsset], fromAlbum id: String) async throws {
        try await change(album: id) { $0.removeAssets(assets as NSArray) }
    }

    static func rename(album id: String, to title: String) async throws {
        try await change(album: id) { $0.title = title }
    }

    static func deleteAlbum(_ id: String) async throws {
        guard let album = PhotoSource.album(id) else { throw LibraryError.albumMissing }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCollectionChangeRequest.deleteAssetCollections([album] as NSArray)
            }
        } catch let error as PHPhotosError where error.code == .userCancelled {
            return
        }
    }

    private static func change(album id: String, _ edit: @escaping @Sendable (PHAssetCollectionChangeRequest) -> Void) async throws {
        guard let album = PhotoSource.album(id) else { throw LibraryError.albumMissing }
        try await PHPhotoLibrary.shared().performChanges {
            guard let request = PHAssetCollectionChangeRequest(for: album) else { return }
            edit(request)
        }
    }
}

nonisolated enum LibraryError: LocalizedError {
    case albumMissing
    case exportFailed
    case locationNotRemovable

    var errorDescription: String? {
        switch self {
        case .albumMissing: String(localized: "Dieses Album gibt es nicht mehr.")
        case .exportFailed: String(localized: "Ein Foto konnte nicht vorbereitet werden. Prüfe deine Internetverbindung, falls es nur in iCloud liegt.")
        case .locationNotRemovable: String(localized: "Der Aufnahmeort ließ sich nicht sicher entfernen. Deshalb wird die Datei nicht geteilt.")
        }
    }
}
