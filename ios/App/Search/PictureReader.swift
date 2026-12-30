import PhotoClient
import Photos
import UIKit

/// Loads one picture after the other and finds out what it shows.
actor PictureReader {
    struct Pair: Sendable { let id: String; let isSimilar: Bool }

    struct Result: Sendable {
        let id: String
        var note: PhotoNote?
        var older: Pair?
        var newer: Pair?
        var text: String?
    }

    private static let pixels: CGFloat = 512
    private static let pixelsForText: CGFloat = 1600
    /// Neighbours are compared, so the last few looks are needed again.
    private var recent: [(id: String, look: PhotoAnalyzer.Look)] = []

    /// `nil` when the picture cannot be loaded now, for example because it is only in iCloud.
    func read(_ job: NoteBook.Job) async -> Result? {
        guard let look = await look(at: job.item) else { return nil }
        var result = Result(id: job.item.id)
        if job.isNew {
            var note = PhotoNote(id: job.item.id, version: job.version, motifs: look.motifs, hash: look.hash, score: look.score)
            await describe(job.item, &note)
            let isScreenshot = job.item.asset?.mediaSubtypes.contains(.photoScreenshot) == true
            if isScreenshot || !PhotoAnalyzer.motifsWithText.isDisjoint(with: look.motifs) { note.text = await text(in: job.item) }
            result.note = note
        }
        if let older = job.older { result.older = await compare(look, older) }
        if let newer = job.newer { result.newer = await compare(look, newer) }
        return result
    }

    func readText(_ item: PhotoItem) async -> Result? {
        guard let text = await text(in: item) else { return nil }
        return Result(id: item.id, text: text)
    }

    private func compare(_ look: PhotoAnalyzer.Look, _ item: PhotoItem) async -> Pair? {
        guard let other = await self.look(at: item) else { return nil }
        return Pair(id: item.id, isSimilar: PhotoAnalyzer.isSimilar(look, other))
    }

    private func look(at item: PhotoItem) async -> PhotoAnalyzer.Look? {
        if let known = recent.first(where: { $0.id == item.id }) { return known.look }
        guard let image = await Self.picture(of: item, pixels: Self.pixels), let look = autoreleasepool(invoking: { try? PhotoAnalyzer.look(at: image) }) else { return nil }
        recent.append((item.id, look))
        if recent.count > 4 { recent.removeFirst() }
        return look
    }

    private func text(in item: PhotoItem) async -> String? {
        // Text in a video changes, one picture of it says little.
        if item.isVideo { return "" }
        guard let image = await Self.picture(of: item, pixels: Self.pixelsForText) else { return nil }
        return autoreleasepool { try? PhotoAnalyzer.text(in: image) }
    }

    private func describe(_ item: PhotoItem, _ note: inout PhotoNote) async {
        switch item {
        case .device(let asset):
            note.name = PHAssetResource.assetResources(for: asset).first.map { $0.originalFilename }
            if let place = asset.location?.coordinate { note.place = Places.shared.words(latitude: place.latitude, longitude: place.longitude) }
        case .backup(let photo):
            guard let details = try? await Account.shared.openSession()?.file(id: photo.fileID) else { return }
            note.name = [details.name, details.caption].compactMap(\.self).joined(separator: " ")
            if let place = details.location { note.place = Places.shared.words(latitude: place.lat, longitude: place.lon) }
        }
    }

    private static func picture(of item: PhotoItem, pixels: CGFloat) async -> CGImage? {
        switch item {
        case .backup(let photo): return await BackupMedia.image(for: photo, pixels: pixels)?.cgImage
        case .device(let asset):
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            // What is only in iCloud is not loaded just for the search, its small picture is usually here.
            options.isNetworkAccessAllowed = false
            return await withCheckedContinuation { continuation in
                let once = RequestBox()
                PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: pixels, height: pixels), contentMode: .aspectFit, options: options) { @Sendable image, _ in
                    let picture = image?.cgImage
                    once.finish { continuation.resume(returning: picture) }
                }
            }
        }
    }
}
