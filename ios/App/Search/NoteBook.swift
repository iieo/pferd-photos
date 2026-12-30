import Foundation
import Photos

/// Which photos show the same and stand behind one of them. Built from the notes, only on this device.
nonisolated struct PhotoStacks: Equatable, Sendable {
    /// Each at least two photos, newest first.
    var groups: [[String]] = []
    /// Chosen by the person.
    var best: Set<String> = []
    var scores: [String: Float] = [:]

    /// The chosen one, otherwise a favorite, otherwise the most pleasing one.
    func top(of group: [String], favorites: Set<String>) -> String {
        func rank(_ id: String) -> (Int, Float) { (best.contains(id) ? 2 : favorites.contains(id) ? 1 : 0, scores[id] ?? -2) }
        return group.dropFirst().reduce(group[0]) { rank($1) > rank($0) ? $1 : $0 }
    }
}

/// All notes in memory, ready to be searched.
actor NoteBook {
    static let shared = NoteBook()

    /// What is still to be found out about a photo.
    struct Job: Sendable {
        let item: PhotoItem
        var isNew = true
        /// Taken right before, to be compared with this one.
        var older: PhotoItem?
        /// Its neighbour already has a note, so the comparison belongs to this job.
        var newer: PhotoItem?
        var version: Int64? { item.asset?.modificationDate?.milliseconds }
    }

    private static let secondsBetweenSimilar = 10.0
    private static let largestStack = 100

    private var file: NoteFile?
    private var notes: [String: PhotoNote] = [:]
    private var words: [String: String] = [:]
    private var order: [String] = []

    var isOpen: Bool { file != nil }

    func open() throws {
        guard file == nil else { return }
        var key = try Keychain.read(.search)
        if key == nil {
            let new = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            try Keychain.save(new, as: .search)
            key = new
        }
        guard let key else { return }
        var file = NoteFile(key: key)
        notes = file.load()
        self.file = file
        words = notes.mapValues(Self.searchable)
    }

    func deleteEverything() {
        (file, notes, words, order) = (nil, [:], [:], [])
        try? FileManager.default.removeItem(at: NoteFile.folder)
        Keychain.delete(.search)
    }

    /// Compares the notes with all photos, newest first. `formerNames` leads from a file of the backup to the photo it was made from.
    func plan(_ list: PhotoList, formerNames: [String: String]) -> [Job] {
        // Without access everything looks deleted.
        guard list.count > 0 else { return [] }
        var items: [PhotoItem] = []
        items.reserveCapacity(list.count)
        for index in 0..<list.count { items.append(list.item(at: index)) }
        order = items.map(\.id)
        let present = Set(order)
        var changed: [PhotoNote] = []
        for item in items where notes[item.id] == nil {
            // Removed from this device to free space, the picture is the same.
            guard let file = item.backup?.fileID, let name = formerNames[file], !present.contains(name), var note = notes[name] else { continue }
            note.id = item.id
            note.version = nil
            changed.append(note)
        }
        for (id, var note) in notes where !present.contains(id) {
            note.isRemoved = true
            changed.append(note)
        }
        add(changed)

        var jobs: [Job] = []
        var isPreviousNew = false
        for (index, item) in items.enumerated() {
            var job = Job(item: item)
            let note = notes[item.id]
            job.isNew = note == nil || note?.version != job.version
            let next = index + 1 < items.count && Self.couldBeSimilar(item, items[index + 1]) ? items[index + 1] : nil
            let isLinkBroken = note?.older.map { !present.contains($0) } ?? false
            if let next, isLinkBroken || job.isNew { job.older = next }
            if job.isNew, !isPreviousNew, index > 0, Self.couldBeSimilar(items[index - 1], item) { job.newer = items[index - 1] }
            isPreviousNew = job.isNew
            if job.isNew || job.older != nil { jobs.append(job) }
        }
        return jobs
    }

    private static func couldBeSimilar(_ newer: PhotoItem, _ older: PhotoItem) -> Bool {
        guard !newer.isVideo, !older.isVideo, let one = newer.date, let other = older.date, abs(one.timeIntervalSince(other)) <= secondsBetweenSimilar else { return false }
        return (newer.pixels.width > newer.pixels.height) == (older.pixels.width > older.pixels.height)
    }

    func add(_ changed: [PhotoNote]) {
        guard !changed.isEmpty else { return }
        for note in changed {
            notes[note.id] = note.isRemoved ? nil : note
            words[note.id] = note.isRemoved ? nil : Self.searchable(note)
        }
        // Without room on the disk the notes last until the app ends, and the photos are looked at again.
        try? file?.append(changed)
    }

    /// The outcome of a job, on top of what is already known.
    func finish(_ results: [PictureReader.Result]) {
        var changed: [String: PhotoNote] = [:]
        func edit(_ id: String, _ change: (inout PhotoNote) -> Void) {
            guard var note = changed[id] ?? notes[id] else { return }
            change(&note)
            changed[id] = note
        }
        for result in results {
            if let new = result.note {
                var note = new
                // Decisions of the person outlast an edit of the photo.
                if let old = notes[new.id] { (note.isAlone, note.isBest) = (old.isAlone, old.isBest) }
                changed[note.id] = note
            }
            if let older = result.older { edit(result.id) { $0.older = older.isSimilar ? older.id : nil } }
            if let newer = result.newer { edit(newer.id) { $0.older = newer.isSimilar ? result.id : nil } }
            if let text = result.text { edit(result.id) { $0.text = text } }
        }
        add(Array(changed.values))
    }

    /// Photos whose text was not read yet, newest first.
    func withoutText() -> [String] { order.filter { notes[$0]?.text == nil && notes[$0] != nil } }

    // MARK: Search

    /// Photos that match all words. Nothing leaves the device.
    func search(_ terms: [String]) -> Set<String> {
        var result: Set<String>?
        for term in terms {
            var hits = photos(matching: SearchWords.pattern(term), in: result)
            if hits.isEmpty, let stem = SearchWords.stem(term) { hits = photos(matching: SearchWords.pattern(stem), in: result) }
            guard !hits.isEmpty else { return [] }
            result = hits
        }
        return result ?? []
    }

    private func photos(matching pattern: String, in candidates: Set<String>?) -> Set<String> {
        if let candidates { return candidates.filter { words[$0]?.contains(pattern) == true } }
        return Set(words.lazy.filter { $0.value.contains(pattern) }.map(\.key))
    }

    private static func searchable(_ note: PhotoNote) -> String {
        let motifs = note.motifs.map(SearchWords.motif).joined(separator: " ")
        return SearchWords.fold([motifs, note.place, note.name, note.text].compactMap(\.self).joined(separator: " "))
    }

    // MARK: Stacks

    func stacks() -> PhotoStacks {
        var stacks = PhotoStacks()
        let linked = notes.values.filter { note in note.older.flatMap { notes[$0] }.map { !note.isAlone && !$0.isAlone } ?? false }
        let olderOnes = Set(linked.compactMap(\.older))
        for newest in linked where !olderOnes.contains(newest.id) {
            var group: [String] = []
            var next: PhotoNote? = newest
            while let note = next, !note.isAlone, group.count < Self.largestStack {
                group.append(note.id)
                if note.isBest { stacks.best.insert(note.id) }
                if let score = note.score { stacks.scores[note.id] = score }
                next = note.older.flatMap { notes[$0] }
            }
            stacks.groups.append(group)
        }
        stacks.groups.sort { $0[0] < $1[0] }
        return stacks
    }

    func dissolve(_ ids: [String]) {
        add(ids.compactMap { notes[$0] }.map { var note = $0; note.isAlone = true; note.isBest = false; return note })
    }

    func choose(_ best: String, of ids: [String]) {
        add(ids.compactMap { notes[$0] }.map { var note = $0; note.isBest = note.id == best; return note })
    }

    // MARK: Duplicates

    func hash(of id: String) -> UInt64? { notes[id]?.hash }

    func sum(of asset: PHAsset) -> String? {
        guard let note = notes[asset.localIdentifier], note.version == asset.modificationDate?.milliseconds else { return nil }
        return note.sum
    }

    func set(sum: String, of asset: PHAsset) {
        guard var note = notes[asset.localIdentifier], note.version == asset.modificationDate?.milliseconds else { return }
        note.sum = sum
        add([note])
    }
}
