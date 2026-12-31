import Observation
import PhotoClient
import Photos

/// Photos of this device and of the backup in one order, together with day and month sections.
nonisolated struct PhotoList: Sendable {
    let source: PhotoSource
    let version = UUID()
    let days: [TimelineSection]
    let months: [TimelineSection]
    private let assets: PHFetchResult<PHAsset>
    /// Without those that are also on this device.
    let backup: [BackupPhoto]
    /// Similar photos behind the one that is shown, by its identifier.
    let stacks: [String: [String]]
    /// Index into `assets`, or the bitwise complement of an index into `backup`. `nil` when `assets` is everything.
    private let order: [Int32]?
    /// How well a search was met, when that decides about the order.
    let match: SearchMatch?

    static let empty = PhotoList(source: .items(ids: []), assets: PHFetchResult<PHAsset>(), backup: [], order: nil, dates: [])

    private init(source: PhotoSource, assets: PHFetchResult<PHAsset>, backup: [BackupPhoto], order: [Int32]?, dates: [Date?], stacks: [String: [String]] = [:], match: SearchMatch? = nil) {
        self.source = source
        self.match = match
        self.assets = assets
        self.backup = backup
        self.order = order
        self.stacks = stacks
        if match != nil {
            let all = dates.isEmpty ? [] : [TimelineSection(start: nil, range: 0..<dates.count, title: String(localized: "Beste Treffer"))]
            (days, months) = (all, all)
            return
        }
        let calendar = Calendar.current
        days = TimelineBuilder.sections(for: dates, by: .day, calendar: calendar)
        months = TimelineBuilder.sections(for: dates, by: .month, calendar: calendar)
    }

    var count: Int { order?.count ?? assets.count }

    func item(at index: Int) -> PhotoItem {
        guard let order else { return .device(assets.object(at: index)) }
        let position = Int(order[index])
        return position >= 0 ? .device(assets.object(at: position)) : .backup(backup[~position])
    }

    /// Several shots that are shown as one photo.
    struct Stack: Hashable {
        let source: PhotoSource
        /// Found by the app, so the person can take it apart. A burst belongs together.
        let isFound: Bool
    }

    func stack(of item: PhotoItem) -> Stack? {
        if let ids = stacks[item.id] { return Stack(source: .items(ids: ids), isFound: true) }
        switch item {
        case .device(let asset):
            return asset.representsBurst ? asset.burstIdentifier.map { Stack(source: .burst(id: $0), isFound: false) } : nil
        case .backup(let photo):
            return photo.isBurst ? photo.stackID.map { Stack(source: .backupStack(id: $0), isFound: false) } : nil
        }
    }

    func items(in range: Range<Int>) -> [PhotoItem] { range.map(item) }

    func index(of id: String) -> Int? {
        let position: Int
        if id.hasPrefix(PhotoItem.backupPrefix) {
            let file = id.dropFirst(PhotoItem.backupPrefix.count)
            guard let found = backup.firstIndex(where: { $0.fileID == file }) else { return nil }
            position = ~found
        } else {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
            let found = assets.index(of: asset)
            guard found != NSNotFound else { return nil }
            position = found
        }
        guard let order else { return position >= 0 ? position : nil }
        return order.firstIndex(of: Int32(position))
    }

    /// In the order of the list for the backup, in the order of the library for this device.
    func items(withIDs ids: Set<String>) -> [PhotoItem] {
        var items = PhotoSource.items(ids: ids.filter { !$0.hasPrefix(PhotoItem.backupPrefix) }).fetch().allObjects.map(PhotoItem.device)
        if items.count < ids.count { items += backup.lazy.map(PhotoItem.backup).filter { ids.contains($0.id) } }
        return items
    }

    func sections(for grouping: TimelineGrouping) -> [TimelineSection] {
        grouping == .day ? days : months
    }

    /// `backupOnly` are the photos that are not on this device, `locked` those that are left out,
    /// `alsoInBackup` those that were in a locked album before they were deleted from this device.
    @concurrent
    static func load(_ source: PhotoSource, snapshot: BackupSnapshot? = nil, backupOnly: [BackupPhoto] = [], stacks: PhotoStacks = PhotoStacks(), locked: Set<String> = [], alsoInBackup: Set<String> = [], people: [String: Set<String>] = [:]) async -> PhotoList {
        func open(_ photos: [BackupPhoto]) -> [BackupPhoto] { locked.isEmpty ? photos : photos.filter { !locked.contains(PhotoItem.backup($0).id) } }
        switch source {
        case .trash, .archive, .backupAlbum, .backupStack:
            let photos = open(await Account.photos(of: source))
            guard source != .trash, let snapshot else { return merge(source, PHFetchResult(), photos) }
            // What is also on this device is shown from here, that is faster and needs no connection.
            let names = Dictionary(snapshot.names.saved.lazy.filter { !AssetPart.isPart($0.key) }.map { ($0.value, $0.key) }) { first, _ in first }
            let assets = PhotoSource.items(ids: photos.compactMap { names[$0.fileID] }).fetch()
            var here: Set<String> = []
            assets.enumerateObjects { asset, _, _ in if let file = snapshot.names.saved[asset.localIdentifier] { here.insert(file) } }
            return merge(source, assets, photos.filter { !here.contains($0.fileID) }, hidden: locked.positions(in: assets), oldestFirst: snapshot.albums.first { .backupAlbum(id: $0.id) == source }?.isOldestFirst == true)
        case .all:
            let assets = source.fetch()
            let known = snapshot.map { Merge(assets: assets, snapshot: $0) }
            let photos = open(known?.backupOnly ?? [])
            let hidden = (known?.hidden ?? []).union(locked.positions(in: assets))
            let behind = Behind(stacks, assets: assets, isHidden: hidden, backup: photos)
            return merge(source, assets, behind.isEmpty ? photos : photos.filter { !behind.photos.contains($0.fileID) }, hidden: hidden.union(behind.assets), stacks: behind.stacks)
        case .search(let query) where query.needsLookup:
            let photos = open(backupOnly)
            let ranks = await SearchLookup.ranks(query, people: people, backup: photos, locked: query.leavesOutArchive ? locked.union(snapshot?.archivedHere ?? []) : locked)
            return ranked(source, PhotoSource.items(ids: Array(ranks.keys)).fetch(), photos.filter { ranks[PhotoItem.backup($0).id] != nil }, ranks)
        case .search(let query) where query.leavesOutArchive:
            let assets = source.fetch()
            return merge(source, assets, open(source.matching(backupOnly)), hidden: locked.union(snapshot?.archivedHere ?? []).positions(in: assets))
        default:
            let assets = source.fetch()
            let photos = alsoInBackup.isEmpty ? source.matching(backupOnly) : backupOnly.filter { alsoInBackup.contains(PhotoItem.backup($0).id) }
            return merge(source, assets, open(photos), hidden: locked.positions(in: assets))
        }
    }

    /// How many photos a list of each would have, without making one.
    @concurrent
    static func counts(_ kinds: [SearchQuery.Kind], snapshot: BackupSnapshot?, backupOnly: [BackupPhoto], locked: Set<String>) async -> [SearchQuery.Kind: Int] {
        let hidden = locked.union(snapshot?.archivedHere ?? [])
        let photos = backupOnly.filter { !hidden.contains(PhotoItem.backup($0).id) }
        var counts: [SearchQuery.Kind: Int] = [:]
        for kind in kinds where !Task.isCancelled {
            let query = SearchQuery(kinds: [kind]), assets = query.fetch(), named = await NoteBook.shared.photos(endingIn: kind.endings)
            counts[kind] = assets.count - hidden.positions(in: assets).count + photos.count { query.matches($0, named: named) }
        }
        return counts
    }

    /// The best first when some fit better than others, otherwise like everywhere the newest.
    private static func ranked(_ source: PhotoSource, _ assets: PHFetchResult<PHAsset>, _ backup: [BackupPhoto], _ ranks: [String: Float]) -> PhotoList {
        let list = merge(source, assets, backup)
        let found = (0..<list.count).map { ranks[list.item(at: $0).id] ?? 0 }
        guard let least = found.max(), least > 0 else { return list }
        let sorted = found.indices.sorted { (found[$0], $0) < (found[$1], $1) }
        return PhotoList(source: source, assets: assets, backup: backup, order: sorted.map { list.order?[$0] ?? Int32($0) }, dates: sorted.map { _ in nil }, match: SearchMatch(rank: least))
    }

    private static func merge(_ source: PhotoSource, _ assets: PHFetchResult<PHAsset>, _ backup: [BackupPhoto], hidden: Set<Int> = [], oldestFirst: Bool = false, stacks: [String: [String]] = [:]) -> PhotoList {
        var dates: [Date?] = []
        dates.reserveCapacity(assets.count + backup.count)
        assets.enumerateObjects { asset, _, _ in dates.append(asset.creationDate) }
        if backup.isEmpty && hidden.isEmpty && !oldestFirst {
            return PhotoList(source: source, assets: assets, backup: [], order: nil, dates: dates)
        }
        let (order, merged) = Merge.order(device: dates, hidden: hidden, backup: backup.map(\.date))
        return PhotoList(source: source, assets: assets, backup: backup, order: oldestFirst ? order.reversed() : order, dates: oldestFirst ? merged.reversed() : merged, stacks: stacks)
    }
}

private nonisolated extension BackupSnapshot {
    /// Identifiers of this device.
    var archivedHere: Set<String> { archived.isEmpty ? [] : Set(names.saved.lazy.filter { archived.contains($0.value) }.map(\.key)) }
}

private nonisolated extension Set<String> {
    func positions(in assets: PHFetchResult<PHAsset>) -> Set<Int> {
        guard !isEmpty else { return [] }
        var found: Set<Int> = []
        assets.enumerateObjects { asset, index, _ in if contains(asset.localIdentifier) { found.insert(index) } }
        return found
    }
}

/// Photos that stand behind another one of their stack.
private nonisolated struct Behind {
    private(set) var assets: Set<Int> = []
    private(set) var photos: Set<String> = []
    private(set) var stacks: [String: [String]] = [:]
    var isEmpty: Bool { stacks.isEmpty }

    init(_ all: PhotoStacks, assets: PHFetchResult<PHAsset>, isHidden: Set<Int>, backup: [BackupPhoto]) {
        guard !all.groups.isEmpty else { return }
        let wanted = Set(all.groups.joined())
        var positions: [String: Int] = [:]
        var files: [String: String] = [:]
        var favorites: Set<String> = []
        assets.enumerateObjects { asset, index, _ in
            guard wanted.contains(asset.localIdentifier), !isHidden.contains(index) else { return }
            positions[asset.localIdentifier] = index
            if asset.isFavorite { favorites.insert(asset.localIdentifier) }
        }
        for photo in backup {
            let id = PhotoItem.backup(photo).id
            guard wanted.contains(id) else { continue }
            files[id] = photo.fileID
            if photo.isFavorite { favorites.insert(id) }
        }
        for group in all.groups {
            let present = group.filter { positions[$0] != nil || files[$0] != nil }
            guard present.count > 1 else { continue }
            let top = all.top(of: present, favorites: favorites)
            stacks[top] = present
            for id in present where id != top {
                if let position = positions[id] { self.assets.insert(position) }
                if let file = files[id] { photos.insert(file) }
            }
        }
    }
}

/// Decides which photos of the backup are the same as one on this device.
nonisolated struct Merge {
    private(set) var backupOnly: [BackupPhoto] = []
    /// Positions of photos that are archived and therefore not in the timeline.
    private(set) var hidden: Set<Int> = []

    private struct Look: Hashable {
        let second: Int
        let width: Int
        let height: Int
        let isVideo: Bool
    }

    init(assets: PHFetchResult<PHAsset>, snapshot: BackupSnapshot) {
        var here: Set<String> = []
        var unknown: [Look: Int] = [:]
        var archived: Set<Int> = []
        assets.enumerateObjects { asset, index, _ in
            let name = asset.localIdentifier
            var isKnown = false
            for name in [name] + AssetPart.allCases.map({ $0.name(of: asset.localIdentifier) }) {
                guard let file = snapshot.names.saved[name] else { continue }
                here.insert(file)
                isKnown = true
            }
            if let file = snapshot.names.saved[name], snapshot.archived.contains(file) { archived.insert(index) }
            if !isKnown, let date = asset.creationDate {
                unknown[Look(second: Int(date.timeIntervalSince1970), width: asset.pixelWidth, height: asset.pixelHeight, isVideo: asset.mediaType == .video), default: 0] += 1
            }
        }
        // The library only lists one shot of a burst.
        for asset in Bursts.shots() {
            if let file = snapshot.names.saved[asset.localIdentifier] { here.insert(file) }
        }
        hidden = archived
        backupOnly = snapshot.library.filter { photo in
            if here.contains(photo.fileID) { return false }
            if let stack = photo.stackID, snapshot.stacks[stack]?.contains(where: here.contains) == true { return false }
            // Not compared yet, for example right after signing in. Each photo here covers at most one of the backup.
            let look = Look(second: Int(photo.date.timeIntervalSince1970), width: photo.width, height: photo.height, isVideo: photo.isVideo)
            guard let count = unknown[look], count > 0 else { return true }
            unknown[look] = count - 1
            return false
        }
    }

    /// Both lists are sorted newest first, photos without a date come last.
    static func order(device: [Date?], hidden: Set<Int>, backup: [Date]) -> ([Int32], [Date?]) {
        var order: [Int32] = []
        var dates: [Date?] = []
        order.reserveCapacity(device.count + backup.count)
        dates.reserveCapacity(device.count + backup.count)
        var next = 0
        func addBackup(newerThan date: Date?) {
            while next < backup.count, date.map({ backup[next] > $0 }) ?? true {
                order.append(~Int32(next))
                dates.append(backup[next])
                next += 1
            }
        }
        for (index, date) in device.enumerated() where !hidden.contains(index) {
            addBackup(newerThan: date)
            order.append(Int32(index))
            dates.append(date)
        }
        addBackup(newerThan: nil)
        return (order, dates)
    }
}

nonisolated extension PHFetchResult where ObjectType == PHAsset {
    var allObjects: [PHAsset] { objects(at: IndexSet(integersIn: 0..<count)) }
}

nonisolated enum PhotoSource: Hashable, Sendable {
    case all
    case favorites
    case album(id: String)
    case items(ids: [String])
    case search(SearchQuery)
    case archive
    case trash
    case backupAlbum(id: String)
    /// All shots of one burst.
    case burst(id: String)
    case backupStack(id: String)

    func fetch() -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        switch self {
        case .all:
            return PHAsset.fetchAssets(with: options)
        case .favorites:
            options.predicate = NSPredicate(format: "isFavorite == YES")
            return PHAsset.fetchAssets(with: options)
        case .album(let id):
            guard let album = Self.album(id) else { return PHFetchResult() }
            return PHAsset.fetchAssets(in: album, options: options)
        case .items(let ids):
            options.includeAllBurstAssets = true
            return PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        case .search(let query):
            return query.fetch()
        case .burst(let id):
            options.includeAllBurstAssets = true
            return PHAsset.fetchAssets(withBurstIdentifier: id, options: options)
        case .archive, .trash, .backupAlbum, .backupStack:
            return PHFetchResult()
        }
    }

    /// The part of a list that is not on this device.
    func matching(_ photos: [BackupPhoto]) -> [BackupPhoto] {
        switch self {
        case .all: photos
        case .favorites: photos.filter(\.isFavorite)
        case .items(let ids):
            Set(ids.filter { $0.hasPrefix(PhotoItem.backupPrefix) }).nilIfEmpty.map { wanted in photos.filter { wanted.contains(PhotoItem.backup($0).id) } } ?? []
        case .search(let query): photos.filter { query.matches($0) }
        case .album, .archive, .trash, .backupAlbum, .burst, .backupStack: []
        }
    }

    static func album(_ id: String) -> PHAssetCollection? {
        PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
    }
}

private nonisolated extension Set {
    var nilIfEmpty: Set? { isEmpty ? nil : self }
}

nonisolated struct Album: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    var count: Int
    var cover: PhotoItem?
    let canAdd: Bool
    let canEdit: Bool
    /// In the backup and not in the photo library of this device.
    var isBackup = false
    var isOldestFirst = false
    /// Why nothing new gets in at the moment.
    var hold: AlbumHold?
    var role = AlbumRole.owner
    var ownerID = ""
    /// Everyone but this account, the owner included.
    var people: [AlbumMember] = []
    /// The owner shows another key, so the album stays closed until the new code was compared.
    var isOwnerChanged = false
    /// The last photo for it found no room.
    var isFull = false
    /// Then count and cover are left out.
    var isLocked = false

    var isOwn: Bool { role == .owner }
    var isShared: Bool { isBackup && !people.isEmpty }
    /// Whose new key has to be compared before they see anything new.
    var changedPeople: [AlbumMember] { people.filter { $0.trust == .changed } }

    var source: PhotoSource { isBackup ? .backupAlbum(id: id) : .album(id: id) }
}

nonisolated extension Album {
    init(_ info: AlbumInfo, cover: PhotoItem?) {
        self.init(
            id: info.id, title: info.name.isEmpty ? String(localized: "Ohne Namen") : info.name, count: Int(info.count),
            cover: cover, canAdd: info.role != .viewer && !info.ownerChanged, canEdit: info.role == .owner, isBackup: true, isOldestFirst: info.oldestFirst, hold: info.hold,
            role: info.role, ownerID: info.ownerId, people: info.members, isOwnerChanged: info.ownerChanged, isFull: info.isFull)
    }
}

@Observable
final class PhotoLibrary {
    enum Access { case unknown, denied, limited, full }

    private(set) var access: Access
    private(set) var timeline: PhotoList?
    private(set) var albums: [Album] = []
    private(set) var favoritesCount = 0
    /// Increases with every change of the library, so open screens know when to reload.
    private(set) var revision = 0

    /// Photos that are only in the backup.
    @ObservationIgnored private(set) var backupOnly: [BackupPhoto] = []
    @ObservationIgnored private var snapshot: BackupSnapshot?
    @ObservationIgnored private var stacks = PhotoStacks()
    @ObservationIgnored private var observer: ChangeObserver?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?

    init() {
        access = Self.access(from: PHPhotoLibrary.authorizationStatus(for: .readWrite))
        if canRead { start() }
    }

    var canRead: Bool { access == .full || access == .limited }

    func requestAccess() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        access = Self.access(from: status)
        if canRead { start() }
    }

    private func start() {
        if observer == nil {
            let observer = ChangeObserver { [weak self] in
                Task { @MainActor in self?.scheduleReload() }
            }
            PHPhotoLibrary.shared().register(observer)
            self.observer = observer
        }
        reload()
    }

    /// Called after every sync, and with `nil` after signing out.
    func use(_ snapshot: BackupSnapshot?) {
        self.snapshot = snapshot
        if canRead { reload() }
    }

    func use(_ stacks: PhotoStacks) {
        guard stacks != self.stacks else { return }
        self.stacks = stacks
        if canRead { reload() }
    }

    /// Also the photos that stand behind another one.
    func everything() async -> PhotoList { await PhotoList.load(.all, snapshot: snapshot) }

    /// From a file of the backup to the photo of this device it was made from.
    var formerNames: [String: String] {
        guard let snapshot else { return [:] }
        return Dictionary(snapshot.names.saved.lazy.filter { !AssetPart.isPart($0.key) }.map { ($0.value, $0.key) }) { first, _ in first }
    }

    /// From the oldest photo to the given day.
    func years(until day: Date) -> ClosedRange<Int> {
        let calendar = Calendar.current
        let last = calendar.component(.year, from: day)
        let oldest = timeline?.days.last { $0.start != nil }?.start
        return min(oldest.map { calendar.component(.year, from: $0) } ?? last, last)...last
    }

    func list(_ source: PhotoSource) async -> PhotoList {
        let locks = LockedAlbums.shared
        switch source {
        // Reached only from a list that was already sorted out.
        case .items, .burst, .backupStack: return await PhotoList.load(source, snapshot: snapshot, backupOnly: backupOnly)
        case .album(let id), .backupAlbum(let id):
            guard let entry = locks.entries[id] else { break }
            return locks.isClosed(id) ? .empty : await PhotoList.load(source, snapshot: snapshot, backupOnly: backupOnly, alsoInBackup: entry.isBackup ? [] : entry.photos)
        default: break
        }
        await locks.ready()
        return await PhotoList.load(source, snapshot: snapshot, backupOnly: backupOnly, locked: locks.photos, people: await photos(for: source))
    }

    func counts(of kinds: [SearchQuery.Kind]) async -> [SearchQuery.Kind: Int] {
        await LockedAlbums.shared.ready()
        return await PhotoList.counts(kinds, snapshot: snapshot, backupOnly: backupOnly, locked: LockedAlbums.shared.photos)
    }

    /// Everybody a search asks for, with the photos they are on.
    private func photos(for source: PhotoSource) async -> [String: Set<String>] {
        guard case .search(let query) = source else { return [:] }
        var result: [String: Set<String>] = [:]
        for person in Set(([query] + query.others).flatMap(\.people).joined()) { result[person] = Set(await FacePeople.shared.photos(with: [person]).map(\.id)) }
        return result
    }

    /// Something was locked or unlocked.
    func lockChanged() async {
        reloadTask?.cancel()
        await load()
    }

    /// Imports report many changes in a row, one reload shortly afterwards is enough.
    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await load()
        }
    }

    private func reload() {
        reloadTask?.cancel()
        reloadTask = Task { await load() }
    }

    private func load() async {
        guard await LockedAlbums.shared.refresh(snapshot) else { return LockedAlbums.shared.whenReadable(reload: self) }
        let locked = LockedAlbums.shared.photos
        async let list = PhotoList.load(.all, snapshot: snapshot, stacks: stacks, locked: locked)
        async let albums = Self.loadAlbums()
        async let favorites = Self.countFavorites(locked)
        async let photos = stacks.groups.isEmpty && locked.isEmpty ? nil : everything().backup
        let loaded = await (list, albums, favorites, photos)
        let shown = await Self.covering(loaded.1 + (snapshot?.albums ?? []), Set(LockedAlbums.shared.entries.keys), locked)
        guard !Task.isCancelled else { return }
        timeline = loaded.0
        // Also those behind another one or in a locked album, they can be opened from there.
        backupOnly = loaded.3 ?? loaded.0.backup
        self.albums = shown
        favoritesCount = loaded.2 + backupOnly.count { $0.isFavorite && !locked.contains(PhotoItem.backup($0).id) }
        revision += 1
    }

    private static func access(from status: PHAuthorizationStatus) -> Access {
        switch status {
        case .authorized: .full
        case .limited: .limited
        case .notDetermined: .unknown
        default: .denied
        }
    }

    @concurrent
    private nonisolated static func countFavorites(_ locked: Set<String>) async -> Int {
        let favorites = PhotoSource.favorites.fetch()
        return favorites.count - locked.positions(in: favorites).count
    }

    /// Locked albums show nothing but their name, and the others nothing that is also in a locked one.
    @concurrent
    private nonisolated static func covering(_ albums: [Album], _ closed: Set<String>, _ locked: Set<String>) async -> [Album] {
        guard !closed.isEmpty else { return albums }
        var shown: [Album] = []
        for var album in albums {
            if closed.contains(album.id) {
                album.isLocked = true
                (album.cover, album.count) = (nil, 0)
            } else if !locked.isEmpty, album.count > 0 {
                if album.isBackup {
                    let photos = await Account.photos(of: album.source).map(PhotoItem.backup)
                    let open = photos.filter { !locked.contains($0.id) }
                    if open.count != photos.count { (album.count, album.cover) = (open.count, album.cover.map { locked.contains($0.id) } == false ? album.cover : open.first) }
                } else {
                    let assets = album.source.fetch()
                    let hidden = locked.positions(in: assets)
                    if !hidden.isEmpty { (album.count, album.cover) = (assets.count - hidden.count, (0..<assets.count).first { !hidden.contains($0) }.map { .device(assets.object(at: $0)) }) }
                }
            }
            shown.append(album)
        }
        return shown
    }

    @concurrent
    private nonisolated static func loadAlbums() async -> [Album] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "localizedTitle", ascending: true)]
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: options)
        var result: [Album] = []
        collections.enumerateObjects { collection, _, _ in
            let newestFirst = PHFetchOptions()
            newestFirst.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let assets = PHAsset.fetchAssets(in: collection, options: newestFirst)
            result.append(Album(
                id: collection.localIdentifier,
                title: collection.localizedTitle ?? String(localized: "Ohne Namen"),
                count: assets.count,
                cover: assets.firstObject.map(PhotoItem.device),
                canAdd: collection.canPerform(.addContent),
                canEdit: collection.canPerform(.rename) && collection.canPerform(.delete)))
        }
        return result
    }
}

private nonisolated final class ChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: @Sendable () -> Void

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        onChange()
    }
}
