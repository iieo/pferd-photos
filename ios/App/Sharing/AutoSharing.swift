import Foundation
import Observation
import PhotoClient
import Photos

/// Puts new photos of chosen folders or days into an album. Only this device knows the rules, and only what the backup has
/// saved already is shared.
@Observable
final class AutoSharing {
    static let shared = AutoSharing()

    nonisolated enum Choice: Codable, Hashable, Sendable {
        case folders(Set<String>)
        case days(from: Date, to: Date)
    }

    nonisolated struct Rule: Codable, Equatable, Sendable {
        let album: String
        let choice: Choice
        /// Shared once, there from the start or in a locked album at some time. A photo somebody takes out of the album does not
        /// come back, and one that was locked never comes by itself.
        var handled: Set<String>
    }

    private(set) var rules: [Rule] = []
    @ObservationIgnored private var wasRead = false
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private let file: URL

    init(file: URL = BackupFiles.data.appending(path: "autoshare.json")) {
        self.file = file
        read()
    }

    /// Before the first unlock after a restart the file is there and cannot be read.
    private func read() {
        guard !wasRead else { return }
        do {
            let data = try Data(contentsOf: file)
            (rules, wasRead) = ((try? JSONDecoder().decode([Rule].self, from: data)) ?? [], true)
        } catch CocoaError.fileReadNoSuchFile { wasRead = true } catch {}
    }

    func rule(for album: String) -> Rule? { rules.first { $0.album == album } }

    func turnOn(_ choice: Choice, for album: String, withExisting: Bool) async throws {
        read()
        let handled = withExisting ? [] : await Self.photos(choice)
        rules.removeAll { $0.album == album }
        rules.append(Rule(album: album, choice: choice, handled: handled))
        do { try save() } catch {
            // Without a file the next start would not know what was there before.
            rules.removeAll { $0.album == album }
            throw error
        }
        await run()
    }

    func turnOff(_ album: String) throws {
        read()
        rules.removeAll { $0.album == album }
        try save()
    }

    func forget() {
        (rules, wasRead) = ([], true)
        try? FileManager.default.removeItem(at: file)
    }

    /// Before a lock ends. Its photos must not get into an album by themselves only because of that.
    func leaveOut(_ photos: Set<String>) throws {
        read()
        let own = photos.filter { !LockedPhotos.isFile($0) }
        let before = rules
        for index in rules.indices { rules[index].handled.formUnion(own) }
        guard !wasRead || rules != before else { return }
        do { try save() } catch {
            rules = before
            throw error
        }
    }

    func run() async {
        read()
        let account = Account.shared
        guard !isRunning, !rules.isEmpty, let session = account.session, let now = account.snapshot else { return }
        isRunning = true
        defer { isRunning = false }
        // Looked at again, a new photo may have come into a locked album since. In doubt nothing is shared.
        guard await LockedAlbums.shared.refresh(now) else { return }
        var hasShared = false
        for rule in rules {
            guard let snapshot = account.snapshot else { return }
            guard let album = snapshot.albums.first(where: { $0.id == rule.album }) else {
                try? turnOff(rule.album)
                continue
            }
            guard album.canAdd, album.hold == nil else { continue }
            let found = await Self.photos(rule.choice).subtracting(rule.handled)
            var sorted = Self.sort(found, saved: snapshot.names.saved, locked: LockedAlbums.shared.photos)
            note(sorted.locked, for: rule)
            sorted.open = sorted.open.filter { !snapshot.archived.contains($0.value) && !snapshot.trashed.contains($0.value) }
            guard let shared = try? await add(sorted.open, to: rule.album, session), !shared.isEmpty else { continue }
            hasShared = true
            note(shared, for: rule)
        }
        if hasShared { await account.reload() }
    }

    /// Returns what was really shared.
    private func add(_ photos: [String: String], to album: String, _ session: PhotoSession) async throws -> Set<String> {
        var unsafe = 0
        for leavesOutUnsafe in [false, true] {
            // Something can be locked at any time, so this is asked right before it is sent.
            let open = Self.sort(Set(photos.keys), saved: photos, locked: LockedAlbums.shared.photos).open
            guard !open.isEmpty else { return [] }
            do {
                _ = try await session.addToAlbum(id: album, fileIds: Array(open.values), leaveOutUnsafe: leavesOutUnsafe)
                if unsafe > 0 { Account.shared.setLeftOut(Account.shared.leftOutCount + unsafe) }
                return Set(open.keys)
            } catch ClientError.LocationNotRemoved(let count) where !leavesOutUnsafe { unsafe = Int(count) }
        }
        return []
    }

    private func note(_ photos: Set<String>, for rule: Rule) {
        // Turned off or changed while the photos were on their way.
        guard !photos.isEmpty, let index = rules.firstIndex(where: { $0.album == rule.album && $0.choice == rule.choice }) else { return }
        rules[index].handled.formUnion(photos)
        try? save()
    }

    /// What may be shared, with its file in the backup, and what is locked. What is not saved yet is in neither, unless it is locked.
    nonisolated static func sort(_ photos: Set<String>, saved: [String: String], locked: Set<String>) -> (open: [String: String], locked: Set<String>) {
        let hidden = photos.filter { photo in locked.contains(photo) || saved[photo].map { locked.contains(PhotoItem.backupPrefix + $0) } == true }
        return (Dictionary(uniqueKeysWithValues: photos.subtracting(hidden).compactMap { photo in saved[photo].map { (photo, $0) } }), hidden)
    }

    private func save() throws {
        // Never write over something that could not be read.
        guard wasRead else { throw CocoaError(.fileReadNoPermission) }
        guard !rules.isEmpty else {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return
        }
        try JSONEncoder().encode(rules).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Photos of this device by their identifier. Hidden ones are never among them.
    @concurrent
    nonisolated static func photos(_ choice: Choice) async -> Set<String> {
        var found = Set<String>()
        func collect(_ result: PHFetchResult<PHAsset>) { result.enumerateObjects { asset, _, _ in found.insert(asset.localIdentifier) } }
        switch choice {
        case .folders(let ids):
            for id in ids { if let folder = PhotoSource.album(id) { collect(PHAsset.fetchAssets(in: folder, options: nil)) } }
        case .days(let from, let to):
            let calendar = Calendar.current
            let options = PHFetchOptions()
            let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: to)) ?? to
            options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@", calendar.startOfDay(for: from) as NSDate, end as NSDate)
            collect(PHAsset.fetchAssets(with: options))
        }
        return found
    }
}
