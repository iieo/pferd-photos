import Observation
import PhotoClient
import UIKit

/// Somebody on photos. Without a name it is a group of similar faces.
nonisolated struct FacePerson: Identifiable, Hashable, Sendable {
    let id: String
    let name: String?
    let photoCount: Int
    let cover: FaceCover?
    var isHidden = false
}

nonisolated struct FacePair: Hashable, Sendable {
    let one: String
    let other: String
    let photoCount: Int
}

/// Who is on the photos, without anything that is in a locked album.
@Observable
final class FacePeople {
    static let shared = FacePeople()

    /// Most photos first, like the others.
    private(set) var named: [FacePerson] = []
    /// Without a name and not hidden.
    private(set) var groups: [FacePerson] = []
    private(set) var hidden: [FacePerson] = []
    private(set) var revision = 0
    /// Whether it is known who is there. Until then nobody does not mean that there is nobody.
    private(set) var isLoaded = false
    private(set) var problem: String?

    /// Groups the person wants to look at later, until the app is started again.
    var later: Set<String> = []

    /// The group somebody is being asked about. It stays as it is until there is an answer.
    @ObservationIgnored var asked: String?

    @ObservationIgnored private weak var library: PhotoLibrary?
    @ObservationIgnored private var files: [String: Set<String>] = [:]
    @ObservationIgnored private var names: [String: String] = [:]
    @ObservationIgnored private var remote: [String: BackupPhoto] = [:]
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var starting: Task<Void, Never>?

    /// Groups that are worth a question.
    var open: [FacePerson] { groups.filter { $0.photoCount > 1 } }
    /// Whoever has a name comes first.
    var shown: [FacePerson] { named + open }
    var singles: [FacePerson] { groups.filter { $0.photoCount == 1 } }

    func connect(to library: PhotoLibrary) { self.library = library }

    func person(_ id: String?) -> FacePerson? {
        guard let id else { return nil }
        return named.first { $0.id == id } ?? groups.first { $0.id == id } ?? hidden.first { $0.id == id }
    }

    // MARK: Loading

    /// Waits after the start of the app until it is known who is there, or `problem` says why not.
    func ready() async {
        guard !isLoaded else { return }
        if let starting { return await starting.value }
        problem = nil
        let task = Task {
            if await Account.shared.openSession() != nil {
                await refresh()
                // Another look that began later finishes in its place.
                for _ in 0..<60 where !isLoaded && problem == nil { try? await Task.sleep(for: .milliseconds(50)) }
            }
            if !isLoaded, problem == nil { problem = String(localized: "Das hat nicht geklappt. Versuche es noch einmal.") }
        }
        starting = task
        await task.value
        starting = nil
    }

    func refresh() async {
        guard FaceComparer.isAvailable, let session = Account.shared.session, let library else { return clear() }
        turn += 1
        let turn = turn
        await LockedAlbums.shared.ready()
        (names, remote) = (library.formerNames, Dictionary(library.backupOnly.map { ($0.fileID, $0) }) { first, _ in first })
        let people: [Person], faces: [Face]
        do {
            people = try await session.people()
            faces = people.isEmpty ? [] : try await session.allFaces()
        } catch {
            if turn == self.turn, !Task.isCancelled, !isLoaded { problem = ErrorText.text(error) }
            return
        }
        let sorted = await FaceMap.make(people, faces, locked: LockedAlbums.shared.photos, names: names)
        guard turn == self.turn, session === Account.shared.session else { return }
        files = sorted.files
        if !isLoaded { (isLoaded, problem) = (true, nil) }
        guard (named, groups, hidden) != (sorted.named, sorted.groups, sorted.hidden) else { return }
        (named, groups, hidden) = (sorted.named, sorted.groups, sorted.hidden)
        later.formIntersection(groups.map(\.id))
        revision += 1
    }

    /// Right away, without waiting for a look at everything. What has become visible again comes with the next `refresh`.
    func lockChanged() {
        FacePicture.forget()
        PeopleMapCache.shared.forget()
        // A look that began with what was locked before must not bring anything back.
        turn += 1
        let before = files
        files = files.mapValues { $0.filter { !isLocked($0) } }.filter { !$0.value.isEmpty }
        guard files != before else { return }
        func open(_ people: [FacePerson]) -> [FacePerson] {
            people.compactMap { person in
                guard before[person.id] != nil else { return person }
                guard let now = files[person.id] else { return nil }
                return FacePerson(id: person.id, name: person.name, photoCount: now.count, cover: person.cover.flatMap { isLocked($0.file) ? nil : $0 }, isHidden: person.isHidden)
            }
        }
        (named, groups, hidden) = (open(named), open(groups), open(hidden))
        revision += 1
    }

    func clear() {
        turn += 1
        FacePicture.forget()
        PeopleMapCache.shared.forget()
        if isLoaded { isLoaded = false }
        (files, names, remote, later) = ([:], [:], [:], [])
        guard !(named.isEmpty && groups.isEmpty && hidden.isEmpty) else { return }
        (named, groups, hidden) = ([], [], [])
        revision += 1
    }

    /// `nil` when it is not in the overview, for example in the archive and no longer on this device.
    func photo(ofFile id: String) -> PhotoItem? {
        if let name = names[id], let asset = PhotoSource.items(ids: [name]).fetch().firstObject { return .device(asset) }
        return remote[id].map(PhotoItem.backup)
    }

    /// The same for many at once.
    func photos(ofFiles files: [String]) async -> [String: PhotoItem] { await Self.photos(files, names, remote) }

    @concurrent
    private nonisolated static func photos(_ files: [String], _ names: [String: String], _ remote: [String: BackupPhoto]) async -> [String: PhotoItem] {
        let assets = Dictionary(PhotoSource.items(ids: files.compactMap { names[$0] }).fetch().allObjects.map { ($0.localIdentifier, $0) }) { first, _ in first }
        return Dictionary(files.compactMap { file in
            (names[file].flatMap { assets[$0] }.map(PhotoItem.device) ?? remote[file].map(PhotoItem.backup)).map { (file, $0) }
        }) { first, _ in first }
    }

    func isLocked(_ file: String) -> Bool { FaceMap.isLocked(file, LockedAlbums.shared.photos, names) }

    // MARK: Photos

    func pairs() async -> [FacePair] { await FaceMap.pairs(named.map(\.id), files) }

    /// Photos that show all of them, newest first.
    func photos(with people: [String]) async -> [PhotoItem] {
        let list = await list(with: people)
        return list.items(in: 0..<list.count)
    }

    func list(with people: [String]) async -> PhotoList {
        guard let library, let first = people.first, var shown = files[first] else { return .empty }
        for person in people.dropFirst() { shown.formIntersection(files[person] ?? []) }
        return await library.list(.items(ids: ids(of: shown.filter { !isLocked($0) })))
    }

    func shared(_ one: String, _ other: String) -> Int { files[one]?.intersection(files[other] ?? []).count ?? 0 }

    /// Both together without counting a photo twice.
    func together(_ one: String, _ other: String) -> Int { (files[one] ?? []).union(files[other] ?? []).count }

    private func ids(of files: Set<String>) -> [String] { files.compactMap { names[$0] } + files.map { PhotoItem.backupPrefix + $0 } }

    func list(ofFile file: String) async -> PhotoList {
        guard let library, !isLocked(file) else { return .empty }
        return await library.list(.items(ids: ids(of: [file])))
    }

    func faces(of person: String) async throws -> [Face] {
        try await Account.shared.signedIn().personFaces(personId: person).filter { !isLocked($0.fileId) }.sorted { ($0.score, $1.id) > ($1.score, $0.id) }
    }

    func image(of person: FacePerson, pixels: Int) async -> UIImage? {
        guard let cover = person.cover else { return nil }
        return await FacePicture.load(cover, photo: photo(ofFile: cover.file), pixels: pixels)
    }

    // MARK: Changes

    /// One decision of the person. It can be taken back as long as the line at the top is there.
    @discardableResult
    func change(_ text: String?, _ work: (PhotoSession) async throws -> FaceUndo) async throws -> FaceUndo {
        let session = try Account.shared.signedIn()
        let undo = try await FaceIndex.shared.deciding { try await work(session) }
        if undo.newGroupId != nil { FaceIndex.shared.sortLeftOut() }
        await refresh()
        Account.shared.syncSoon()
        if let text { Receipts.shared.show(text) { try await FacePeople.shared.takeBack(undo) } }
        return undo
    }

    /// Returns what to say when something has changed since then.
    func takeBack(_ undo: FaceUndo) async throws -> String? {
        let session = try Account.shared.signedIn()
        let isComplete = try await FaceIndex.shared.deciding { try await session.undoFaces(undo: undo) }
        await refresh()
        Account.shared.syncSoon()
        return isComplete ? nil : String(localized: "Zum Teil rückgängig gemacht. Einiges wurde inzwischen anders entschieden.")
    }
}

/// Turns what is stored into what is shown. Takes a moment for many faces.
nonisolated struct FaceMap: Sendable {
    private(set) var named: [FacePerson] = []
    private(set) var groups: [FacePerson] = []
    private(set) var hidden: [FacePerson] = []
    private(set) var files: [String: Set<String>] = [:]

    static func isLocked(_ file: String, _ locked: Set<String>, _ names: [String: String]) -> Bool {
        !locked.isEmpty && (locked.contains(PhotoItem.backupPrefix + file) || names[file].map(locked.contains) == true)
    }

    @concurrent
    static func make(_ people: [Person], _ faces: [Face], locked: Set<String>, names: [String: String]) async -> FaceMap {
        var map = FaceMap()
        var best: [String: Face] = [:]
        let chosen = Dictionary(people.compactMap { person in person.cover.map { ($0, person.id) } }) { first, _ in first }
        for face in faces {
            guard let person = face.personId, !isLocked(face.fileId, locked, names) else { continue }
            map.files[person, default: []].insert(face.fileId)
            func rank(_ face: Face) -> Double { chosen[face.ref] == person ? 2 : face.isBad ? -1 : face.score }
            if let known = best[person], rank(known) >= rank(face) { continue }
            best[person] = face
        }
        let shown = people.map { FacePerson(id: $0.id, name: $0.name, photoCount: map.files[$0.id]?.count ?? 0, cover: best[$0.id].map(FaceCover.init), isHidden: $0.isIgnored) }
            .sorted { ($0.photoCount, $1.id) > ($1.photoCount, $0.id) }
        // Whoever is only on locked photos is not mentioned at all.
        let isSecret = Set(people.filter { $0.fileCount > 0 }.map(\.id))
        for person in shown where person.photoCount > 0 || !isSecret.contains(person.id) {
            if person.isHidden { map.hidden.append(person) } else if person.name != nil { map.named.append(person) } else if person.photoCount > 0 { map.groups.append(person) }
        }
        return map
    }

    @concurrent
    static func pairs(_ people: [String], _ files: [String: Set<String>]) async -> [FacePair] {
        var inPhoto: [String: [String]] = [:]
        for person in people.sorted() { for file in files[person] ?? [] { inPhoto[file, default: []].append(person) } }
        var counts: [[String]: Int] = [:]
        for people in inPhoto.values where people.count > 1 {
            for (place, one) in people.enumerated() { for other in people[(place + 1)...] { counts[[one, other], default: 0] += 1 } }
        }
        return counts.map { FacePair(one: $0.key[0], other: $0.key[1], photoCount: $0.value) }.sorted { ($0.photoCount, $1.one, $1.other) > ($1.photoCount, $0.one, $0.other) }
    }
}
