import Foundation

/// Files from other apps on their way into this one. The share extension puts them into a folder both can reach, the app
/// takes them out. No key and no token is ever in there.
nonisolated struct ShareBox: Sendable {
    /// Where one round of sharing goes. Written last, so a folder without it is not complete.
    struct Job: Codable, Sendable, Equatable {
        struct File: Codable, Sendable, Equatable {
            /// Inside the folder of the job, given by this app.
            let file: String
            /// As the other app called it.
            let name: String
            /// In the photo library, once it has arrived there.
            var asset: String?
        }

        struct Album: Codable, Sendable, Equatable {
            let id: String
            let title: String
            let isBackup: Bool
            var isShared = false
        }

        var created = Date.now
        /// `nil` means only into "Fotos".
        var album: Album?
        var files: [File]
    }

    /// What the extension may offer. Without this list there is only "Fotos".
    struct Choices: Codable, Sendable, Equatable {
        var albums: [Job.Album] = []
        /// The app lock is on, so names stay in the app.
        var areHidden = false
    }

    enum Failure: Error { case notAvailable, full, unsupported, tooLarge, tooMany }

    static let maximumFiles = 100
    static let maximumBytes: Int64 = 8 << 30
    /// Whatever waits here, not only one round.
    static let maximumWaiting: Int64 = 16 << 30
    private static let neededFreeBytes: Int64 = 500 << 20
    private static let list = "job.json"

    let folder: URL

    init(folder: URL) { self.folder = folder }

    init?() {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "AppGroup") as? String,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        folder = container.appending(path: "Shared", directoryHint: .isDirectory)
    }

    private var jobs: URL { folder.appending(path: "jobs", directoryHint: .isDirectory) }
    private var choices: URL { folder.appending(path: "albums.json") }

    /// Also readable while the phone is locked, because the app may take the files over in the background. Never part of a device backup.
    private func prepare() throws {
        for place in [folder, jobs] {
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
        var place = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try place.setResourceValues(values)
    }

    // MARK: Putting in

    func begin() throws -> URL {
        try prepare()
        let new = jobs.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return new
    }

    /// Copies one file without reading it into memory.
    func add(_ source: URL, called name: String?, to job: URL) throws -> Job.File {
        let values = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize, size > 0 else { throw Failure.unsupported }
        guard Int64(size) <= Self.maximumBytes else { throw Failure.tooLarge }
        let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        guard Int64(size) + Self.neededFreeBytes < free ?? .max, Int64(size) + waitingBytes <= Self.maximumWaiting else { throw Failure.full }
        let file = Job.File(file: UUID().uuidString + "." + Self.ending(source.pathExtension), name: Self.clean(name ?? source.lastPathComponent))
        let target = job.appending(path: file.file)
        try FileManager.default.copyItem(at: source, to: target)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication, .posixPermissions: 0o600], ofItemAtPath: target.path)
        return file
    }

    func save(_ job: Job, in folder: URL) throws {
        try JSONEncoder().encode(job).write(to: folder.appending(path: Self.list), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    // MARK: Taking out

    /// Oldest first. What was never finished is removed after an hour, the extension is long gone by then.
    func waiting(now: Date = .now) -> [(folder: URL, job: Job)] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: jobs, includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey])) ?? []
        var found: [(folder: URL, job: Job)] = []
        for folder in folders {
            let values = try? folder.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey])
            if values?.isDirectory == true, let data = try? Data(contentsOf: folder.appending(path: Self.list)), let job = try? JSONDecoder().decode(Job.self, from: data), job.files.count <= Self.maximumFiles {
                found.append((folder, job))
            } else if now.timeIntervalSince(values?.creationDate ?? .distantPast) > 3600 { try? FileManager.default.removeItem(at: folder) }
        }
        return found.sorted { $0.job.created < $1.job.created }
    }

    /// Only a plain file of this folder, whatever the list says.
    static func url(of file: Job.File, in folder: URL) -> URL? {
        guard !file.file.isEmpty, !file.file.hasPrefix("."), !file.file.contains("/") else { return nil }
        let url = folder.appending(path: file.file, directoryHint: .notDirectory)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]), values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
        return url
    }

    func remove(_ job: URL) { try? FileManager.default.removeItem(at: job) }

    func removeAll() { try? FileManager.default.removeItem(at: folder) }

    var waitingBytes: Int64 {
        var bytes: Int64 = 0
        let files = FileManager.default.enumerator(at: jobs, includingPropertiesForKeys: [.fileSizeKey])
        while let url = files?.nextObject() as? URL { bytes += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return bytes
    }

    // MARK: Albums

    func loadChoices() -> Choices { (try? Data(contentsOf: choices)).flatMap { try? JSONDecoder().decode(Choices.self, from: $0) } ?? Choices() }

    /// Somebody only shares with the phone unlocked, so the names need no weaker protection.
    func save(_ new: Choices) throws {
        guard new != Choices() else { return removeChoices() }
        try prepare()
        try JSONEncoder().encode(new).write(to: choices, options: [.atomic, .completeFileProtection])
    }

    func removeChoices() { try? FileManager.default.removeItem(at: choices) }

    // MARK: Names

    /// Other apps choose the names, so nothing of a path and nothing invisible stays in them.
    static func clean(_ name: String) -> String {
        let last = name.split(whereSeparator: { $0 == "/" || $0 == "\\" || $0 == ":" }).last.map(String.init) ?? ""
        let invisible = CharacterSet.controlCharacters.union(.illegalCharacters).union(.newlines)
        let plain = String(String.UnicodeScalarView(last.unicodeScalars.filter { !invisible.contains($0) && $0.properties.generalCategory != .format })).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard plain.utf8.count > 200 else { return plain.isEmpty ? "Foto" : plain }
        let ending = ending((plain as NSString).pathExtension)
        var stem = (plain as NSString).deletingPathExtension
        while stem.utf8.count > 180 { stem.removeLast() }
        return stem + "." + ending
    }

    private static func ending(_ text: String) -> String {
        let plain = text.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return plain.isEmpty || plain.count > 8 ? "bin" : plain
    }
}
