import Foundation
import Observation
import PhotoClient
import Photos

/// Puts new photos of chosen folders or days into an album. Only this device knows the rules, and only what the backup has
/// saved already is shared.
@Observable
final class AutoSharing {
    static let shared = AutoSharing()

    nonisolated enum Choice: Codable, Hashable, Sendable {
        case folders(Set<String>)
        case days(from: Date, to: Date)
    }

    nonisolated struct Rule: Codable, Equatable, Sendable {
        let album: String
        let choice: Choice
        /// Shared once or there from the start. A photo somebody takes out of the album does not come back.
        var handled: Set<String>
    }

    private(set) var rules: [Rule]
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private let file: URL

    init(file: URL = BackupFiles.data.appending(path: "autoshare.json")) {
        self.file = file
        rules = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Rule].self, from: $0) } ?? []
    }

    func rule(for album: String) -> Rule? { rules.first { $0.album == album } }

    func turnOn(_ choice: Choice, for album: String, withExisting: Bool) async throws {
        let handled = withExisting ? [] : await Self.photos(choice)
        rules.removeAll { $0.album == album }
        rules.append(Rule(album: album, choice: choice, handled: handled))
        do { try save() } catch {
            // Without a file the next start would not know what was there before.
            rules.removeAll { $0.album == album }
            throw error
        }
        await run()
    }

    func turnOff(_ album: String) throws {
        rules.removeAll { $0.album == album }
        try save()
    }

    func forget() {
        rules = []
        try? FileManager.default.removeItem(at: file)
    }

    func run() async {
        let account = Account.shared
        guard !isRunning, !rules.isEmpty, let session = account.session else { return }
        isRunning = true
        defer { isRunning = false }
        var hasShared = false
        for rule in rules {
            guard let snapshot = account.snapshot else { return }
            guard let album = snapshot.albums.first(where: { $0.id == rule.album }) else {
                try? turnOff(rule.album)
                continue
            }
            guard album.canAdd, album.hold == nil else { continue }
            let new = await Self.photos(rule.choice).subtracting(rule.handled).compactMap { photo in snapshot.names.saved[photo].map { (photo, $0) } }
                .filter { !snapshot.archived.contains($0.1) && !snapshot.trashed.contains($0.1) }
            guard !new.isEmpty else { continue }
            let files = new.map(\.1)
            do {
                do { _ = try await session.addToAlbum(id: rule.album, fileIds: files, leaveOutUnsafe: false) } catch ClientError.LocationNotRemoved(let count) {
                    _ = try await session.addToAlbum(id: rule.album, fileIds: files, leaveOutUnsafe: true)
                    account.setLeftOut(account.leftOutCount + Int(count))
                }
            } catch { continue }
            hasShared = true
            // Turned off or changed while the photos were on their way.
            guard let index = rules.firstIndex(where: { $0.album == rule.album && $0.choice == rule.choice }) else { continue }
            rules[index].handled.formUnion(new.map(\.0))
            try? save()
        }
        if hasShared { await account.reload() }
    }

    private func save() throws {
        guard !rules.isEmpty else {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return
        }
        try JSONEncoder().encode(rules).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Photos of this device by their identifier. Hidden ones are never among them.
    @concurrent
    nonisolated static func photos(_ choice: Choice) async -> Set<String> {
        var found = Set<String>()
        func collect(_ result: PHFetchResult<PHAsset>) { result.enumerateObjects { asset, _, _ in found.insert(asset.localIdentifier) } }
        switch choice {
        case .folders(let ids):
            for id in ids { if let folder = PhotoSource.album(id) { collect(PHAsset.fetchAssets(in: folder, options: nil)) } }
        case .days(let from, let to):
            let calendar = Calendar.current
            let options = PHFetchOptions()
            let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: to)) ?? to
            options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@", calendar.startOfDay(for: from) as NSDate, end as NSDate)
            collect(PHAsset.fetchAssets(with: options))
        }
        return found
    }
}
