import CryptoKit
import Foundation
import Synchronization

/// What is locked on this device. Encrypted, because a backup of the device contains the file as well.
nonisolated struct LockFile: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        /// For the case that the album itself is out of reach.
        var title: String
        var isBackup: Bool
        /// What was inside when it was last looked at, as `PhotoItem.id`.
        var photos: Set<String> = []
    }

    /// Where the key of the file comes from.
    struct KeySource: Sendable {
        /// `nil` when there is none. Throws when nobody can tell at the moment.
        var read: @Sendable () throws -> Data?
        var save: @Sendable (Data) throws -> Void

        static let keychain = KeySource(read: { try Keychain.read(.locks) }, save: { try Keychain.save($0, as: .locks) })
    }

    var isOn = false
    var minutes = 0
    var albums: [String: Entry] = [:]
    /// Exists but cannot be read, as before the first unlock after a restart. The app then stays closed.
    var isUnreadable = false
    /// Waiting does not help either: damaged, or restored on a device that did not get the key.
    var isLost = false

    private enum CodingKeys: String, CodingKey { case isOn, minutes, albums }
    private struct Lost: Error {}

    private static let known = Mutex<LockFile?>(nil)
    private static let mark = Data("LOCK1".utf8)
    static let place = URL.applicationSupportDirectory.appending(path: "Lock.json")

    static var current: LockFile {
        known.withLock { known in
            if let known, !known.isUnreadable { return known }
            let read = load()
            known = read
            return read
        }
    }

    static func load(from place: URL = place, key: KeySource = .keychain) -> LockFile {
        do {
            let data = try Data(contentsOf: place)
            if data.starts(with: mark) { return try open(data.dropFirst(mark.count), key) }
            guard let file = try? JSONDecoder().decode(LockFile.self, from: data) else { throw Lost() }
            // From before it was encrypted. If this fails, the next start tries again.
            try? file.save(to: place, key: key)
            return file
        } catch CocoaError.fileReadNoSuchFile { return LockFile() } catch {
            return LockFile(isOn: true, isUnreadable: true, isLost: error is Lost)
        }
    }

    private static func open(_ sealed: Data, _ source: KeySource) throws -> LockFile {
        guard let key = try source.read(), let box = try? ChaChaPoly.SealedBox(combined: sealed),
              let plain = try? ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: mark),
              let file = try? JSONDecoder().decode(LockFile.self, from: plain) else { throw Lost() }
        return file
    }

    /// Only kept when it was also written, or the next start would show what is locked.
    static func change(_ edit: (inout LockFile) -> Void) throws {
        try known.withLock { known in
            var new = known ?? load()
            // Never write over something that could not be read.
            if new.isUnreadable { new = load() }
            guard !new.isUnreadable else { throw CocoaError(.fileReadNoPermission) }
            let old = new
            edit(&new)
            if new != old { try new.save(to: place) }
            known = new
        }
    }

    /// Gives up what can never be read again. Only after the person was told and has shown the key of the device.
    static func startOver() throws {
        try known.withLock { known in
            guard load().isLost else { return }
            let new = LockFile(isOn: true)
            try new.save(to: place)
            known = new
        }
    }

    func save(to place: URL, key source: KeySource = .keychain) throws {
        var key = try source.read()
        if key == nil {
            let new = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            try source.save(new)
            key = new
        }
        guard let key else { return }
        let sealed = try ChaChaPoly.seal(try JSONEncoder().encode(self), using: SymmetricKey(data: key), authenticating: Self.mark).combined
        try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (Self.mark + sealed).write(to: place, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
