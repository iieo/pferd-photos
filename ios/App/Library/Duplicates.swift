import CryptoKit
import Photos

/// Photos of this device whose files are the same byte for byte.
nonisolated enum Duplicates {
    struct Group: Identifiable, Sendable, Equatable {
        /// The checksum.
        let id: String
        /// Stays and takes over albums, heart and place of the others.
        let kept: PHAsset
        let copies: [PHAsset]
        var all: [PHAsset] { [kept] + copies }
    }

    /// What deleting the copies saves. `isComplete` is false when the size of one is not known for certain.
    static func savings(_ groups: [Group], _ bytes: [String: Int64]) -> (bytes: Int64, isComplete: Bool) {
        groups.flatMap(\.copies).reduce((0, true)) { sum, copy in bytes[copy.localIdentifier].map { (sum.0 + $0, sum.1) } ?? (sum.0, false) }
    }

    /// What saves most comes first, the newest first among equals.
    static func largestFirst(_ groups: [Group], _ bytes: [String: Int64]) -> [Group] {
        groups.map { (group: $0, bytes: savings([$0], bytes).bytes, date: $0.kept.creationDate ?? .distantPast) }.sorted { ($0.bytes, $0.date) > ($1.bytes, $1.date) }.map(\.group)
    }

    struct Result: Sendable {
        var groups: [Group] = []
        /// Look the same, but at least one original is only in iCloud.
        var unchecked = 0
    }

    private struct Shape: Hashable {
        let isVideo: Bool
        let width: Int
        let height: Int
        let milliseconds: Int
    }

    /// Only photos that could be the same are read completely.
    @concurrent
    static func find(without locked: Set<String> = [], onProgress: @Sendable (Double) -> Void) async -> Result {
        var shapes: [Shape: [PHAsset]] = [:]
        PhotoSource.all.fetch().enumerateObjects { asset, _, _ in
            guard !locked.contains(asset.localIdentifier) else { return }
            shapes[Shape(isVideo: asset.mediaType == .video, width: asset.pixelWidth, height: asset.pixelHeight, milliseconds: Int(asset.duration * 1000)), default: []].append(asset)
        }
        var candidates: [PHAsset] = []
        for assets in shapes.values where assets.count > 1 {
            var byDate: [Int: [PHAsset]] = [:], byLook: [UInt64: [PHAsset]] = [:]
            for asset in assets {
                if let date = asset.creationDate { byDate[Int(date.timeIntervalSince1970), default: []].append(asset) }
                if let hash = await NoteBook.shared.hash(of: asset.localIdentifier) { byLook[hash, default: []].append(asset) }
            }
            candidates += Set((Array(byDate.values) + Array(byLook.values)).filter { $0.count > 1 }.joined())
        }
        var result = Result()
        var sums: [String: [PHAsset]] = [:]
        for (index, asset) in candidates.enumerated() {
            if Task.isCancelled { return Result() }
            onProgress(Double(index) / Double(candidates.count))
            let known = await NoteBook.shared.sum(of: asset)
            guard let sum = if let known { known } else { await checksum(of: asset) } else {
                result.unchecked += 1
                continue
            }
            if known == nil { await NoteBook.shared.set(sum: sum, of: asset) }
            sums[sum, default: []].append(asset)
        }
        result.groups = sums.filter { $0.value.count > 1 }.map { group($0.key, $0.value) }.sorted { ($0.kept.creationDate ?? .distantPast) > ($1.kept.creationDate ?? .distantPast) }
        return result
    }

    private static func group(_ sum: String, _ assets: [PHAsset]) -> Group {
        let ranked = assets.map { (asset: $0, albums: albums(of: $0)) }.sorted { one, other in
            func rank(_ entry: (asset: PHAsset, albums: [PHAssetCollection])) -> (Int, Int, Int) {
                (entry.albums.contains { !$0.canPerform(.addContent) } ? 1 : 0, entry.asset.isFavorite ? 1 : 0, entry.albums.count)
            }
            let (first, second) = (rank(one), rank(other))
            if first != second { return first > second }
            let dates = (one.asset.creationDate ?? .distantFuture, other.asset.creationDate ?? .distantFuture)
            return dates.0 == dates.1 ? one.asset.localIdentifier < other.asset.localIdentifier : dates.0 < dates.1
        }
        return Group(id: sum, kept: ranked[0].asset, copies: ranked.dropFirst().map(\.asset))
    }

    private static func albums(of asset: PHAsset) -> [PHAssetCollection] {
        var found: [PHAssetCollection] = []
        PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil).enumerateObjects { album, _, _ in found.append(album) }
        return found
    }

    /// Over all files of the photo, so an edited copy or a Live Photo without its video is something else.
    /// `nil` when a file is not on this device or cannot be read.
    @concurrent
    static func checksum(of asset: PHAsset) async -> String? {
        var parts: [String] = []
        for resource in PHAssetResource.assetResources(for: asset).sorted(by: { $0.type.rawValue < $1.type.rawValue }) {
            // The recipe of an edit contains times, its result is compared as a file of its own.
            guard resource.type != .adjustmentData else { continue }
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = false
            let sum = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                let hasher = StreamHasher()
                PHAssetResourceManager.default().requestData(for: resource, options: options) { hasher.add($0) } completionHandler: { error in
                    continuation.resume(returning: error == nil ? hasher.finish() : nil)
                }
            }
            guard let sum else { return nil }
            parts.append("\(resource.type.rawValue):\(sum)")
        }
        guard !parts.isEmpty else { return nil }
        return parts.count == 1 ? parts[0] : SHA256.hash(data: Data(parts.joined(separator: "|").utf8)).hex
    }

    /// Of one file of the photo, `nil` when it is not on this device.
    @concurrent
    static func checksum(of asset: PHAsset, _ type: PHAssetResourceType) async -> String? {
        guard let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == type }) else { return nil }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        return await withCheckedContinuation { continuation in
            let hasher = StreamHasher()
            PHAssetResourceManager.default().requestData(for: resource, options: options) { hasher.add($0) } completionHandler: { error in
                continuation.resume(returning: error == nil ? hasher.finish() : nil)
            }
        }
    }

    enum Failure: LocalizedError {
        case changed
        var errorDescription: String? { String(localized: "Diese Fotos haben sich inzwischen geändert. Es wurde nichts gelöscht.") }
    }

    /// Moves the copies to "Recently Deleted" for 30 days. Everything happens in one step, so cancelling
    /// the question of iOS also leaves the albums as they were. Returns how many were deleted.
    @concurrent
    static func merge(_ groups: [Group]) async throws -> Int {
        var steps: [(kept: PHAsset, copies: [PHAsset], albums: [PHAssetCollection])] = []
        for group in groups {
            let present = PhotoSource.items(ids: group.all.map(\.localIdentifier)).fetch().allObjects
            guard let kept = present.first(where: { $0.localIdentifier == group.kept.localIdentifier }), await checksum(of: kept) == group.id else { continue }
            let keptAlbums = Set(albums(of: kept).map(\.localIdentifier))
            var step = (kept: kept, copies: [PHAsset](), albums: [PHAssetCollection]())
            for copy in present where copy.localIdentifier != kept.localIdentifier && copy.canPerform(.delete) {
                guard await checksum(of: copy) == group.id else { continue }
                let missing = albums(of: copy).filter { !keptAlbums.contains($0.localIdentifier) }
                // A copy in an album nobody can add to would leave a gap there.
                guard missing.allSatisfy({ $0.canPerform(.addContent) }) else { continue }
                step.copies.append(copy)
                step.albums += missing.filter { album in !step.albums.contains { $0.localIdentifier == album.localIdentifier } }
            }
            if !step.copies.isEmpty { steps.append(step) }
        }
        guard !steps.isEmpty else { throw Failure.changed }
        let plan = steps
        do {
            try await PHPhotoLibrary.shared().performChanges {
                for step in plan {
                    let request = PHAssetChangeRequest(for: step.kept)
                    if step.copies.contains(where: \.isFavorite), !step.kept.isFavorite { request.isFavorite = true }
                    if step.kept.location == nil, let place = step.copies.lazy.compactMap(\.location).first { request.location = place }
                    for album in step.albums { PHAssetCollectionChangeRequest(for: album)?.addAssets([step.kept] as NSArray) }
                }
                PHAssetChangeRequest.deleteAssets(plan.flatMap(\.copies) as NSArray)
            }
            return plan.reduce(0) { $0 + $1.copies.count }
        } catch let error as PHPhotosError where error.code == .userCancelled {
            return 0
        }
    }
}

nonisolated extension SHA256.Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// Called by PhotoKit on one queue, piece after piece.
nonisolated final class StreamHasher: @unchecked Sendable {
    private var hash = SHA256()
    static func sum(of data: Data) -> String { SHA256.hash(data: data).hex }
    func add(_ data: Data) { hash.update(data: data) }
    func finish() -> String { hash.finalize().hex }
}
