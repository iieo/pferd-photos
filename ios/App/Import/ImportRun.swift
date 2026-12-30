import Observation
import PhotoClient
import Photos
import UIKit
import UniformTypeIdentifiers

/// Takes photos over from Google Takeout, an export of Ente Photos or any folder, one after the other.
@Observable
final class ImportRun {
    static let shared = ImportRun()

    enum Problem: Equatable {
        case nothingFound, tooMany, sourceMissing, deviceFull, noAccess, signedOut, other(String)
    }

    enum Phase: Equatable {
        case idle
        case scanning
        case ready
        case running
        /// All handed over, the backup still sends.
        case sending
        case paused(Problem?)
        case finished
    }

    private(set) var phase = Phase.idle
    private(set) var found = 0
    private(set) var scan: ImportScan?
    private(set) var done = 0
    private(set) var log: ImportLog?
    /// The backup takes nothing new right now, its card says why.
    private(set) var isWaiting = false
    private(set) var target = ImportJob.Target.library

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var job: ImportJob?
    @ObservationIgnored private var opened: [URL] = []

    var isBusy: Bool { [.scanning, .running, .sending].contains(phase) }
    var total: Int { scan?.items.count ?? 0 }

    private init() { if ImportJob.load() != nil { phase = .paused(nil) } }

    static var canUseBackup: Bool {
        let account = Account.shared
        return account.isUsable && account.isRecoveryChecked && account.engine.settings.isOn
    }

    // MARK: Decisions of the person

    func choose(_ urls: [URL]) {
        guard !isBusy else { return }
        start {
            self.phase = .scanning
            self.close()
            for url in urls where url.startAccessingSecurityScopedResource() { self.opened.append(url) }
            let places = try urls.map { try $0.bookmarkData() }
            try await self.look(urls)
            self.job = ImportJob(places: places, target: .library)
            self.phase = .ready
        }
    }

    func begin(_ target: ImportJob.Target) {
        guard phase == .ready, var job else { return }
        job.target = target
        if target == .backup {
            guard let owner = Account.shared.owner else { return }
            job.owner = owner
        }
        self.job = job
        start {
            ImportFiles.removeAll()
            try ImportFiles.prepare()
            try job.save()
            try await self.run()
        }
    }

    func resume() {
        guard case .paused = phase, let job = job ?? ImportJob.load() else { return }
        // Without an open session the import stops by itself and says so.
        guard job.target == .library || Account.shared.owner == nil || job.owner == Account.shared.owner else { return finish() }
        self.job = job
        start {
            if self.scan == nil {
                self.phase = .scanning
                self.close()
                var urls: [URL] = []
                for place in job.places {
                    var isOld = false
                    guard let url = try? URL(resolvingBookmarkData: place, bookmarkDataIsStale: &isOld) else { throw CocoaError(.fileReadNoSuchFile) }
                    if url.startAccessingSecurityScopedResource() { self.opened.append(url) }
                    urls.append(url)
                }
                try await self.look(urls)
            }
            try await self.run()
        }
    }

    func pause() { task?.cancel() }

    /// Forgets the import. Everything that already arrived stays.
    func finish() {
        guard !isBusy else { return }
        ImportFiles.removeAll()
        close()
        (scan, log, job, done, found, phase) = (nil, nil, nil, 0, 0, .idle)
    }

    /// An import into the backup belongs to one account. Without it, or with another one, it is forgotten.
    func accountChanged() {
        guard let job = job ?? ImportJob.load(), job.target == .backup, job.owner == nil || job.owner != Account.shared.owner else { return }
        finish()
    }

    /// Before the account is closed, so that nothing of it is used by the import anymore.
    func stopForAccount() async {
        guard job?.target == .backup else { return }
        task?.cancel()
        await task?.value
    }

    private func close() {
        for url in opened { url.stopAccessingSecurityScopedResource() }
        opened = []
    }

    // MARK: Work

    private func start(_ work: @escaping () async throws -> Void) {
        guard task == nil else { return }
        task = Task {
            // The screen would lock after a moment, and with it the import would stop.
            UIApplication.shared.isIdleTimerDisabled = true
            defer {
                UIApplication.shared.isIdleTimerDisabled = false
                isWaiting = false
                task = nil
            }
            do { try await work() } catch {
                let canGoOn = FileManager.default.fileExists(atPath: ImportFiles.job.path)
                let problem = Self.problem(error)
                if canGoOn { phase = .paused(problem) } else {
                    close()
                    scan = nil
                    phase = problem == nil ? .idle : .paused(problem)
                }
            }
        }
    }

    /// An import that never began has nothing to go on with.
    var canResume: Bool { FileManager.default.fileExists(atPath: ImportFiles.job.path) }

    private static func problem(_ error: any Error) -> Problem? {
        if error is CancellationError || Task.isCancelled { return nil }
        if (error as? PHPhotosError)?.code == .notEnoughSpace || (AssetExport.failure(error) as? AssetExport.Failure) == .deviceFull { return .deviceFull }
        if let code = (error as? PHPhotosError)?.code, code == .accessUserDenied || code == .accessRestricted { return .noAccess }
        if let error = error as? ImportScan.Failure { return error == .tooMany ? .tooMany : error == .nothingFound ? .nothingFound : .sourceMissing }
        if let error = error as? Stop { return error == .deviceFull ? .deviceFull : error == .signedOut ? .signedOut : .noAccess }
        if (error as NSError).domain == NSCocoaErrorDomain, [NSFileReadNoSuchFileError, NSFileNoSuchFileError, NSFileReadNoPermissionError].contains((error as NSError).code) { return .sourceMissing }
        return .other(ErrorText.text(error))
    }

    private func look(_ urls: [URL]) async throws {
        found = 0
        scan = try await ImportScan.make(urls) { count in Task { @MainActor in self.found = count } }
    }

    private enum Stop: Error { case deviceFull, signedOut, noAccess }

    private func run() async throws {
        guard let scan, var job else { return }
        try ImportFiles.prepare()
        var log = ImportLog()
        self.log = log
        target = job.target
        done = scan.items.count { log.entries[$0.id] != nil }
        phase = .running
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard job.target == .backup || access == .authorized || access == .limited else { throw Stop.noAccess }
        let worker = ImportWorker(archives: scan.archives, folder: job.target == .library ? ImportFiles.work : BackupFiles.imports)
        try await removeRemains()
        let byID = Dictionary(uniqueKeysWithValues: scan.items.map { ($0.id, $0) })
        for item in scan.items where log.entries[item.id] == nil {
            try Task.checkCancellation()
            let partner = item.partner.flatMap { log.entries[$0] == nil ? byID[$0] : nil }
            guard BackupFiles.hasRoom(for: BackupFiles.sum([item.size, partner?.size ?? 0])) else { throw Stop.deviceFull }
            let results: [ImportEntry]
            switch job.target {
            case .library:
                results = try await worker.addToLibrary(item, partner)
            case .backup:
                try await waitForRoom()
                guard let session = await Account.shared.openSession() else { throw Stop.signedOut }
                for name in item.albums where job.albums[name] == nil {
                    job.albums[name] = try await Account.shared.createAlbum(named: name)
                    try job.save()
                    self.job = job
                }
                results = try await worker.addToBackup(item, partner, item.albums.compactMap { job.albums[$0] }, session)
                Account.shared.engine.wake()
            }
            for entry in results { try log.add(entry) }
            self.log = log
            done = scan.items.count { log.entries[$0.id] != nil }
        }
        if job.target == .backup { try await settle(&log) }
        self.log = log
        close()
        phase = .finished
        if job.target == .backup { Account.shared.syncSoon() }
    }

    /// Copies of an interrupted import, unless the backup still needs them.
    private func removeRemains() async throws {
        var needed = true
        if target == .library { needed = false } else if let session = await Account.shared.openSession() { needed = try await !session.uploads().isEmpty }
        guard !needed else { return }
        let folder = target == .library ? ImportFiles.work : BackupFiles.imports
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: file) }
    }

    private func waitForRoom() async throws {
        while true {
            try Task.checkCancellation()
            guard Self.canUseBackup else { throw Stop.signedOut }
            if try await Account.shared.engine.hasRoom() { break }
            isWaiting = true
            try await Task.sleep(for: .milliseconds(700))
        }
        isWaiting = false
    }

    /// Captions and hearts belong to files the server already has.
    private func settle(_ log: inout ImportLog) async throws {
        phase = .sending
        Account.shared.engine.wake()
        let mine = Set(log.entries.values.compactMap(\.file))
        while true {
            try Task.checkCancellation()
            guard Self.canUseBackup, let session = await Account.shared.openSession() else { throw Stop.signedOut }
            let waiting = try await session.uploads().filter { mine.contains($0.fileId) && $0.error != "album_on_hold" }
            let refused = Set(waiting.filter { $0.state == .blocked && $0.error != "quota_exceeded" }.map(\.fileId))
            for entry in log.entries.values where entry.file.map(refused.contains) == true && entry.outcome == .added {
                var entry = entry
                entry.outcome = .refused
                try log.add(entry)
            }
            self.log = log
            if waiting.allSatisfy({ refused.contains($0.fileId) }) { break }
            _ = try await Account.shared.engine.hasRoom()
            isWaiting = Account.shared.engine.status != .running
            try await Task.sleep(for: .seconds(1))
        }
        isWaiting = false
        guard let session = await Account.shared.openSession() else { throw Stop.signedOut }
        for var entry in log.entries.values where entry.outcome == .added && entry.isSettled != true {
            guard let file = entry.file, (try? await session.file(id: file)) == nil else { continue }
            entry.outcome = .refused
            try log.add(entry)
        }
        let open = log.entries.values.filter { $0.hasWork && $0.isIn }
        let hearts = open.filter { $0.isFavorite == true }.compactMap(\.file)
        if !hearts.isEmpty { try await Account.shared.setFavorite(hearts, true) }
        let archived = open.filter { $0.isArchived == true }.compactMap(\.file)
        if !archived.isEmpty { try await Account.shared.setArchived(archived, true) }
        for var entry in open {
            try Task.checkCancellation()
            if let caption = entry.caption, let file = entry.file, try await session.file(id: file).caption?.isEmpty != false {
                try await session.editFiles(fileIds: [file], edit: FileEdit(caption: caption))
            }
            entry.isSettled = true
            try log.add(entry)
        }
    }
}

nonisolated struct ImportWorker: Sendable {
    let archives: [ZipFile]
    let folder: URL

    private struct Loaded {
        let item: ImportItem
        let url: URL
        let facts: ImportFacts
    }

    /// `nil` when the file itself is broken. Everything else stops the import, the next file would fail as well.
    private func load(_ item: ImportItem) async throws -> Loaded? {
        do {
            let url = try await ImportFiles.copy(item, from: archives, to: folder)
            return Loaded(item: item, url: url, facts: await ImportFacts.read(url, item.kind))
        } catch is ZipFile.Failure {
            return nil
        } catch {
            if (AssetExport.failure(error) as? AssetExport.Failure) == .deviceFull { throw error }
            // One file that cannot be read is reported. A source that is gone stops everything.
            if case .file(let url) = item.location, FileManager.default.fileExists(atPath: url.path) { return nil }
            throw error
        }
    }

    /// The photo and, if both really belong together, the video of its Live Photo.
    private func load(_ item: ImportItem, _ partner: ImportItem?) async throws -> (Loaded, Loaded?)? {
        guard let photo = try await load(item) else { return nil }
        guard let pair = photo.facts.pair, let partner, let video = try await load(partner) else { return (photo, nil) }
        if video.facts.pair == pair { return (photo, video) }
        try? FileManager.default.removeItem(at: video.url)
        return (photo, nil)
    }

    private func remove(_ loaded: Loaded?...) {
        for file in loaded.compactMap(\.self) { try? FileManager.default.removeItem(at: file.url) }
    }

    // MARK: Photo library

    @concurrent
    func addToLibrary(_ item: ImportItem, _ partner: ImportItem?) async throws -> [ImportEntry] {
        guard let (photo, video) = try await load(item, partner) else { return [ImportEntry(id: item.id, name: item.name, outcome: .unreadable)] }
        defer { remove(photo, video) }
        let details = item.details
        let date = details.taken.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        var entry = ImportEntry(id: item.id, name: item.name, outcome: .added)
        if details.caption != nil { entry.hasLostCaption = true }
        entry.hasNoDate = date == nil && photo.facts.date == nil
        var joined: [ImportEntry] = []
        if let video { joined = [ImportEntry(id: video.item.id, name: video.item.name, outcome: .joined)] }

        if let existing = try await Self.existing(photo.url, item.kind, [date, photo.facts.date].compactMap(\.self)) {
            entry.outcome = .existing
            try await change(existing, nil, details, item.albums, date: nil, place: nil)
            // A film the photo there does not have follows as an item of its own.
            guard let video, let film = await Duplicates.checksum(of: existing, .pairedVideo), film == (try Self.checksum(video.url)) else { return [entry] }
            return [entry] + joined
        }
        let place = details.place ?? photo.facts.place
        do {
            try await change(nil, (photo.url, item.name, item.kind, video?.url), details, item.albums, date: date, place: place)
        } catch let error as PHPhotosError where [.notEnoughSpace, .accessUserDenied, .accessRestricted].contains(error.code) {
            throw error
        } catch {
            guard video != nil else {
                entry.outcome = .unsupported
                return [entry]
            }
            // Both halves on their own are better than nothing. The video follows as an item of its own.
            do {
                try await change(nil, (photo.url, item.name, item.kind, nil), details, item.albums, date: date, place: place)
                return [entry]
            } catch {
                entry.outcome = .unsupported
                return [entry]
            }
        }
        return [entry] + joined
    }

    /// The same original, taken at the same second.
    private static func existing(_ url: URL, _ kind: ImportKind, _ dates: [Date]) async throws -> PHAsset? {
        let options = PHFetchOptions()
        options.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: dates.map { NSPredicate(format: "creationDate >= %@ AND creationDate <= %@", $0.addingTimeInterval(-1) as NSDate, $0.addingTimeInterval(1) as NSDate) })
        guard !dates.isEmpty else { return nil }
        let near = PHAsset.fetchAssets(with: kind == .photo ? .image : .video, options: options).objects(at: IndexSet(integersIn: 0..<min(50, PHAsset.fetchAssets(with: kind == .photo ? .image : .video, options: options).count)))
        guard !near.isEmpty else { return nil }
        let sum = try checksum(url)
        for asset in near where await Duplicates.checksum(of: asset, kind == .photo ? .photo : .video) == sum { return asset }
        return nil
    }

    private static func checksum(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let hasher = StreamHasher()
        while let data = try file.read(upToCount: 1 << 20), !data.isEmpty { hasher.add(data) }
        return hasher.finish()
    }

    private func change(_ existing: PHAsset?, _ new: (url: URL, name: String, kind: ImportKind, video: URL?)?, _ details: Sidecar, _ albums: [String], date: Date?, place: Sidecar.Place?) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            var target: [Any] = []
            if let existing {
                if details.isFavorite, !existing.isFavorite { PHAssetChangeRequest(for: existing).isFavorite = true }
                target = [existing]
            } else if let new {
                let request = PHAssetCreationRequest.forAsset()
                func options(_ name: String) -> PHAssetResourceCreationOptions {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = name
                    return options
                }
                request.addResource(with: new.kind == .photo ? .photo : .video, fileURL: new.url, options: options(new.name))
                if let video = new.video { request.addResource(with: .pairedVideo, fileURL: video, options: options(Sidecar.Matcher.split(new.name).stem + "." + video.pathExtension)) }
                if let date { request.creationDate = date }
                if let place { request.location = CLLocation(latitude: place.latitude, longitude: place.longitude) }
                request.isFavorite = details.isFavorite
                if let placeholder = request.placeholderForCreatedAsset { target = [placeholder] }
            }
            guard !target.isEmpty else { return }
            for name in albums { Self.album(named: name)?.addAssets(target as NSArray) }
        }
    }

    /// Only albums of this person. Photos never get into a shared one by a name alone.
    private static func album(named name: String) -> PHAssetCollectionChangeRequest? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "localizedTitle == %@", name)
        var found: PHAssetCollection?
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options).enumerateObjects { album, _, stop in
            if album.canPerform(.addContent) { found = album; stop.pointee = true }
        }
        return found.flatMap(PHAssetCollectionChangeRequest.init) ?? PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
    }

    // MARK: Backup

    @concurrent
    func addToBackup(_ item: ImportItem, _ partner: ImportItem?, _ albums: [String], _ session: PhotoSession) async throws -> [ImportEntry] {
        guard let (photo, video) = try await load(item, partner) else { return [ImportEntry(id: item.id, name: item.name, outcome: .unreadable)] }
        var queued: Set<URL> = []
        defer { for file in [photo, video].compactMap(\.self) where !queued.contains(file.url) { try? FileManager.default.removeItem(at: file.url) } }
        var entry = ImportEntry(id: item.id, name: item.name, outcome: .added, caption: item.details.caption, isFavorite: item.details.isFavorite ? true : nil, isArchived: item.details.isArchived ? true : nil)
        entry.hasNoDate = item.details.taken == nil && photo.facts.date == nil
        do {
            let ids = video == nil ? nil : (photo: try session.newId(), video: try session.newId())
            // Both are read before the first is sent, so that no half of a Live Photo goes alone.
            let stillFile = try await describe(photo)
            let movingFile = if let video { try await describe(video) } else { ExportedFile?.none }
            let still = try await send(stillFile, item.details, photo.facts, albums, id: ids?.photo, partner: ids?.video, session)
            if still.isNew { queued.insert(photo.url) }
            entry.file = still.id
            if !still.isNew { entry.outcome = .existing }
            guard let video, let movingFile, let ids else { return [entry] }
            let moving = try await send(movingFile, item.details, photo.facts, [], id: ids.video, partner: still.id, session)
            if moving.isNew { queued.insert(video.url) }
            return [entry, ImportEntry(id: video.item.id, name: video.item.name, outcome: .joined)]
        } catch is AssetExport.Failure {
            entry.outcome = .unsupported
        } catch ClientError.InvalidInput, ClientError.LocationNotRemoved {
            entry.outcome = .refused
        }
        return [entry]
    }

    private func describe(_ loaded: Loaded) async throws -> ExportedFile {
        let type = UTType(filenameExtension: loaded.url.pathExtension) ?? .data
        do { return try await AssetExport.describe(loaded.url, name: loaded.item.name, type: type) } catch is CancellationError { throw CancellationError() } catch { throw AssetExport.Failure.unreadable }
    }

    private func send(_ file: ExportedFile, _ details: Sidecar, _ facts: ImportFacts, _ albums: [String], id: String?, partner: String?, _ session: PhotoSession) async throws -> (id: String, isNew: Bool) {
        let changed = (try? FileManager.default.attributesOfItem(atPath: file.url.path)[.modificationDate]) as? Date
        let taken = details.taken.map { $0 * 1000 } ?? (facts.date ?? changed ?? .now).milliseconds
        let place = (details.place ?? facts.place).map { Location(lat: $0.latitude, lon: $0.longitude, alt: $0.altitude, place: nil) }
        let request = UploadRequest(
            path: file.url.path, deleteWhenDone: true, name: file.name, mime: file.mime, kind: file.isVideo ? .video : .photo,
            takenAt: taken, tzOffsetMin: file.offsetMinutes, width: UInt32(clamping: file.width), height: UInt32(clamping: file.height),
            durationMs: file.milliseconds, camera: file.camera, location: place, tiny: file.tiny, thumbnail: file.thumbnail, preview: file.preview,
            albumIds: albums, fileId: id, livePartnerId: partner, caption: details.caption)
        return switch try await session.queue(request) {
        case .upload(let id, _): (id, true)
        case .alreadyThere(let id, _): (id, false)
        }
    }
}
