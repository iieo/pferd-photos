import Foundation

/// What this device remembers about its own photos, apart from the names the library keeps itself.
/// Every change is appended as one line, so a large library does not have to be written again.
nonisolated struct BackupLedger: Sendable {
    struct Entry: Codable, Sendable, Equatable {
        /// `PHAsset.localIdentifier`
        var id: String
        /// See `AssetExport.signature`
        var signature: String
        var modified: Date?
        /// Names of all files of this photo.
        var names: [String]
        /// All files have arrived and belong together.
        var isSettled = false
        /// The heart both sides agreed on last.
        var favorite: Bool?
        /// The date of the photo here that the backup knows.
        var taken: Int64?
        /// Its backup lies in the trash.
        var isTrashed = false
        /// Its backup was deleted for good. It is not saved again unless the person wants it.
        var isExcluded = false
        var hasSmallVideo = false
        /// The version of the app whose small video the client did not take. The next one tries again.
        var refusedSmallVideo: String?
        /// Its upload goes on although its album is not chosen: the person asked for it, or it is a newer version of a saved photo.
        var isKept: Bool?
    }

    private(set) var entries: [String: Entry] = [:]
    private let url: URL
    private var lines = 0

    init(url: URL) {
        self.url = url
        guard let text = try? Data(contentsOf: url) else { return }
        let decoder = JSONDecoder()
        for line in text.split(separator: UInt8(ascii: "\n")) {
            lines += 1
            // The last line can be cut off after a crash. Its photo is then simply compared again.
            if let entry = try? decoder.decode(Entry.self, from: line) { entries[entry.id] = entry }
        }
        if lines > 1000, lines > entries.count * 2 { rewrite() }
    }

    subscript(id: String) -> Entry? { entries[id] }

    /// For everything that took a while: only the given fields change, the rest may have become newer meanwhile.
    mutating func update(_ ids: [String], _ change: (inout Entry) -> Void) {
        set(ids.compactMap { id in
            guard var entry = entries[id] else { return nil }
            change(&entry)
            return entry
        })
    }

    mutating func set(_ changed: [Entry]) {
        let changed = changed.filter { entries[$0.id] != $0 }
        guard !changed.isEmpty else { return }
        for entry in changed { entries[entry.id] = entry }
        let data = Self.encode(changed)
        lines += changed.count
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            if (try? handle.seekToEnd()) != nil, (try? handle.write(contentsOf: data)) != nil { return }
        }
        rewrite()
    }

    private mutating func rewrite() {
        try? Self.encode(Array(entries.values)).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        lines = entries.count
    }

    private static func encode(_ entries: [Entry]) -> Data {
        let encoder = JSONEncoder()
        var data = Data()
        for entry in entries {
            guard let line = try? encoder.encode(entry) else { continue }
            data.append(line)
            data.append(UInt8(ascii: "\n"))
        }
        return data
    }
}
