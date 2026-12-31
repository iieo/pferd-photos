import PhotoClient
import Photos

/// Changes together with the way back. Only what still is as it was left gets changed again.
enum Undoing {
    private static var changedMeanwhile: String { String(localized: "Einiges hat sich inzwischen geändert und bleibt, wie es ist.") }

    struct ChangedMeanwhile: LocalizedError {
        var errorDescription: String? { String(localized: "Das Album hat sich inzwischen geändert. Es bleibt, wie es ist.") }
    }

    // MARK: Photos

    static func setFavorite(_ items: [PhotoItem], _ isFavorite: Bool) async throws -> Receipts.Undo {
        let changed = items.filter { $0.isFavorite != isFavorite }
        func set(_ files: [String], _ assets: [PHAsset], _ isOn: Bool) async throws {
            if !files.isEmpty { try await Account.shared.setFavorite(files, isOn) }
            if !assets.isEmpty { try await LibraryEdits.setFavorite(isOn, for: assets) }
        }
        let files = changed.compactMap(\.backup?.fileID), assets = changed.compactMap(\.asset)
        try await set(files, assets, isFavorite)
        return {
            let favorites = Account.shared.snapshot?.favorites ?? []
            let sameFiles = files.filter { favorites.contains($0) == isFavorite }
            let sameAssets = PhotoSource.items(ids: assets.map(\.localIdentifier)).fetch().allObjects.filter { $0.isFavorite == isFavorite }
            try await set(sameFiles, sameAssets, !isFavorite)
            return sameFiles.count + sameAssets.count < changed.count ? changedMeanwhile : nil
        }
    }

    static func setArchived(_ files: [String], _ isArchived: Bool) async throws -> Receipts.Undo {
        func inState(_ files: [String], _ isOn: Bool) -> [String] {
            let archived = Account.shared.snapshot?.archived ?? []
            return files.filter { archived.contains($0) == isOn }
        }
        let changed = inState(Account.shared.wholeStacks(files), !isArchived)
        try await Account.shared.setArchived(files, isArchived)
        return {
            let same = inState(changed, isArchived)
            try await Account.shared.setArchived(same, !isArchived)
            return same.count < changed.count ? changedMeanwhile : nil
        }
    }

    /// Everything a photo had is still there when it comes out of the trash, also its albums.
    static func trash(_ files: [String]) async throws -> Receipts.Undo {
        let before = Account.shared.snapshot?.trashed ?? []
        let changed = Account.shared.wholeStacks(files).filter { !before.contains($0) }
        try await Account.shared.trash(files)
        return {
            let now = Account.shared.snapshot?.trashed ?? []
            let same = changed.filter(now.contains)
            guard !same.isEmpty else { return changedMeanwhile }
            let kept = try await Account.shared.restore(same)
            return kept > 0 || same.count < changed.count ? changedMeanwhile : nil
        }
    }

    /// `nil` when there was no date before, it cannot be taken away again.
    static func setDate(_ date: Date, of item: PhotoItem) async throws -> Receipts.Undo? {
        let before = item.date
        func set(_ date: Date) async throws {
            switch item {
            case .device(let asset): try await LibraryEdits.setDate(date, for: asset)
            case .backup(let photo): try await Account.shared.setDate(date, of: photo)
            }
        }
        try await set(date)
        guard let before else { return nil }
        return {
            let now: Date? = switch item {
            case .device(let asset): PhotoSource.items(ids: [asset.localIdentifier]).fetch().firstObject?.creationDate
            case .backup(let photo): Date(milliseconds: try await Account.shared.signedIn().file(id: photo.fileID).takenAt)
            }
            guard let now, abs(now.timeIntervalSince(date)) < 1 else { return changedMeanwhile }
            try await set(before)
            return nil
        }
    }

    // MARK: Albums

    static func add(_ items: [PhotoItem], to album: Album) async throws -> (Account.AddResult, Receipts.Undo?) {
        let before = await contents(of: album)
        let new = items.filter { item in key(of: item, in: album).map { !before.contains($0) } ?? true }
        let result = try await album.add(items)
        guard result.added == .now, !new.isEmpty else { return (result, nil) }
        return (result, {
            guard current(album) != nil else { throw LibraryError.albumMissing }
            let now = await contents(of: album)
            let same = new.filter { item in key(of: item, in: album).map(now.contains) ?? false }
            if !same.isEmpty { try await album.remove(same) }
            return same.count + result.leftOut < new.count ? changedMeanwhile : nil
        })
    }

    /// `nil` when something from somebody else was among them, only they could put it back.
    static func remove(_ items: [PhotoItem], from album: Album) async throws -> Receipts.Undo? {
        try await album.remove(items)
        guard items.allSatisfy(\.isOwn), album.canAdd else { return nil }
        let people = people(in: album)
        return {
            guard let now = current(album) else { throw LibraryError.albumMissing }
            // Nobody new gets to see something without a decision.
            guard now.canAdd, Undoing.people(in: now) == people else { throw ChangedMeanwhile() }
            let inside = await contents(of: album)
            let missing = items.filter { item in key(of: item, in: album).map { !inside.contains($0) } ?? false }
            guard !missing.isEmpty else { return changedMeanwhile }
            let result = try await album.add(missing)
            return missing.count < items.count || result.leftOut > 0 || result.added != .now ? changedMeanwhile : nil
        }
    }

    static func rename(_ album: Album, to title: String) async throws -> Receipts.Undo {
        try await album.rename(to: title)
        return {
            guard let now = current(album) else { throw LibraryError.albumMissing }
            guard now.title == title else { throw ChangedMeanwhile() }
            try await album.rename(to: album.title)
            return nil
        }
    }

    private static func people(in album: Album) -> Set<String> { Set(album.people.map(\.accountId)) }

    private static func current(_ album: Album) -> Album? {
        if album.isBackup { return Account.shared.snapshot?.albums.first { $0.id == album.id } }
        guard let found = PhotoSource.album(album.id) else { return nil }
        return Album(id: album.id, title: found.localizedTitle ?? "", count: 0, cover: nil, canAdd: found.canPerform(.addContent), canEdit: album.canEdit)
    }

    private static func key(of item: PhotoItem, in album: Album) -> String? { album.isBackup ? Account.shared.fileID(item) : item.asset?.localIdentifier }

    private static func contents(of album: Album) async -> Set<String> {
        if album.isBackup { return Set(await Account.photos(of: album.source).map(\.fileID)) }
        return Set(album.source.fetch().allObjects.map(\.localIdentifier))
    }
}
