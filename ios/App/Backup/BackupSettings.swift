import Foundation

nonisolated struct BackupSettings: Codable, Equatable, Sendable {
    /// Off until the recovery key was checked and the person started the backup.
    var isOn = false
    /// `nil` means the whole library.
    var albums: Set<String>?
    var photos = true
    var videos = true
    var screenshots = true
    var usesCellular = false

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
