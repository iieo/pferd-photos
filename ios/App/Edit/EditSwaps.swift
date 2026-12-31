import Foundation
import PhotoClient

/// Albums, links and televisions show single files. After an edit they have to show the new version, or a covered face
/// would still be visible there. Noted here until the server has confirmed it.
enum EditSwaps {
    private struct Swap: Codable, Equatable {
        let new: String
        var old: Set<String>
        /// Where the new one still has to go in. Kept, because the old one is gone from there by then.
        var albums: Set<String> = []
    }

    private static let key = "editSwaps"
    private static var isRunning = false

    private static var open: [Swap] {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([Swap].self, from: $0) } ?? [] }
        set { if newValue.isEmpty { UserDefaults.standard.removeObject(forKey: key) } else { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) } }
    }

    static func note(_ new: String, instead old: [String]) {
        let old = Set(old).subtracting([new])
        guard !old.isEmpty else { return }
        // Going back to an earlier version turns an older note around.
        var all = open.map { Swap(new: $0.new, old: $0.old.subtracting([new]), albums: $0.albums) }
        let turned = all.filter { old.contains($0.new) }
        all.removeAll { old.contains($0.new) }
        if let index = all.firstIndex(where: { $0.new == new }) { all[index].old.formUnion(old) } else { all.append(Swap(new: new, old: old)) }
        if let index = all.firstIndex(where: { $0.new == new }) { for swap in turned { all[index].old.formUnion(swap.old.subtracting([new])); all[index].albums.formUnion(swap.albums) } }
        open = all
    }

    static func forget(_ new: String) { open.removeAll { $0.new == new } }

    /// Returns how many still have to wait.
    @discardableResult
    static func run(_ session: PhotoSession) async -> Int {
        guard !open.isEmpty, !isRunning else { return open.count }
        isRunning = true
        defer { isRunning = false }
        guard let uploads = try? await session.uploads() else { return open.count }
        let waiting = Set(uploads.filter { $0.error != "album_on_hold" }.map(\.fileId))
        for swap in open where !waiting.contains(swap.new) {
            do {
                try await replace(swap, session)
                // Unless another version was noted meanwhile.
                open.removeAll { $0.new == swap.new && $0.old == swap.old }
            } catch {
                continue
            }
        }
        return open.count
    }

    private static func replace(_ swap: Swap, _ session: PhotoSession) async throws {
        var swap = swap
        guard let new = try await file(swap.new, session) else { return }
        for old in swap.old { if let albums = try await file(old, session)?.albumIds { swap.albums.formUnion(albums) } }
        keep(swap)
        for album in swap.albums {
            do {
                // The old one leaves first: rather nothing for a moment than what should not be seen.
                try await session.removeFromAlbum(id: album, fileIds: Array(swap.old))
                if !new.albumIds.contains(album) { _ = try await session.addToAlbum(id: album, fileIds: [swap.new], leaveOutUnsafe: true) }
            } catch ClientError.NotFound, ClientError.Forbidden {
                // The album is gone, or it takes nothing from this account anymore.
            }
            swap.albums.remove(album)
            keep(swap)
        }
    }

    private static func keep(_ swap: Swap) { if let index = open.firstIndex(where: { $0.new == swap.new }) { open[index] = swap } }

    /// `nil` when it was deleted for good.
    private static func file(_ id: String, _ session: PhotoSession) async throws -> FileDetails? {
        do { return try await session.file(id: id) } catch ClientError.NotFound { return nil }
    }
}
