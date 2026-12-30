import Photos

/// Compares the photo library with the backup.
nonisolated struct BackupPlan: Sendable {
    /// Newest first.
    private(set) var todo: [String] = []
    private(set) var total = 0
    private(set) var unsaved: Set<String> = []
    /// Their backup was deleted, so they stay only here until the person decides otherwise.
    private(set) var leftOut: Set<String> = []
    private(set) var changed: [BackupLedger.Entry] = []
    private(set) var videosWithoutSmall: [String] = []
    /// Saved photos that got another date here afterwards.
    private(set) var moved: [BackupLedger.Entry] = []

    @concurrent
    static func make(settings: BackupSettings, ledger: BackupLedger, names: BackupNames) async -> BackupPlan {
        var plan = BackupPlan()
        for asset in assets(settings) {
            if Task.isCancelled { break }
            let id = asset.localIdentifier
            guard var entry = ledger[id] else {
                if names.gone[id] != nil {
                    plan.leftOut.insert(id)
                    continue
                }
                plan.total += 1
                plan.unsaved.insert(id)
                plan.todo.append(id)
                continue
            }
            if names.gone[id] != nil {
                entry.isTrashed = true
            } else if names.saved[id] != nil {
                entry.isTrashed = false
            } else if entry.isTrashed, !names.waiting.contains(id) {
                entry.isExcluded = true
            }
            if entry.isTrashed || entry.isExcluded {
                plan.leftOut.insert(id)
                if entry != ledger[id] { plan.changed.append(entry) }
                continue
            }
            plan.total += 1
            if entry.modified != asset.modificationDate {
                let names = AssetExport.resources(of: asset).map { $0.part?.name(of: id) ?? id }
                guard Set(names) == Set(entry.names), await AssetExport.signature(of: asset) == entry.signature else {
                    plan.unsaved.insert(id)
                    plan.todo.append(id)
                    continue
                }
                entry.modified = asset.modificationDate
            }
            let taken = asset.creationDate?.milliseconds
            if entry.taken == nil { entry.taken = taken }
            if entry != ledger[id] { plan.changed.append(entry) }
            if let taken, entry.isSettled, entry.taken != taken {
                entry.taken = taken
                plan.moved.append(entry)
            }
            let missing = entry.names.filter { names.saved[$0] == nil && names.gone[$0] == nil }
            if missing.isEmpty {
                if asset.mediaType == .video, !entry.hasSmallVideo, entry.refusedSmallVideo != Bundle.main.appVersion { plan.videosWithoutSmall.append(id) }
            } else {
                plan.unsaved.insert(id)
                if missing.contains(where: { !names.waiting.contains($0) }) { plan.todo.append(id) }
            }
        }
        return plan
    }

    private static func assets(_ settings: BackupSettings) -> [PHAsset] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.includeAssetSourceTypes = [.typeUserLibrary]
        options.includeAllBurstAssets = true
        var found: [PHAsset] = []
        var seen: Set<String> = []
        func add(_ result: PHFetchResult<PHAsset>) {
            result.enumerateObjects { asset, _, _ in
                let isWanted = switch asset.mediaType {
                case .image: asset.mediaSubtypes.contains(.photoScreenshot) ? settings.screenshots : settings.photos
                case .video: settings.videos
                default: false
                }
                if isWanted, settings.albums == nil || seen.insert(asset.localIdentifier).inserted { found.append(asset) }
            }
        }
        if let albums = settings.albums {
            for album in albums.compactMap(PhotoSource.album) { add(PHAsset.fetchAssets(in: album, options: options)) }
            // An album only holds the shot that stands for a burst.
            for id in Set(found.compactMap(\.burstIdentifier)) { add(PHAsset.fetchAssets(withBurstIdentifier: id, options: options)) }
        } else {
            add(PHAsset.fetchAssets(with: options))
        }
        return found
    }
}
