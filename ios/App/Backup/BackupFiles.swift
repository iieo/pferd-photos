import Foundation

/// Folders of the backup. None of them is part of the device backup, everything in them comes back from the server.
nonisolated enum BackupFiles {
    static let data = URL.applicationSupportDirectory.appending(path: "Backup", directoryHint: .isDirectory)
    static let cache = URL.cachesDirectory.appending(path: "Backup", directoryHint: .isDirectory)
    /// Copies of originals until they are sent. Inside `data`, so that the upload queue finds them after an app update.
    static let exports = data.appending(path: "exports", directoryHint: .isDirectory)
    /// The same for files of an import. They have no photo on this device they could be copied from again.
    static let imports = data.appending(path: "imports", directoryHint: .isDirectory)
    static let ledger = data.appending(path: "ledger.jsonl")

    static var exists: Bool { FileManager.default.fileExists(atPath: data.path) }

    static func prepare() throws {
        // Readable while the phone is locked in a pocket, but not before it was unlocked once after a restart.
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        for folder in [data, cache, exports, imports] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: protection)
            var folder = folder
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
        }
    }

    static func removeNotes() {
        for place in [ledger, exports, imports] { try? FileManager.default.removeItem(at: place) }
        try? prepare()
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: data)
        try? FileManager.default.removeItem(at: cache)
    }

    static func sum(_ sizes: some Sequence<UInt64>) -> UInt64 {
        sizes.reduce(0) { let (sum, isTooLarge) = $0.addingReportingOverflow($1); return isTooLarge ? .max : sum }
    }

    /// Leaves some space for the system.
    static func hasRoom(for bytes: UInt64) -> Bool { Int64(clamping: bytes) < freeBytes - (500 << 20) }

    static var freeBytes: Int64 {
        let values = try? URL.applicationSupportDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? .max
    }
}
