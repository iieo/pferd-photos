import PhotoClient
import Photos
import SwiftUI

/// Albums that only open with the key of the device. Their photos are shown nowhere else.
@Observable
final class LockedAlbums {
    static let shared = LockedAlbums()

    private(set) var entries: [String: LockFile.Entry] = [:]
    /// All photos that must not appear outside, as `PhotoItem.id`. A photo that is on this device and in the backup is in it twice.
    private(set) var photos: Set<String> = []
    /// The app was left while one was open.
    private(set) var needsKey = false
    /// Every screen that shows an album has its own turn, so an old one cannot close it for a new one.
    private var turns: [String: Set<UUID>] = [:]
    @ObservationIgnored private var leftClosed: Set<String> = []
    @ObservationIgnored private var wasRead = false
    @ObservationIgnored private var wasLookedAt = false
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []
    /// Shows nothing until the file can be read.
    @ObservationIgnored private weak var stopped: PhotoLibrary?

    @ObservationIgnored private let load: () -> LockFile

    init(load: @escaping () -> LockFile = { LockFile.current }) {
        self.load = load
        read()
    }

    var hasOpen: Bool { !turns.isEmpty }
    /// Also while it is open.
    func isLocked(_ album: String) -> Bool { entries[album] != nil }
    func isClosed(_ album: String) -> Bool { isLocked(album) && turns[album] == nil }

    /// Whether it is known which albums are locked. Before the first unlock after a restart it is not, and `entries` is empty then.
    var isReadable: Bool { read() }

    @discardableResult
    private func read() -> Bool {
        guard !wasRead else { return true }
        let file = load()
        guard !file.isUnreadable else { return false }
        (entries, wasRead) = (file.albums, true)
        collect()
        if entries.isEmpty { goOn() }
        if let library = stopped {
            stopped = nil
            Task { await library.lockChanged() }
        }
        return true
    }

    private func goOn() {
        waiting.forEach { $0.resume() }
        waiting = []
    }

    /// Returns after the albums were looked at for the first time.
    func ready() async {
        if read(), entries.isEmpty || wasLookedAt { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// For the library, whose photos must not appear before `isReadable`.
    func whenReadable(reload library: PhotoLibrary) { stopped = library }

    // MARK: Locking

    /// The key has to be asked for before. The album stays open for the one who locks it.
    func lock(_ album: Album, in library: PhotoLibrary) async throws -> OpenAlbum {
        var entry = LockFile.Entry(title: album.title, isBackup: album.isBackup)
        // Known from the first moment, or the widget and the faces could still take them.
        entry.photos = await LockedPhotos.find(in: album.id, entry, Account.shared.snapshot, Account.shared.session)
        try LockFile.change { $0.albums[album.id] = entry }
        entries[album.id] = entry
        collect()
        let turn = OpenAlbum(album.id)
        // The widget must not wait for the next look at the library.
        MemoryPictures.empty()
        await changed(library)
        return turn
    }

    /// The key has to be asked for before.
    func unlock(_ album: String, in library: PhotoLibrary) async throws {
        if let entry = entries[album] {
            let now = await LockedPhotos.find(in: album, entry, Account.shared.snapshot, Account.shared.session)
            try AutoSharing.shared.leaveOut(entry.photos.union(now))
        }
        try LockFile.change { $0.albums[album] = nil }
        entries[album] = nil
        turns[album] = nil
        collect()
        await changed(library)
    }

    private func changed(_ library: PhotoLibrary) async {
        FacePeople.shared.lockChanged()
        await library.lockChanged()
        await FacePeople.shared.refresh()
    }

    // MARK: Opening

    fileprivate func open(_ album: String, _ turn: UUID) { turns[album, default: []].insert(turn) }

    fileprivate func close(_ album: String, _ turn: UUID) {
        guard turns[album]?.remove(turn) != nil else { return }
        if turns[album]?.isEmpty == true { turns[album] = nil }
        if turns.isEmpty { needsKey = false }
    }

    func closeAll() {
        leftClosed.formUnion(turns.keys)
        (turns, needsKey) = ([:], false)
    }

    /// Whoever has just chosen to close an album is not asked for the key again at once.
    func mayAsk(for album: String) -> Bool { leftClosed.remove(album) == nil }

    func wasLeft() { needsKey = hasOpen }
    func wasConfirmed() { needsKey = false }

    // MARK: Contents

    /// Looks into every locked album again. Called before each new look at the library.
    /// `false` as long as nobody can tell what is locked, then nothing may be shown or sent.
    func refresh(_ snapshot: BackupSnapshot?) async -> Bool {
        guard read() else { return false }
        var found: [String: Set<String>] = [:]
        for (id, entry) in entries { found[id] = await LockedPhotos.find(in: id, entry, snapshot, Account.shared.session) }
        let changed = found.filter { entries[$0.key] != nil && entries[$0.key]?.photos != $0.value }
        if !changed.isEmpty {
            for (id, photos) in changed { entries[id]?.photos = photos }
            // If this fails, the next start begins with the photos known before and looks again.
            try? LockFile.change { file in for (id, photos) in changed where file.albums[id] != nil { file.albums[id]?.photos = photos } }
            let old = photos
            collect()
            MemoryPictures.remove(ids: photos.subtracting(old))
        }
        wasLookedAt = true
        goOn()
        return true
    }

    private func collect() { photos = entries.values.reduce(into: []) { $0.formUnion($1.photos) } }
}

/// As long as it exists, the album is open for the screen that holds it.
final class OpenAlbum {
    private let album: String
    private let turn = UUID()

    init(_ album: String) {
        self.album = album
        LockedAlbums.shared.open(album, turn)
    }

    isolated deinit { LockedAlbums.shared.close(album, turn) }
}

nonisolated enum LockedPhotos {
    /// In doubt what was known before stays hidden.
    @concurrent
    static func find(in album: String, _ entry: LockFile.Entry, _ snapshot: BackupSnapshot?, _ session: PhotoSession?) async -> Set<String> {
        if entry.isBackup {
            guard let snapshot, let session, snapshot.albums.contains(where: { $0.id == album }), let photos = try? await BackupSnapshot.photos(session, .album(albumId: album)) else { return entry.photos }
            return both(files: Set(photos.map(\.fileID)), snapshot)
        }
        guard PhotoSource.album(album) != nil else { return entry.photos }
        let assets = PhotoSource.album(id: album).fetch().allObjects.flatMap { $0.representsBurst ? Bursts.shots(of: $0) : [$0] }
        let ids = Set(assets.map(\.localIdentifier))
        guard let snapshot else { return ids.union(entry.photos.filter(isFile)) }
        let saved = snapshot.names.saved
        let files = ids.flatMap { id in ([id] + AssetPart.allCases.map { $0.name(of: id) }).compactMap { saved[$0] } }
        return ids.union(both(files: Set(files), snapshot)).union(left(entry.photos, snapshot))
    }

    /// The files with everything that belongs to them, and the photos of this device they were made from.
    static func both(files: Set<String>, _ snapshot: BackupSnapshot) -> Set<String> {
        var files = files
        for stack in snapshot.stacks.values where stack.contains(where: files.contains) { files.formUnion(stack) }
        var ids = Set(files.map { PhotoItem.backupPrefix + $0 })
        for (name, file) in snapshot.names.saved where files.contains(file) { ids.insert(AssetPart.photo(of: name)) }
        return ids
    }

    /// Photos that were deleted from this device while they were in the album are only in the backup now, and would appear in the overview.
    private static func left(_ before: Set<String>, _ snapshot: BackupSnapshot) -> Set<String> {
        let files = Set(before.filter(isFile).map { String($0.dropFirst(PhotoItem.backupPrefix.count)) })
        guard !files.isEmpty else { return [] }
        var origins: [String: Set<String>] = [:]
        for (name, file) in snapshot.names.saved where files.contains(file) { origins[file, default: []].insert(AssetPart.photo(of: name)) }
        let here = Set(PhotoSource.items(ids: Array(Set(origins.values.joined()))).fetch().allObjects.map(\.localIdentifier))
        return Set(files.filter { origins[$0]?.isDisjoint(with: here) ?? true }.map { PhotoItem.backupPrefix + $0 })
    }

    static func isFile(_ id: String) -> Bool { id.hasPrefix(PhotoItem.backupPrefix) }
}
