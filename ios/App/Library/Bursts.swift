import Photos

/// The library only lists one shot of a burst unless it is asked for all of them.
nonisolated enum Bursts {
    /// Every shot of every burst.
    static func shots() -> [PHAsset] {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.predicate = NSPredicate(format: "burstIdentifier != nil")
        return PHAsset.fetchAssets(with: options).allObjects
    }

    static func shots(of asset: PHAsset) -> [PHAsset] {
        guard let id = asset.burstIdentifier else { return [asset] }
        return PhotoSource.burst(id: id).fetch().allObjects
    }

    /// Bursts of which something is missing in `assets` are left out as a whole.
    static func onlyWhole(_ assets: [PHAsset]) -> [PHAsset] {
        let counts = Dictionary(grouping: assets.compactMap(\.burstIdentifier)) { $0 }.mapValues(\.count)
        let whole = Set(counts.filter { PhotoSource.burst(id: $0.key).fetch().count == $0.value }.keys)
        return assets.filter { $0.burstIdentifier.map(whole.contains) ?? true }
    }
}
