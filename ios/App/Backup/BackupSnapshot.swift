import Foundation
import PhotoClient

/// What the backup contained after the last sync. Read once from the local database.
nonisolated struct BackupSnapshot: Sendable {
    var library: [BackupPhoto] = []
    var favorites: Set<String> = []
    var archived: Set<String> = []
    var trashed: Set<String> = []
    var names = BackupNames()
    var stacks: [String: [String]] = [:]
    var albums: [Album] = []

    @concurrent
    static func load(_ session: PhotoSession) async throws -> BackupSnapshot {
        async let library = photos(session, .library)
        async let favorites = photos(session, .favorites)
        async let archived = photos(session, .archive)
        async let trashed = photos(session, .trash)
        async let names = BackupNames.load(session)
        async let stacks = session.stacks()
        async let albums = session.albums()
        var snapshot = BackupSnapshot()
        snapshot.library = try await library
        snapshot.favorites = Set(try await favorites.map(\.fileID))
        snapshot.archived = Set(try await archived.map(\.fileID))
        snapshot.trashed = Set(try await trashed.map(\.fileID))
        snapshot.names = try await names
        // Similar photos are separate photos, only versions and bursts are treated as one.
        let known = try await stacks.filter { $0.source != .similar }
        snapshot.stacks = Dictionary(known.map { ($0.id, $0.fileIds) }) { $1 }
        let bursts = Set(known.filter { $0.source == .burst }.map(\.id))
        if !bursts.isEmpty {
            for index in snapshot.library.indices where snapshot.library[index].stackID.map(bursts.contains) == true { snapshot.library[index].isBurst = true }
        }
        for info in try await albums {
            snapshot.albums.append(Album(info, cover: try await cover(of: info, session)))
        }
        return snapshot
    }

    @concurrent
    static func photos(_ session: PhotoSession, _ scope: TimelineScope) async throws -> [BackupPhoto] {
        let timeline = try await session.timeline(scope: scope)
        return timeline.items(offset: 0, limit: timeline.count()).map(BackupPhoto.init)
    }

    private static func cover(of album: AlbumInfo, _ session: PhotoSession) async throws -> PhotoItem? {
        guard album.count > 0 else { return nil }
        let timeline = try await session.timeline(scope: .album(albumId: album.id))
        let position = album.coverFileId.flatMap(timeline.position) ?? 0
        return timeline.items(offset: position, limit: 1).first.map { .backup(BackupPhoto($0)) }
    }

    /// All files that belong to what is shown as one photo, such as the original of an edited one.
    func wholeStack(of photo: BackupPhoto) -> [String] {
        photo.stackID.flatMap { stacks[$0] } ?? [photo.fileID]
    }

    func wholeStack(ofFile id: String) -> [String] {
        stacks.values.first { $0.contains(id) } ?? [id]
    }
}
