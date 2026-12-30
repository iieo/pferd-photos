import Foundation

nonisolated enum ImportFiles {
    static let folder = URL.applicationSupportDirectory.appending(path: "Import", directoryHint: .isDirectory)
    /// Copies that are on their way into the library.
    static let work = folder.appending(path: "work", directoryHint: .isDirectory)
    static let job = folder.appending(path: "job.json")
    static let log = folder.appending(path: "done.jsonl")

    static func prepare() throws {
        for folder in [folder, work] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
        var place = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try place.setResourceValues(values)
    }

    static func removeAll() { try? FileManager.default.removeItem(at: folder) }

    /// Also loads files that are only in iCloud Drive.
    static func read(_ url: URL) throws -> Data {
        var result: Result<Data, any Error> = .failure(CocoaError(.fileReadUnknown))
        var problem: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, error: &problem) { url in result = Result { try Data(contentsOf: url) } }
        if let problem { throw problem }
        return try result.get()
    }

    @concurrent
    static func copy(_ item: ImportItem, from archives: [ZipFile], to folder: URL) async throws -> URL {
        let target = folder.appending(path: UUID().uuidString).appendingPathExtension((item.name as NSString).pathExtension)
        switch item.location {
        case .archive(let index, let entry): try archives[index].extract(entry, to: target)
        case .file(let url):
            var problem: NSError?
            var failure: (any Error)?
            NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &problem) { url in
                do { try FileManager.default.copyItem(at: url, to: target) } catch { failure = error }
            }
            if let error = problem ?? failure {
                try? FileManager.default.removeItem(at: target)
                throw error
            }
        }
        return target
    }
}

/// What was chosen, so that an import can go on after the app was closed.
nonisolated struct ImportJob: Codable, Sendable {
    enum Target: String, Codable, Sendable { case library, backup }

    /// Lets the app open the folder or archive again.
    var places: [Data]
    var target: Target
    /// Album name to its id in the backup. New ones are made for every import, an existing one could be shared.
    var albums: [String: String] = [:]
    /// Server and account an import into the backup was started for.
    var owner: String?

    static func load() -> ImportJob? { (try? Data(contentsOf: ImportFiles.job)).flatMap { try? JSONDecoder().decode(ImportJob.self, from: $0) } }

    func save() throws {
        try JSONEncoder().encode(self).write(to: ImportFiles.job, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// What happened to one file. Every one is written down at once.
nonisolated struct ImportEntry: Codable, Sendable, Equatable {
    enum Outcome: String, Codable, Sendable, CaseIterable {
        case added, existing
        /// The other half of a Live Photo that came with its photo.
        case joined
        case unreadable, unsupported, refused
    }

    let id: String
    let name: String
    var outcome: Outcome
    /// In the backup.
    var file: String?
    /// Follow once the file has arrived.
    var caption: String?
    var isFavorite: Bool?
    var isArchived: Bool?
    /// The photo library has no place for captions that other apps can write.
    var hasLostCaption: Bool?
    var hasNoDate: Bool?
    var isSettled: Bool?

    var hasWork: Bool { file != nil && isSettled != true && (caption != nil || isFavorite == true || isArchived == true) }
    var isIn: Bool { [.added, .existing, .joined].contains(outcome) }
}

nonisolated struct ImportLog: Sendable {
    private(set) var entries: [String: ImportEntry] = [:]
    private let url: URL

    init(_ url: URL = ImportFiles.log) {
        self.url = url
        guard let data = try? Data(contentsOf: url) else { return }
        let decoder = JSONDecoder()
        for line in data.split(separator: UInt8(ascii: "\n")) {
            if let entry = try? decoder.decode(ImportEntry.self, from: line) { entries[entry.id] = entry }
        }
    }

    /// Throws when it cannot be written down, because the photo would come a second time later.
    mutating func add(_ entry: ImportEntry) throws {
        var data = try JSONEncoder().encode(entry)
        data.append(UInt8(ascii: "\n"))
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: url, options: .completeFileProtectionUntilFirstUserAuthentication)
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        // After a crash the last line can be cut off, the next one must not continue it.
        let end = try handle.seekToEnd()
        if end > 0 {
            try handle.seek(toOffset: end - 1)
            if try handle.read(upToCount: 1) != Data([UInt8(ascii: "\n")]) { try handle.write(contentsOf: Data([UInt8(ascii: "\n")])) }
        }
        try handle.write(contentsOf: data)
        entries[entry.id] = entry
    }
}
