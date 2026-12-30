import Photos
import PhotoClient

/// A photo in the backup. Everything the grid needs without asking the database again.
nonisolated struct BackupPhoto: Hashable, Sendable {
    let fileID: String
    let isVideo: Bool
    let date: Date
    let width: Int
    let height: Int
    let duration: TimeInterval
    let isFavorite: Bool
    let isLive: Bool
    /// Otherwise somebody else has put it into a shared album.
    let isOwn: Bool
    let stackID: String?
    /// Stands for all shots of a burst.
    var isBurst = false
    /// A ThumbHash.
    let tiny: Data?

    init(_ item: TimelineItem) {
        fileID = item.id
        isVideo = item.kind == .video
        date = Date(milliseconds: item.takenAt)
        width = Int(item.width)
        height = Int(item.height)
        duration = TimeInterval(item.durationMs ?? 0) / 1000
        isFavorite = item.isFavorite
        isLive = item.liveVideoId != nil
        isOwn = item.isOwn
        stackID = item.stackId
        tiny = item.tiny
    }
}

nonisolated enum PhotoItem: Hashable, Sendable, Identifiable {
    /// In the photo library of this device, saved or not.
    case device(PHAsset)
    /// Only in the backup, or shown as part of it.
    case backup(BackupPhoto)

    static let backupPrefix = "backup:"

    var id: String {
        switch self {
        case .device(let asset): asset.localIdentifier
        case .backup(let photo): Self.backupPrefix + photo.fileID
        }
    }

    var asset: PHAsset? { if case .device(let asset) = self { asset } else { nil } }
    var backup: BackupPhoto? { if case .backup(let photo) = self { photo } else { nil } }

    /// Only its owner can change it, delete it or put it into other albums.
    var isOwn: Bool { backup?.isOwn ?? true }

    var date: Date? {
        switch self {
        case .device(let asset): asset.creationDate
        case .backup(let photo): photo.date
        }
    }

    var isVideo: Bool {
        switch self {
        case .device(let asset): asset.mediaType == .video
        case .backup(let photo): photo.isVideo
        }
    }

    var duration: TimeInterval {
        switch self {
        case .device(let asset): asset.duration
        case .backup(let photo): photo.duration
        }
    }

    var isFavorite: Bool {
        switch self {
        case .device(let asset): asset.isFavorite
        case .backup(let photo): photo.isFavorite
        }
    }

    var pixels: (width: Int, height: Int) {
        switch self {
        case .device(let asset): (asset.pixelWidth, asset.pixelHeight)
        case .backup(let photo): (photo.width, photo.height)
        }
    }
}

nonisolated extension PhotoItem {
    /// `PHAsset` only compares its identifier, views would then not notice a new heart or date.
    static func == (one: PhotoItem, other: PhotoItem) -> Bool {
        switch (one, other) {
        case (.device(let one), .device(let other)):
            one === other || (one.localIdentifier == other.localIdentifier && one.isFavorite == other.isFavorite && one.creationDate == other.creationDate && one.modificationDate == other.modificationDate)
        case (.backup(let one), .backup(let other)): one == other
        default: false
        }
    }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

nonisolated extension Date {
    init(milliseconds: Int64) { self.init(timeIntervalSince1970: TimeInterval(milliseconds) / 1000) }
    var milliseconds: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
}
