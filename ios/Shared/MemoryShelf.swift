import Foundation

/// What the widget may show: a few small pictures in a folder both share. The app writes it, the widget only reads.
nonisolated struct MemoryShelf: Codable, Sendable, Equatable {
    struct Entry: Codable, Sendable, Equatable {
        /// Start of the day on which it is shown.
        let day: Date
        let yearsAgo: Int
        /// Name of the picture in the folder.
        let picture: String
    }

    var entries: [Entry] = []
    /// Start of the first day that is not prepared any more.
    var end = Date.distantPast
    /// Switched off in the app, the widget then shows nothing at all.
    var isOff = false

    /// Largest side of a picture. More does not fit into the memory a widget gets.
    static let pixels = 900
    static let link = URL(string: "app-memories://today")!

    static var folder: URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "AppGroup") as? String else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?.appending(path: "Memories", directoryHint: .isDirectory)
    }

    static func load(from folder: URL? = folder) -> MemoryShelf? {
        guard let folder, let data = try? Data(contentsOf: folder.appending(path: "entries.json")) else { return nil }
        return try? JSONDecoder().decode(MemoryShelf.self, from: data)
    }
}
