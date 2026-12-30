import PhotoClient

/// What the backup knows about the names of this device, the only source for "saved".
/// See `AssetPart` for how the names are formed.
nonisolated struct BackupNames: Sendable {
    /// Confirmed by the server.
    var saved: [String: String] = [:]
    /// In the queue, also when an older version is already saved.
    private(set) var waiting: Set<String> = []
    /// Saved once, now in the trash, deleted or not readable. Never saved again without being asked.
    private(set) var gone: [String: String] = [:]

    init() {}

    init(_ files: [LocalFile]) {
        for file in files {
            switch file.state {
            case .saved: saved[file.localId] = file.fileId
            case .waiting: waiting.insert(file.localId)
            case .gone: gone[file.localId] = file.fileId
            }
        }
    }

    /// Takes a moment for a large library.
    @concurrent
    static func load(_ session: PhotoSession) async throws -> BackupNames { BackupNames(try await session.localFiles()) }

    func hasAll(_ names: [String]) -> Bool { names.allSatisfy { saved[$0] != nil } }
}
