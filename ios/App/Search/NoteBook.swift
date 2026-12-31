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

nonisolated struct SearchHit: Hashable, Sendable {
    /// All words were found, the picture means what was asked for, only some words were found, nothing fits well but this comes closest.
    enum Kind: Int, Sendable { case all, meaning, some, closest }
    /// `PhotoItem.id`
    let id: String
    let kind: Kind
    /// Only comparable within a kind.
    let score: Float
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
        /// Its note is older than the measuring of blur.
        var isWithoutBlur = false
        /// Nobody has asked yet what it means, or another model did.
        var isWithoutMeaning = false
        var needsLook: Bool { isNew || older != nil || newer != nil }
        var version: Int64? { item.asset?.modificationDate?.milliseconds }
    }

    private static let secondsBetweenSimilar = 10.0
    private static let largestStack = 100

    private var file: NoteFile?
    private var notes: [String: PhotoNote] = [:]
    private var words: [String: String] = [:]
    private var order: [String] = []
    private var meanings: MeaningFile?
    /// All keys that have rows, known after the first look at the file.
    private var meaningKeys: Set<UInt32>?
    /// Only in memory while somebody searches.
    private var rows: MeaningRows?
    private var release: Task<Void, Never>?
    /// What `TopicSorter` has not seen yet.
    private var unsorted: Set<String> = []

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
        unsorted.formUnion(notes.keys)
        meanings = MeaningFile(key: key)
    }

    func deleteEverything() {
        (file, notes, words, order) = (nil, [:], [:], [])
        (meanings, meaningKeys, rows, unsorted) = (nil, nil, nil, [])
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

        let known = Meaning.isAvailable ? knownMeanings() : nil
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
            job.isWithoutBlur = note != nil && note?.blur == nil && item.asset != nil && !item.isVideo
            if let known { job.isWithoutMeaning = job.isNew || note?.meaning.map(known.contains) != true }
            if job.isNew || job.older != nil || job.isWithoutBlur || job.isWithoutMeaning { jobs.append(job) }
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
            unsorted.insert(note.id)
        }
        // Without room on the disk the notes last until the app ends, and the photos are looked at again.
        try? file?.append(changed)
    }

    /// The outcome of a job, on top of what is already known.
    func finish(_ results: [PictureReader.Result]) {
        var changed: [String: PhotoNote] = [:]
        let meanings = save(results)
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
            if let text = result.text { edit(result.id) { ($0.text, $0.hasCode) = (text, result.hasCode == true || $0.hasCode == true) } }
            if result.note == nil, let blur = result.blur { edit(result.id) { $0.blur = blur } }
            if let key = meanings[result.id] { edit(result.id) { $0.meaning = key } }
        }
        add(Array(changed.values))
    }

    /// Without room on the disk the photos are looked at again.
    private func save(_ results: [PictureReader.Result]) -> [String: UInt32] {
        guard let meanings, results.contains(where: { !$0.meanings.isEmpty }) else { return [:] }
        var known = knownMeanings(), keys: [String: UInt32] = [:], new = MeaningRows()
        for result in results where !result.meanings.isEmpty {
            var key = UInt32.random(in: 0...(.max))
            while !known.insert(key).inserted { key = .random(in: 0...(.max)) }
            keys[result.id] = key
            for meaning in result.meanings { new.append(key, meaning) }
        }
        guard (try? meanings.append(new)) != nil else { return [:] }
        meaningKeys = known
        rows?.append(new)
        return keys
    }

    private func knownMeanings() -> Set<UInt32> {
        if let meaningKeys { return meaningKeys }
        let keys = Set(allRows().keys)
        meaningKeys = keys
        return keys
    }

    private func allRows() -> MeaningRows {
        release?.cancel()
        release = Task {
            try? await Task.sleep(for: .seconds(60))
            if !Task.isCancelled { rows = nil }
        }
        if let rows { return rows }
        let loaded = meanings?.load(Set(notes.values.lazy.compactMap(\.meaning))) ?? MeaningRows()
        rows = loaded
        return loaded
    }

    /// Photos whose text was not read yet, newest first.
    func withoutText() -> [String] { order.filter { notes[$0]?.text == nil && notes[$0] != nil } }

    // MARK: Search

    /// Best first, every photo once. Each word is a list of patterns as `SearchWords.pattern` makes them, one of them has to be found.
    func hits(_ words: [[String]], meaning: String) async -> [SearchHit] {
        var all: [SearchHit] = [], some: [SearchHit] = []
        if !words.isEmpty {
            for (id, text) in self.words {
                let count = words.count { $0.contains { text.contains($0) } }
                if count == words.count { all.append(SearchHit(id: id, kind: .all, score: 1)) } else if count > 0 { some.append(SearchHit(id: id, kind: .some, score: Float(count) / Float(words.count))) }
            }
        }
        if Task.isCancelled { return [] }
        let similar = await similar(to: meaning, without: Set(all.map(\.id)))
        if Task.isCancelled { return [] }
        let known = Set(similar.lazy.filter { $0.kind == .meaning }.map(\.id))
        func order(_ one: SearchHit, _ other: SearchHit) -> Bool { (other.score, one.id) < (one.score, other.id) }
        return all.sorted { $0.id < $1.id } + similar.sorted(by: order) + some.filter { !known.contains($0.id) }.sorted(by: order)
    }

    private func similar(to text: String, without found: Set<String>) async -> [SearchHit] {
        guard Meaning.isAvailable, let numbers = try? await TextMeaning.shared.numbers(for: text), !Task.isCancelled else { return [] }
        var scores = allRows().scores(for: numbers, least: -1)
        guard let best = scores.values.max() else { return [] }
        let kind: SearchHit.Kind = best >= Meaning.least ? .meaning : .closest
        if kind == .meaning { scores = scores.filter { $0.value >= best * Meaning.share } }
        return notes.values.compactMap { note in
            guard let score = note.meaning.flatMap({ scores[$0] }), !found.contains(note.id) else { return nil }
            return SearchHit(id: note.id, kind: kind, score: score)
        }
    }

    /// Everything that is new since the last call, `nil` for what is gone.
    func takeUnsorted() -> [String: PhotoNote?] {
        defer { unsorted = [] }
        return Dictionary(uniqueKeysWithValues: unsorted.map { ($0, notes[$0]) })
    }

    func meanings(of keys: Set<UInt32>) -> MeaningRows { keys.isEmpty ? MeaningRows() : allRows().only(keys) }

    /// Photos whose file has one of these endings, without the dot.
    func photos(endingIn endings: Set<String>) -> Set<String> {
        guard !endings.isEmpty else { return [] }
        // A description can follow after the name.
        return Set(notes.values.lazy.filter { note in
            note.name?.split(separator: " ").contains { word in word.lastIndex(of: ".").map { endings.contains(word[word.index(after: $0)...].lowercased()) } == true } == true
        }.map(\.id))
    }

    func placeCounts(without hidden: Set<String>) -> [String: Int] {
        notes.values.reduce(into: [:]) { if let place = $1.place, !hidden.contains($1.id) { $0[place, default: 0] += 1 } }
    }

    func photos(at places: Set<String>) -> Set<String> { Set(notes.values.lazy.filter { $0.place.map(places.contains) == true }.map(\.id)) }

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

    /// Returns the one that was chosen.
    func dissolve(_ ids: [String]) -> String? {
        defer {
        add(ids.compactMap { notes[$0] }.map { var note = $0; note.isAlone = true; note.isBest = false; return note })
        }
        return ids.first { notes[$0]?.isBest == true }
    }

    func join(_ ids: [String], best: String?) {
        add(ids.compactMap { notes[$0] }.map { var note = $0; note.isAlone = false; note.isBest = note.id == best; return note })
    }

    func choose(_ best: String, of ids: [String]) {
        add(ids.compactMap { notes[$0] }.map { var note = $0; note.isBest = note.id == best; return note })
    }

    // MARK: Cleaning up

    func blurred() -> Set<String> { Set(notes.values.lazy.filter { ($0.blur ?? 0) >= Sharpness.blurred }.map(\.id)) }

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
