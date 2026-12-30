import Photos

/// The same changes for albums of this device and of the backup.
extension Album {
    @discardableResult
    static func create(named title: String, with items: [PhotoItem] = [], inBackup: Bool) async throws -> Account.AddResult {
        if inBackup {
            let id = try await Account.shared.createAlbum(named: title)
            return items.isEmpty ? .init() : try await Account.shared.add(items, toAlbum: id)
        }
        try await LibraryEdits.createAlbum(named: title, with: items.compactMap(\.asset))
        return .init()
    }

    func add(_ items: [PhotoItem]) async throws -> Account.AddResult {
        if isBackup { return try await Account.shared.add(items, toAlbum: id) }
        try await LibraryEdits.add(items.compactMap(\.asset), toAlbum: id)
        return .init()
    }

    func remove(_ items: [PhotoItem]) async throws {
        if isBackup { try await Account.shared.remove(items, fromAlbum: id) } else { try await LibraryEdits.remove(items.compactMap(\.asset), fromAlbum: id) }
    }

    func rename(to title: String) async throws {
        if isBackup { try await Account.shared.renameAlbum(id, to: title) } else { try await LibraryEdits.rename(album: id, to: title) }
    }

    /// Returns `false` when the person cancels.
    func delete() async throws -> Bool {
        if isBackup {
            try await Account.shared.deleteAlbum(id)
            return true
        }
        try await LibraryEdits.deleteAlbum(id)
        return PhotoSource.album(id) == nil
    }
}
