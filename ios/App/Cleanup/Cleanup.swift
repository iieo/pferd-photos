import Observation
import Photos

/// What probably nobody needs anymore. Favorites, archived and locked photos are never among it, and nothing is deleted by itself.
nonisolated enum Cleanup {
    enum Kind: String, CaseIterable, Hashable, Sendable { case videos, blurred, screenshots }

    static let largeVideo: Int64 = 50_000_000
    static let screenshotDays = 30

    /// What counts for the decision, so that it can be checked without a photo library.
    struct Facts {
        var isVideo = false
        var isFavorite = false
        var isScreenshot = false
        /// Blurred on purpose, or several shots behind one picture.
        var isPortraitOrBurst = false
        var date: Date?
        var bytes: Int64?
        var isBlurred = false
    }

    static func fits(_ photo: Facts, _ kind: Kind, now: Date = .now) -> Bool {
        guard !photo.isFavorite else { return false }
        return switch kind {
        case .videos: photo.isVideo && (photo.bytes ?? 0) >= largeVideo
        case .blurred: !photo.isVideo && photo.isBlurred && !photo.isPortraitOrBurst && !photo.isScreenshot
        case .screenshots: photo.isScreenshot && photo.date.map { $0 < now.addingTimeInterval(-Double(screenshotDays) * 86400) } ?? false
        }
    }

    /// What is on the screen keeps its place, new ones come after it.
    static func settled<ID: Hashable>(_ new: [ID], after shown: [ID]) -> [ID] {
        let present = Set(new), known = Set(shown)
        return shown.filter(present.contains) + new.filter { !known.contains($0) }
    }
}

nonisolated extension Cleanup.Facts {
    init(_ asset: PHAsset, bytes: Int64? = nil, isBlurred: Bool = false) {
        isVideo = asset.mediaType == .video
        isFavorite = asset.isFavorite
        isScreenshot = asset.mediaSubtypes.contains(.photoScreenshot)
        isPortraitOrBurst = asset.mediaSubtypes.contains(.photoDepthEffect) || asset.representsBurst || asset.burstIdentifier != nil
        date = asset.creationDate
        (self.bytes, self.isBlurred) = (bytes, isBlurred)
    }
}

/// Finds the photos and adds up their sizes, one kind after the other.
@Observable
final class CleanupFinder {
    struct Found {
        /// Large videos by size, everything else newest first.
        var items: [PhotoItem] = []
        var bytes: [String: Int64] = [:]
        var isMeasured = false
        /// Videos of which iOS does not say how large they are.
        var unknown = 0

        /// Of the given photos, and whether one is missing in it.
        func sum(_ ids: some Sequence<String>) -> (bytes: Int64, isComplete: Bool) {
            ids.reduce((0, true)) { sum, id in bytes[id].map { (sum.0 + $0, sum.1) } ?? (sum.0, false) }
        }
    }

    private(set) var found: [Cleanup.Kind: Found] = [:]

    func find(in library: PhotoLibrary) async {
        await LockedAlbums.shared.ready()
        for kind in Cleanup.Kind.allCases {
            guard !Task.isCancelled else { return }
            await find(kind, in: library)
        }
    }

    private func find(_ kind: Cleanup.Kind, in library: PhotoLibrary) async {
        let kinds: Set<SearchQuery.Kind> = switch kind {
        case .videos: [.videos]
        case .screenshots: [.screenshots]
        case .blurred: []
        }
        let list = await library.list(.search(SearchQuery(kinds: kinds, leavesOutArchive: true)))
        let locked = LockedAlbums.shared.photos
        let blurred = kind == .blurred ? await NoteBook.shared.blurred() : []
        guard !Task.isCancelled else { return }
        if kind == .blurred, blurred.isEmpty { return found[kind] = Found(isMeasured: true) }
        let assets = await Self.assets(of: list) { asset in
            guard asset.canPerform(.delete), !locked.contains(asset.localIdentifier) else { return false }
            return kind == .videos ? asset.mediaType == .video && !asset.isFavorite : Cleanup.fits(.init(asset, isBlurred: blurred.contains(asset.localIdentifier)), kind)
        }
        guard !Task.isCancelled else { return }
        // Once everything was measured, the former result stays until the new one is complete. Only what is gone leaves right away.
        let wasMeasured = found[kind]?.isMeasured == true
        if wasMeasured, let items = found[kind]?.items {
            let present = Set(assets.map(\.localIdentifier))
            if !items.allSatisfy({ present.contains($0.id) }) { found[kind]?.items = items.filter { present.contains($0.id) } }
        }
        var new = Found(bytes: found[kind]?.bytes ?? [:])
        func show() {
            if kind == .videos {
                let bytes = new.bytes
                new.items = assets.filter { Cleanup.fits(.init($0, bytes: bytes[$0.localIdentifier]), .videos) }.map(PhotoItem.device)
                    .sorted { (bytes[$0.id] ?? 0, $1.id) > (bytes[$1.id] ?? 0, $0.id) }
            } else { new.items = assets.map(PhotoItem.device) }
            found[kind] = new
        }
        if !wasMeasured { show() }
        for (index, asset) in assets.enumerated() {
            guard !Task.isCancelled else { return }
            if let bytes = await FileSizes.shared.bytes(of: asset) { new.bytes[asset.localIdentifier] = bytes } else {
                new.bytes[asset.localIdentifier] = nil
                new.unknown += 1
            }
            if index % 40 == 39, !wasMeasured { show() }
        }
        guard !Task.isCancelled else { return }
        new.isMeasured = true
        show()
    }

    @concurrent
    private nonisolated static func assets(of list: PhotoList, _ fits: @Sendable (PHAsset) -> Bool) async -> [PHAsset] {
        list.items(in: 0..<list.count).compactMap(\.asset).filter(fits)
    }
}
