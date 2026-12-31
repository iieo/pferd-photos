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
    /// In the queue, but not chosen anymore.
    private(set) var dropped: Set<String> = []
    /// Chosen albums that this device does not have.
    private(set) var missingAlbums: Set<String> = []

    /// `asked` are photos the person is saving by hand right now.
    @concurrent
    static func make(settings: BackupSettings, ledger: BackupLedger, names: BackupNames, asked: Set<String> = []) async -> BackupPlan {
        var plan = BackupPlan()
        var notChosen = Set(names.waiting.map(AssetPart.photo))
        let (assets, missingAlbums) = assets(settings)
        plan.missingAlbums = missingAlbums
        for asset in assets {
            if Task.isCancelled { return plan }
            let id = asset.localIdentifier
            notChosen.remove(id)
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
        // What was deleted from this device after it was queued is still sent, like before.
        let present = notChosen.isEmpty ? [] : PhotoSource.items(ids: Array(notChosen)).fetch().allObjects.map(\.localIdentifier)
        for id in present {
            if mayDrop(id, ledger: ledger, names: names, asked: asked) {
                plan.dropped.insert(id)
            } else {
                plan.total += 1
                plan.unsaved.insert(id)
            }
        }
        return plan
    }

    /// Never what the person asked for, and never the rest of a photo of which something has arrived.
    static func mayDrop(_ id: String, ledger: BackupLedger, names: BackupNames, asked: Set<String> = []) -> Bool {
        guard !asked.contains(id), names.saved[id] == nil, !AssetPart.allCases.contains(where: { names.saved[$0.name(of: id)] != nil }) else { return false }
        return ledger[id].map { !$0.isSettled && $0.isKept != true } ?? true
    }

    private static func assets(_ settings: BackupSettings) -> (found: [PHAsset], missingAlbums: Set<String>) {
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
        var missing: Set<String> = []
        if let albums = settings.albums {
            for id in albums {
                if let album = BackupSettings.collection(id) { add(PHAsset.fetchAssets(in: album, options: options)) } else { missing.insert(id) }
            }
            // An album only holds the shot that stands for a burst.
            for id in Set(found.compactMap(\.burstIdentifier)) { add(PHAsset.fetchAssets(withBurstIdentifier: id, options: options)) }
        } else {
            add(PHAsset.fetchAssets(with: options))
        }
        return (found, missing)
    }
}
