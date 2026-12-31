import Foundation
import Photos

nonisolated enum SearchMatch: Sendable {
    /// Some fit better than others.
    case best
    /// No photo has everything that was asked for.
    case partly

    var title: String {
        switch self {
        case .best: String(localized: "Beste Treffer")
        case .partly: String(localized: "Passt zum Teil")
        }
    }
}

nonisolated extension SearchQuery {
    /// Only what has every word in its text, name, place or motifs, not what merely looks like it. `nil` when there is no such word.
    var exact: SearchQuery? {
        let readings = ([self] + others).filter { $0.meaning.isEmpty || !$0.terms.isEmpty }.map { reading in
            var reading = reading
            (reading.meaning, reading.others) = ("", [])
            return reading
        }
        guard var query = readings.first else { return nil }
        query.others = Array(readings.dropFirst())
        return query
    }
}

/// Finds the photos a search means. Nothing leaves the device.
nonisolated enum SearchLookup {
    static let partly: Float = 2

    /// `PhotoItem.id` with how well it fits: 0 is exactly, then what the picture means, from `partly` on only some of the words.
    static func ranks(_ query: SearchQuery, people: [String: Set<String>], backup: [BackupPhoto], locked: Set<String>) async -> [String: Float] {
        var result: [String: Float] = [:]
        for reading in [query] + query.others {
            var ids: Set<String>?
            func narrow(_ found: Set<String>) { ids = ids?.intersection(found) ?? found }
            for group in reading.people { narrow(group.reduce(into: []) { $0.formUnion(people[$1] ?? []) }) }
            for group in reading.places { narrow(await NoteBook.shared.photos(at: group)) }
            var words: [String: Float]?
            if reading.hasWords {
                var hits = await NoteBook.shared.hits(reading.terms, meaning: reading.meaning)
                // What is only a second guess has to be right.
                if reading.meaning.isEmpty { hits.removeAll { $0.kind == .some } }
                let found = Dictionary(hits.enumerated().map { ($1.id, rank($1, at: Float($0) / Float(hits.count))) }) { min($0, $1) }
                narrow(Set(found.keys))
                words = found
            }
            guard !Task.isCancelled else { return [:] }
            func add(_ id: String, _ date: Date?) {
                guard !locked.contains(id), ids?.contains(id) != false, reading.weekdays.isEmpty || date.map({ reading.weekdays.contains(Calendar.current.component(.weekday, from: $0)) }) == true else { return }
                result[id] = min(result[id] ?? .infinity, words?[id] ?? 0)
            }
            let assets = ids.map { reading.fetch(among: $0) } ?? PhotoSource.search(reading).fetch()
            assets.enumerateObjects { asset, _, _ in add(asset.localIdentifier, asset.creationDate) }
            for photo in backup where reading.matches(photo) { add(PhotoItem.backup(photo).id, photo.date) }
        }
        return result.values.contains { $0 < partly } ? result.filter { $0.value < partly } : result
    }

    private static func rank(_ hit: SearchHit, at position: Float) -> Float {
        switch hit.kind {
        case .all: 0
        case .meaning: 1 + position / 2
        case .some: partly + 1 - hit.score
        }
    }
}
