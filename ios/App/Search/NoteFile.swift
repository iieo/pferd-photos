import CryptoKit
import Foundation

/// What the search knows about one photo.
nonisolated struct PhotoNote: Codable, Sendable, Equatable {
    /// `PhotoItem.id`
    var id: String
    /// When the photo was last changed.
    var version: Int64?
    var motifs: [String] = []
    /// `nil` until the picture was read.
    var text: String?
    /// File name and description.
    var name: String?
    var place: String?
    var hash: UInt64?
    var score: Float?
    /// See `Sharpness`. `-1` when the picture shows too little to tell, `nil` when nobody has looked yet.
    var blur: Float?
    /// The photo taken right before this one, when both show the same.
    var older: String?
    /// The person took this photo out of its stack.
    var isAlone = false
    /// The person wants this photo on top of its stack.
    var isBest = false
    /// Of all original files.
    var sum: String?
    /// The rows of this photo in the `MeaningFile`.
    var meaning: UInt32?
    /// A QR code can be seen. `nil` when nobody has looked yet.
    var hasCode: Bool?
    var isRemoved = false
}

/// The notes on the disk, encrypted with a key that never leaves this device. New ones are appended.
nonisolated struct NoteFile {
    static let folder = URL.applicationSupportDirectory.appending(path: "Search", directoryHint: .isDirectory)
    private static let associated = Data("photo-notes-1".utf8)

    let url: URL
    private let key: SymmetricKey
    private var stored = 0

    init(url: URL = folder.appending(path: "notes.bin"), key: Data) {
        self.url = url
        self.key = SymmetricKey(data: key)
    }

    mutating func load() -> [String: PhotoNote] {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return [:] }
        var notes: [String: PhotoNote] = [:]
        var position = 0
        stored = 0
        while position + 4 <= data.count {
            let length = data[position..<position + 4].reduce(0) { $0 << 8 | Int($1) }
            position += 4
            // A crash can cut off the last part. Its photos are looked at again.
            guard length > 0, position + length <= data.count,
                  let box = try? AES.GCM.SealedBox(combined: data[position..<position + length]),
                  let plain = try? AES.GCM.open(box, using: key, authenticating: Self.associated),
                  let part = try? JSONDecoder().decode([PhotoNote].self, from: plain) else {
                try? write(Array(notes.values))
                return notes
            }
            position += length
            stored += part.count
            for note in part { notes[note.id] = note.isRemoved ? nil : note }
        }
        if stored > 2000, stored > notes.count * 2 { try? write(Array(notes.values)) }
        return notes
    }

    mutating func append(_ notes: [PhotoNote]) throws {
        guard !notes.isEmpty else { return }
        guard FileManager.default.fileExists(atPath: url.path) else { return try write(notes) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: seal(notes))
        stored += notes.count
    }

    private mutating func write(_ notes: [PhotoNote]) throws {
        try Self.prepare(url.deletingLastPathComponent())
        var data = Data()
        for start in stride(from: 0, to: notes.count, by: 500) { data += try seal(Array(notes[start..<min(start + 500, notes.count)])) }
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        stored = notes.count
    }

    private func seal(_ notes: [PhotoNote]) throws -> Data {
        guard let sealed = try AES.GCM.seal(JSONEncoder().encode(notes), using: key, authenticating: Self.associated).combined else { throw CocoaError(.fileWriteUnknown) }
        return withUnsafeBytes(of: UInt32(sealed.count).bigEndian) { Data($0) } + sealed
    }

    static func prepare(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var folder = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }
}
