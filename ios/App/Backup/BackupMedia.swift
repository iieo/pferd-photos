import AVFoundation
import Network
import PhotoClient
import UIKit
import UniformTypeIdentifiers

/// Pictures and videos that are only in the backup. The client keeps loaded pictures encrypted on
/// the disk, here they only stay in memory.
nonisolated enum BackupMedia {
    /// Largest side of the small picture that every device makes.
    private static let thumbnailPixels: CGFloat = 512
    private static let limit = Limit(6)

    static func image(for photo: BackupPhoto, pixels: CGFloat) async -> UIImage? { await image(ofFile: photo.fileID, pixels: pixels) }

    static func image(ofFile id: String, pixels: CGFloat) async -> UIImage? {
        guard let session = await Account.shared.openSession() else { return nil }
        let kind: MediaKind = pixels <= thumbnailPixels ? .thumbnail : .preview
        await limit.enter()
        defer { Task { await limit.leave() } }
        guard !Task.isCancelled else { return nil }
        if let data = try? await session.picture(fileId: id, kind: kind), let image = await decode(data, pixels: pixels) { return image }
        // Other apps may have saved a photo without a preview.
        guard kind == .preview, !Task.isCancelled, let data = try? await session.picture(fileId: id, kind: .thumbnail) else { return nil }
        return await decode(data, pixels: pixels)
    }

    /// A picture of a guest, before it is taken over.
    static func guestImage(_ file: String, pixels: CGFloat) async -> UIImage? {
        guard let session = await Account.shared.openSession() else { return nil }
        await limit.enter()
        defer { Task { await limit.leave() } }
        for kind: MediaKind in pixels <= thumbnailPixels ? [.thumbnail] : [.preview, .thumbnail] {
            guard !Task.isCancelled else { return nil }
            if let reader = try? await session.openInboxMedia(id: file, kind: kind), reader.size() < 50 << 20,
               let data = try? await reader.read(offset: 0, length: reader.size()), let image = await decode(data, pixels: pixels) { return image }
        }
        return nil
    }

    @concurrent
    private static func decode(_ data: Data, pixels: CGFloat) async -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return picture(source, pixels: pixels)
    }

    private static func picture(_ source: CGImageSource, pixels: CGFloat) -> UIImage? {
        CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary).map { UIImage(cgImage: $0) }
    }

    static func blurred(_ photo: BackupPhoto) -> UIImage? {
        guard let tiny = photo.tiny, photo.height > 0 else { return nil }
        return ThumbHash.decode(tiny, ratio: Double(photo.width) / Double(photo.height)).map { UIImage(cgImage: $0) }
    }

    /// In full size, only when somebody looks closer.
    @concurrent
    static func original(of photo: BackupPhoto) async -> UIImage? {
        guard let session = await Account.shared.openSession() else { return nil }
        guard let folder = try? temporaryFolder() else { return nil }
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "original")
        guard (try? await session.downloadOriginal(fileId: photo.fileID, destination: file.path, withLocation: false, listener: nil)) != nil,
              !Task.isCancelled, let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return picture(source, pixels: 8192)
    }

    static func temporaryFolder() throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: "originals", directoryHint: .isDirectory).appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        return folder
    }

    static func removeTemporaryFiles() {
        try? FileManager.default.removeItem(at: URL.temporaryDirectory.appending(path: "originals", directoryHint: .isDirectory))
    }

    private actor Limit {
        private var free: Int
        private var waiting: [CheckedContinuation<Void, Never>] = []
        init(_ count: Int) { free = count }

        func enter() async {
            if free > 0 { free -= 1; return }
            // The newest first, that is what is on the screen while scrolling.
            await withCheckedContinuation { waiting.append($0) }
        }

        func leave() {
            if let next = waiting.popLast() { next.resume() } else { free += 1 }
        }
    }
}

/// Plays a video of the backup while it is still being loaded. AVFoundation asks for ranges, the
/// client loads and decrypts only the parts they need.
final class BackupVideo: NSObject {
    let player: AVPlayer
    private(set) var isSmall: Bool
    /// The smaller version, while the original is played.
    private let smaller: PhotoReader?
    private let open: (MediaKind) async throws -> PhotoReader
    private var loader: Loader
    private var observation: NSKeyValueObservation?
    private var patience: Task<Void, Never>?

    /// How long the original may keep somebody waiting before the smaller version takes over.
    private static let limit = Duration.seconds(1.5)

    /// A video that is not in the library yet.
    init(_ reader: PhotoReader, reopen: @escaping () async throws -> PhotoReader) {
        isSmall = true
        smaller = nil
        open = { _ in try await reopen() }
        loader = Loader(reader, reopen: reopen)
        player = AVPlayer(playerItem: Self.item(loader, "guest"))
        super.init()
    }

    init?(_ photo: BackupPhoto, isSaving: Bool) async {
        guard let session = await Account.shared.openSession(), let details = try? await session.file(id: photo.fileID) else { return nil }
        let canPlay = AVURLAsset.isPlayableExtendedMIMEType(details.mime)
        let hasSmaller = details.available.contains(.smallVideo)
        isSmall = hasSmaller && (isSaving || !canPlay)
        let open: (MediaKind) async throws -> PhotoReader = { try await session.openMedia(fileId: photo.fileID, kind: $0) }
        self.open = open
        let kind: MediaKind = isSmall ? .smallVideo : .original
        guard let reader = try? await open(kind) else { return nil }
        smaller = hasSmaller && !isSmall ? try? await open(.smallVideo) : nil
        loader = Loader(reader) { try await open(kind) }
        player = AVPlayer(playerItem: Self.item(loader, isSmall ? "small" : "original"))
        super.init()
        guard smaller != nil else { return }
        observation = player.observe(\.timeControlStatus) { [weak self] _, _ in Task { @MainActor in self?.watch() } }
    }

    isolated deinit { patience?.cancel() }

    private static func item(_ loader: Loader, _ name: String) -> AVPlayerItem {
        let asset = AVURLAsset(url: URL(string: "backup-video://file/\(name)")!)
        asset.resourceLoader.setDelegate(loader, queue: .main)
        return AVPlayerItem(asset: asset)
    }

    private func watch() {
        guard player.timeControlStatus == .waitingToPlayAtSpecifiedRate else {
            patience?.cancel()
            patience = nil
            return
        }
        guard patience == nil, !isSmall else { return }
        patience = Task { [weak self] in
            try? await Task.sleep(for: Self.limit)
            if !Task.isCancelled { self?.useSmaller() }
        }
    }

    private func useSmaller() {
        guard let smaller, !isSmall else { return }
        isSmall = true
        observation = nil
        let time = player.currentTime()
        loader = Loader(smaller) { [open] in try await open(.smallVideo) }
        let item = Self.item(loader, "small")
        if time.isNumeric, time.seconds > 0 { item.seek(to: time, completionHandler: nil) }
        player.replaceCurrentItem(with: item)
        player.play()
    }

    private final class Loader: NSObject, AVAssetResourceLoaderDelegate {
        private static let largestPiece: UInt64 = 1 << 20
        private var reader: PhotoReader
        private let reopen: () async throws -> PhotoReader
        private var reopening: Task<PhotoReader, any Error>?
        private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

        init(_ reader: PhotoReader, reopen: @escaping () async throws -> PhotoReader) { (self.reader, self.reopen) = (reader, reopen) }
        isolated deinit {
            for task in tasks.values { task.cancel() }
            reopening?.cancel()
            reader.cancel()
        }

        /// After a jump nobody waits for the old piece anymore. It would only take bandwidth from the new one.
        private func drop(_ id: ObjectIdentifier) {
            guard let task = tasks.removeValue(forKey: id) else { return }
            task.cancel()
            guard reopening == nil else { return }
            reader.cancel()
            reopening = Task { [reopen] in try await reopen() }
        }

        private func current() async throws -> PhotoReader {
            guard let reopening else { return reader }
            do {
                let new = try await reopening.value
                if self.reopening == reopening { (reader, self.reopening) = (new, nil) }
                return new
            } catch {
                if self.reopening == reopening { self.reopening = Task { [reopen] in try await reopen() } }
                throw error
            }
        }

        nonisolated func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
            MainActor.assumeIsolated { start(request) }
            return true
        }

        nonisolated func resourceLoader(_ loader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
            let id = ObjectIdentifier(request)
            MainActor.assumeIsolated { drop(id) }
        }

        private func start(_ request: AVAssetResourceLoadingRequest) {
            if let information = request.contentInformationRequest {
                information.contentType = UTType(mimeType: reader.mime())?.identifier ?? UTType.quickTimeMovie.identifier
                information.contentLength = Int64(clamping: reader.size())
                information.isByteRangeAccessSupported = true
            }
            guard let wanted = request.dataRequest else { return request.finishLoading() }
            let id = ObjectIdentifier(request)
            let size = reader.size()
            tasks[id] = Task { [weak self] in
                var position = UInt64(max(0, wanted.requestedOffset))
                let end = wanted.requestsAllDataToEndOfResource ? size : min(size, position + UInt64(max(0, wanted.requestedLength)))
                // Small at first, because a jump waits for the whole piece.
                var piece: UInt64 = 256 << 10
                do {
                    while position < end {
                        guard let reader = try await self?.current() else { return }
                        let data: Data
                        do { data = try await reader.read(offset: position, length: min(piece, end - position)) } catch {
                            // Another request of the player was dropped and took the connection along.
                            guard !Task.isCancelled, let self, self.reopening != nil || self.reader !== reader else { throw error }
                            continue
                        }
                        piece = min(Self.largestPiece, piece * 2)
                        if Task.isCancelled { return }
                        guard !data.isEmpty else { break }
                        wanted.respond(with: data)
                        position += UInt64(data.count)
                    }
                    request.finishLoading()
                } catch {
                    if Task.isCancelled { return }
                    request.finishLoading(with: error)
                }
                self?.tasks[id] = nil
            }
        }
    }
}
