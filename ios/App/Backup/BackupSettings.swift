import Foundation
import Photos

nonisolated struct BackupSettings: Codable, Equatable, Sendable {
    /// Off until the recovery key was checked and the person started the backup.
    var isOn = false
    /// `nil` means the whole library. With an empty set nothing is saved.
    var albums: Set<String>?
    /// What was chosen before "all photos", so that going back does not start from nothing. Optional, or older settings could not be read.
    private(set) var formerAlbums: Set<String>?
    var photos = true
    var videos = true
    var screenshots = true
    var usesCellular = false

    /// Stands for the favorites, whose own identifier Apple does not promise to keep.
    static let favorites = "favorites"

    init(albums: Set<String>? = nil) { self.albums = albums }

    var savesNothing: Bool { albums?.isEmpty == true || !(photos || videos || screenshots) }
    var savesEveryKind: Bool { photos && videos && screenshots }

    mutating func saveAlbumsOnly(_ isOn: Bool) {
        guard isOn != (albums != nil) else { return }
        if isOn { albums = formerAlbums ?? [] } else { (formerAlbums, albums) = (albums, nil) }
    }

    /// Whether something that was wanted before may not be wanted anymore.
    func leavesOutMore(than old: BackupSettings) -> Bool {
        if old.photos && !photos || old.videos && !videos || old.screenshots && !screenshots { return true }
        guard let albums else { return false }
        return old.albums.map { !$0.isSubset(of: albums) } ?? true
    }

    /// `nil` when the album is gone, or the app may only see chosen photos.
    static func collection(_ id: String) -> PHAssetCollection? {
        guard id == favorites else { return PhotoSource.album(id) }
        return PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumFavorites, options: nil).firstObject
    }

    private static let key = "backupSettings"
    /// Whether the person has shown that the recovery words are written down.
    static let recoveryKey = "recoveryChecked"
    /// What the person still has to read, see `AccountNotice`.
    static let noticesKey = "accountNotices"

    static let leftOutKey = "leftOutOfAlbums"

    static func load() -> BackupSettings {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? BackupSettings()
    }

    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key) }

    static func forget() {
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: recoveryKey)
        UserDefaults.standard.removeObject(forKey: noticesKey)
        UserDefaults.standard.removeObject(forKey: leftOutKey)
        UserDefaults.standard.removeObject(forKey: SyncNews.key)
        UserDefaults.standard.removeObject(forKey: BackgroundNote.key)
    }
}

/// What the server reports a single time and the person still has to read.
nonisolated struct SyncNews: Codable, Equatable, Sendable {
    struct Count: Codable, Equatable, Sendable {
        var files = 0
        var albums = 0
        var isEmpty: Bool { files + albums == 0 }

        mutating func add(_ files: UInt32, _ albums: UInt32) {
            self.files += Int(files)
            self.albums += Int(albums)
        }
    }

    static let key = "syncNews"
    /// Gone from the server although nobody deleted them.
    var lost = Count()
    /// Deleted for good, and the server has them again.
    var returned = Count()

    static func load() -> SyncNews { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? SyncNews() }

    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key) }
}
