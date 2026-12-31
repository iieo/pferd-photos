import Network
import Observation
import PhotoClient
import Photos
import UIKit

/// Keeps the backup complete: finds unsaved photos, hands them to the upload queue and says honestly how far it is.
@Observable
final class BackupEngine {
    nonisolated enum Pause: Equatable, Sendable { case noConnection, onlyWifi, lowData, lowPower }
    enum Obstacle: Equatable {
        case storageFull, deviceFull, server
        /// The server wants a pause.
        case busy(until: Date?)
    }
    enum Status: Equatable { case off, checking, running, paused(Pause), blocked(Obstacle), done }
    enum PhotoFailure { case notDownloaded, unreadable, refused }

    private(set) var status = Status.off
    private(set) var total = 0
    /// In the selection and not confirmed by the server.
    private(set) var unsaved: Set<String> = []
    /// Not saved, because their backup was deleted.
    private(set) var leftOut: Set<String> = []
    /// Chosen, but not on this device, or not visible for the app.
    private(set) var missingAlbums: Set<String> = []
    private(set) var failures: [String: PhotoFailure] = [:]
    private(set) var openBytes: UInt64 = 0
    /// The client decides when a queue that has to wait goes on.
    private(set) var resumesAt: Date?
    var ledger = BackupLedger(url: BackupFiles.ledger)
    /// For one time, although the phone saves power.
    private(set) var ignoresLowPower = false

    var settings = BackupSettings.load() {
        didSet {
            guard settings != oldValue else { return }
            settings.save()
            let leavesOutMore = settings.leavesOutMore(than: oldValue)
            if leavesOutMore { mayHoldUnwanted = true }
            if pause != nil || !settings.isOn || leavesOutMore { stop() }
            wake()
        }
    }

    /// Nothing is chosen, or none of the chosen albums is there.
    var hasNothingToSave: Bool { settings.savesNothing || settings.albums.map { $0 == missingAlbums } == true }

    var saved: Int { max(0, total - unsaved.count) }

    @ObservationIgnored weak var account: Account?
    @ObservationIgnored private var session: PhotoSession?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var needsRun = false
    @ObservationIgnored private var isAwake = false
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var path: NWPath?
    @ObservationIgnored private var names = BackupNames()
    /// Of this round and not yet handed to the queue.
    @ObservationIgnored private var untouched: Set<String> = []
    @ObservationIgnored private var sender: Sender?
    /// The queue was not compared with the choice since something was taken out of it.
    @ObservationIgnored private var mayHoldUnwanted = false
    /// Saved by hand at this moment.
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var matching: Task<Void, Never>?

    /// Runs for the system must not put the backup to sleep while the person uses the app.
    @ObservationIgnored private var isInFront = false
    @ObservationIgnored private var isBusyInBackground = false
    @ObservationIgnored private var stopsInBackground = false
    /// The person has asked to go on after leaving the app, see `ContinuedBackup`.
    @ObservationIgnored var isContinued = false

    private static let neededFreeBytes: Int64 = 1 << 30

    init() {
        monitor.pathUpdateHandler = { [weak self] path in Task { @MainActor in self?.connectionChanged(path) } }
        monitor.start(queue: .main)
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, UIDevice.batteryStateDidChangeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.powerChanged() }
            }
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    // MARK: Start and stop

    func use(_ session: PhotoSession?) {
        stop()
        self.session = session
        ledger = BackupLedger(url: BackupFiles.ledger)
        settings = BackupSettings.load()
        // The app may have ended before the queue followed the last choice.
        mayHoldUnwanted = settings.albums != nil || !settings.savesEveryKind
        (names, failures, unsaved, leftOut, missingAlbums, total, openBytes, resumesAt) = (BackupNames(), [:], [], [], [], 0, 0, nil)
        status = settings.isOn ? .checking : .off
        wake()
    }

    var isOpen: Bool { session != nil }

    /// Something may have to be saved. Many calls in a row lead to one comparison.
    func wake() {
        needsRun = true
        guard isAwake, session != nil, task == nil else { return }
        task = Task {
            while needsRun, !Task.isCancelled { await run() }
            task = nil
            // A call that came in after the last look.
            if needsRun, isAwake, session != nil { wake() }
        }
    }

    private func stop() {
        retry?.cancel()
        sender?.stop()
        session?.stopUploads()
        task?.cancel()
    }

    func tryAgain() {
        failures = [:]
        Task {
            try? await session?.retryUploads()
            wake()
        }
    }

    func runDespiteLowPower() {
        ignoresLowPower = true
        wake()
    }

    var pause: Pause? {
        guard let path, path.status == .satisfied else { return .noConnection }
        if path.isExpensive && !settings.usesCellular { return .onlyWifi }
        if path.isConstrained { return .lowData }
        if ProcessInfo.processInfo.isLowPowerModeEnabled && !ignoresLowPower { return .lowPower }
        return nil
    }

    var isConnectionLimited: Bool { path?.isExpensive == true || path?.isConstrained == true }

    private func connectionChanged(_ path: NWPath) {
        let wasPaused = pause
        self.path = path
        guard pause != wasPaused else { return }
        if pause != nil { stop() } else { failures = failures.filter { $0.value != .notDownloaded } }
        wake()
        if pause != .noConnection { account?.syncSoon() }
    }

    private func powerChanged() {
        if !ProcessInfo.processInfo.isLowPowerModeEnabled { ignoresLowPower = false }
        if pause != nil { stop() }
        wake()
    }

    // MARK: One round

    private func run() async {
        needsRun = false
        guard let session else { return }
        guard settings.isOn else {
            (status, unsaved, leftOut, missingAlbums, total) = (.off, [], [], [], 0)
            return
        }
        do {
            if status != .running { status = .checking }
            let plan = try await makeCleanPlan(session)
            try Task.checkCancellation()
            if let pause {
                status = .paused(pause)
                return
            }
            try await moveDates(plan.moved, session)
            let hasQueue = try await session.uploads().contains { !$0.waitsForAlbum }
            let todo = plan.todo.filter { failures[$0] == nil }
            if !todo.isEmpty || hasQueue {
                status = .running
                try await save(todo, session)
                try await settle(session)
                _ = try await makePlan(session)
            }
            await planNextRun(session)
            status = .done
            if isCharging { try await makeSmallVideos(plan.videosWithoutSmall, session) }
        } catch is CancellationError {
            if let pause { status = .paused(pause) }
        } catch let error as ClientError {
            await planNextRun(session)
            handle(error)
        } catch is ServerWantsPause {
            await planNextRun(session)
            status = .done
        } catch AssetExport.Failure.deviceFull {
            status = .blocked(.deviceFull)
        } catch {
            status = .blocked(.server)
        }
    }

    private func handle(_ error: ClientError) {
        switch error {
        case .Unauthorized:
            account?.sessionEnded()
        case .Network:
            // Too many files in a row that the server did not take while the connection itself works.
            status = pause == nil && account?.syncProblem == nil ? .blocked(.server) : .paused(.noConnection)
        case .RateLimited:
            status = .blocked(.busy(until: resumesAt))
        case .QuotaExceeded:
            status = .blocked(.storageFull)
        case .File:
            // Interrupted together with this task.
            if Task.isCancelled { break }
            status = .blocked(BackupFiles.freeBytes < Self.neededFreeBytes ? .deviceFull : .server)
        default:
            status = .blocked(.server)
        }
    }

    private func planNextRun(_ session: PhotoSession) async {
        retry?.cancel()
        resumesAt = (try? await session.uploadsResumeAt()).flatMap { $0 }.map(Date.init(milliseconds:))
        guard let resumesAt else { return }
        retry = Task {
            try? await Task.sleep(for: .seconds(max(1, resumesAt.timeIntervalSinceNow)))
            if !Task.isCancelled { wake() }
        }
    }

    /// Takes out of the queue what is not chosen anymore.
    private func makeCleanPlan(_ session: PhotoSession) async throws -> BackupPlan {
        let choice = settings
        var plan = try await makePlan(session)
        if !plan.dropped.isEmpty {
            for upload in try await session.uploads() where !upload.waitsForAlbum {
                guard let photo = upload.localId.map(AssetPart.photo), plan.dropped.contains(photo), !asked.contains(photo) else { continue }
                try await session.cancelUpload(fileId: upload.fileId)
            }
            // The same picture can be in the library twice, and the other one may still be wanted.
            plan = try await makePlan(session)
        }
        if choice == settings { mayHoldUnwanted = false }
        return plan
    }

    private func makePlan(_ session: PhotoSession) async throws -> BackupPlan {
        names = try await BackupNames.load(session)
        let plan = await BackupPlan.make(settings: settings, ledger: ledger, names: names, asked: asked)
        try Task.checkCancellation()
        for new in plan.changed where ledger[new.id]?.signature == new.signature {
            ledger.update([new.id]) { ($0.isTrashed, $0.isExcluded, $0.modified, $0.taken) = (new.isTrashed, new.isExcluded, new.modified, new.taken) }
        }
        total = plan.total
        unsaved = plan.unsaved
        leftOut = plan.leftOut
        missingAlbums = plan.missingAlbums
        return plan
    }

    private func moveDates(_ moved: [BackupLedger.Entry], _ session: PhotoSession) async throws {
        for entry in moved {
            guard let file = names.saved[entry.id], let taken = entry.taken else { continue }
            let offset = try await session.file(id: file).tzOffsetMin
            try await session.editFiles(fileIds: entry.names.compactMap { names.saved[$0] }, edit: FileEdit(takenAt: TakenAt(takenAt: taken, tzOffsetMin: offset)))
            ledger.update([entry.id]) { $0.taken = taken }
        }
        if !moved.isEmpty { account?.syncSoon() }
    }

    private func save(_ todo: [String], _ session: PhotoSession) async throws {
        try await cleanQueue(session)
        let started = ContinuousClock.now
        let sender = Sender(session)
        self.sender = sender
        untouched = Set(todo)
        defer {
            sender.stop()
            untouched = []
        }
        let progress = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await self?.updateProgress(session)
            }
        }
        defer { progress.cancel() }
        sender.start()
        for id in todo {
            // New photos come first, so look again from time to time.
            if needsRun, started.duration(to: .now) > .seconds(30) { break }
            try await waitForRoom(session, sender)
            do {
                let queued = try await PhotoQueueing.queue(id, known: names.saved, in: session)
                note(queued.entry)
                untouched.remove(id)
                sender.start()
            } catch AssetExport.Failure.gone {
                unsaved.remove(id)
            } catch AssetExport.Failure.notDownloaded {
                failures[id] = .notDownloaded
            } catch AssetExport.Failure.unreadable {
                failures[id] = .unreadable
            } catch ClientError.InvalidInput, ClientError.LocationNotRemoved {
                failures[id] = .refused
            }
        }
        try await sender.finish()
        for upload in try await session.uploads() where upload.state == .blocked && !upload.waitsForAlbum {
            if upload.error == "quota_exceeded" { throw ClientError.QuotaExceeded }
            if let name = upload.localId { failures[AssetPart.photo(of: name)] = .refused }
        }
    }

    /// The queue has forgotten the older version as soon as the newer one is in it, so it is remembered here.
    private func note(_ entry: BackupLedger.Entry, isAsked: Bool = false) {
        let before = ledger[entry.id]
        var entry = entry
        if isAsked || names.saved[entry.id] != nil || before?.isSettled == true || before?.isKept == true { entry.isKept = true }
        ledger.set([entry])
    }

    private func cleanQueue(_ session: PhotoSession) async throws {
        var isEmpty = true
        for upload in try await session.uploads() where !upload.waitsForAlbum {
            isEmpty = false
            if upload.state == .sourceMissing {
                do {
                    try await PhotoQueueing.renew(upload, in: session)
                } catch ClientError.SourceChanged, AssetExport.Failure.gone, AssetExport.Failure.unreadable {
                    // Edited or deleted meanwhile. The next comparison decides what to do.
                    try await session.cancelUpload(fileId: upload.fileId)
                    needsRun = true
                } catch AssetExport.Failure.notDownloaded {
                    if let name = upload.localId { failures[AssetPart.photo(of: name)] = .notDownloaded }
                }
            } else if upload.error == "source_changed" || upload.error == "picture_missing" {
                try await session.cancelUpload(fileId: upload.fileId)
                needsRun = true
            }
        }
        if isEmpty, let old = try? FileManager.default.contentsOfDirectory(at: BackupFiles.exports, includingPropertiesForKeys: nil) {
            for url in old { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func waitForRoom(_ session: PhotoSession, _ sender: Sender) async throws {
        while true {
            try Task.checkCancellation()
            try sender.check()
            if let pause { status = .paused(pause); throw CancellationError() }
            let waiting = try await session.uploads().filter { !$0.waitsForAlbum }
            let bytes = waiting.reduce(0) { $0 + $1.totalBytes - $1.sentBytes }
            if waiting.isEmpty {
                guard BackupFiles.freeBytes > Self.neededFreeBytes else { throw AssetExport.Failure.deviceFull }
                return
            }
            let room = BackgroundPlan.room(free: BackupFiles.freeBytes)
            if waiting.count < room.files, bytes < room.bytes, BackupFiles.freeBytes > Self.neededFreeBytes { return }
            if !sender.isRunning, let time = try await session.uploadsResumeAt(), Date(milliseconds: time) > .now { throw ServerWantsPause() }
            sender.start()
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    /// For files that do not come from the library. The same limits as for its photos.
    func hasRoom() async throws -> Bool {
        guard let session else { throw ClientError.Unauthorized }
        let waiting = try await session.uploads().filter { !$0.waitsForAlbum }
        let bytes = waiting.reduce(0) { $0 + $1.totalBytes - $1.sentBytes }
        if !waiting.isEmpty, status == .done { wake() }
        let room = BackgroundPlan.room(free: BackupFiles.freeBytes)
        return BackupFiles.freeBytes > Self.neededFreeBytes && (waiting.isEmpty || waiting.count < room.files && bytes < room.bytes)
    }

    private func updateProgress(_ session: PhotoSession) async {
        guard let known = try? await BackupNames.load(session), let waiting = try? await session.uploads(), !Task.isCancelled else { return }
        names = known
        let confirmed = unsaved.subtracting(untouched).filter { id in ledger[id].map { names.hasAll($0.names) } ?? false }
        if !confirmed.isEmpty { unsaved.subtract(confirmed) }
        openBytes = waiting.reduce(0) { $0 + $1.totalBytes - $1.sentBytes }
    }

    // MARK: Afterwards

    /// Joins the versions of edited photos and takes over hearts, once all files have arrived.
    private func settle(_ session: PhotoSession) async throws {
        names = try await BackupNames.load(session)
        var changed: [String] = []
        for entry in ledger.entries.values where !entry.isSettled && names.hasAll(entry.names) {
            let stills = entry.names.filter { AssetPart.part(of: $0)?.isMovingHalf != true }.compactMap { names.saved[$0] }
            if stills.count > 1 { try await PhotoQueueing.arrange(stills, in: session) }
            changed.append(entry.id)
        }
        ledger.update(changed) { $0.isSettled = true }
        guard !changed.isEmpty else { return }
        let bursts = Dictionary(grouping: Bursts.shots().filter { names.saved[$0.localIdentifier] != nil }) { $0.burstIdentifier ?? "" }
        for shots in bursts.values where shots.count > 1 {
            let files = (shots.filter(\.representsBurst) + shots.filter { !$0.representsBurst }).compactMap { names.saved[$0.localIdentifier] }
            if Set(files).count > 1 { try await PhotoQueueing.arrange(files, as: .burst, in: session) }
        }
        account?.syncSoon()
    }

    /// Carries hearts in both directions. The side that differs from what both had last is the one that changed.
    /// One after the other: with an older view of both sides a second run would undo what just changed.
    func matchFavorites() async {
        let previous = matching
        let task = Task {
            await previous?.value
            await matchFavoritesNow()
        }
        matching = task
        await task.value
    }

    private func matchFavoritesNow() async {
        guard session != nil, let snapshot = account?.snapshot else { return }
        let hearts = await Self.localFavorites()
        var changed: [BackupLedger.Entry] = []
        for var entry in ledger.entries.values where entry.isSettled {
            guard let file = snapshot.names.saved[entry.id] else { continue }
            let here = hearts.contains(entry.id), there = snapshot.favorites.contains(file)
            guard here != there || entry.favorite != here else { continue }
            entry.favorite = entry.favorite.map { $0 == here ? there : here } ?? (here || there)
            changed.append(entry)
        }
        guard !changed.isEmpty else { return }
        // A deleted photo has no heart either, that must not reach the backup.
        let assets = PhotoSource.items(ids: changed.map(\.id)).fetch()
        var present: [String: PHAsset] = [:]
        assets.enumerateObjects { asset, _, _ in present[asset.localIdentifier] = asset }
        changed = changed.filter { present[$0.id] != nil }
        for isOn in [true, false] {
            let group = changed.filter { $0.favorite == isOn }
            let locally = group.filter { hearts.contains($0.id) != isOn }.compactMap { present[$0.id] }
            let remotely = group.compactMap { snapshot.names.saved[$0.id] }.filter { snapshot.favorites.contains($0) != isOn }
            do {
                if !remotely.isEmpty { try await account?.setFavorite(remotely, isOn) }
                if !locally.isEmpty { try await LibraryEdits.setFavorite(isOn, for: locally) }
                ledger.update(group.map(\.id)) { $0.favorite = isOn }
            } catch {
                // Stays different and is tried again after the next sync.
            }
        }
    }

    @concurrent
    private nonisolated static func localFavorites() async -> Set<String> {
        var ids: Set<String> = []
        PhotoSource.favorites.fetch().enumerateObjects { asset, _, _ in ids.insert(asset.localIdentifier) }
        return ids
    }

    private var isCharging: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        [.charging, .full].contains(UIDevice.current.batteryState) && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
        #endif
    }

    private func makeSmallVideos(_ ids: [String], _ session: PhotoSession) async throws {
        for id in ids {
            guard !needsRun, isCharging, pause == nil, let file = names.saved[id] else { return }
            try Task.checkCancellation()
            do {
                if try await !session.file(id: file).available.contains(.smallVideo), let small = try await SmallVideo.make(from: id, into: BackupFiles.exports) {
                    try await session.addSmallVideo(fileId: file, path: small.path)
                    _ = try await session.runUploads(listener: nil)
                }
            } catch ClientError.InvalidInput, ClientError.LocationNotRemoved {
                ledger.update([id]) { $0.refusedSmallVideo = Bundle.main.appVersion }
                continue
            } catch is AssetExport.Failure {
                // The video itself is safe. Without a small version the original is played.
            }
            ledger.update([id]) { $0.hasSmallVideo = true }
        }
    }

    // MARK: Decisions of the person

    /// Saves these photos next and puts them into albums of the backup.
    func saveNow(_ assets: [PHAsset], albums: [String]) async throws {
        guard let session else { throw ClientError.Unauthorized }
        var leftOut: UInt32 = 0
        let ids = Set(assets.map(\.localIdentifier))
        asked.formUnion(ids)
        defer { asked.subtract(ids) }
        for asset in assets {
            let queued = try await PhotoQueueing.queue(asset.localIdentifier, albums: albums, known: names.saved, in: session)
            note(queued.entry, isAsked: true)
            if queued.isLeftOut { leftOut += 1 }
        }
        do {
            _ = try await session.runUploads(listener: nil)
            try await settle(session)
        } catch let error as ClientError {
            // Safely in the queue together with the albums, it only takes longer.
            switch error {
            case .Network, .RateLimited: break
            default: throw error
            }
        }
        wake()
        if leftOut > 0 { throw ClientError.LocationNotRemoved(count: leftOut) }
    }

    /// All files of these photos are on the server, in the version this device has now.
    func isComplete(_ asset: PHAsset, safe: Set<String>) async -> Bool {
        guard let entry = ledger[asset.localIdentifier], entry.isSettled, !entry.isTrashed, !entry.isExcluded, entry.names.allSatisfy(safe.contains) else { return false }
        // What was missing in the library when it was saved, such as the film of a Live Photo, may have arrived since.
        guard AssetExport.names(of: asset) == Set(entry.names) else { return false }
        return await AssetExport.signature(of: asset) == entry.signature
    }

    // MARK: Background

    func appBecameActive() async {
        isInFront = true
        await BackgroundUploads.shared.cancelAll()
        try? await session?.recallBackgroundParts()
        guard isInFront else { return }
        isAwake = true
        wake()
    }

    /// Sends what is left when it is little. Otherwise stops the own work and hands encrypted parts to the system,
    /// which continues without the app.
    func appWentToBackground(seconds: Int = 25) async {
        isInFront = false
        guard !isContinued else { return }
        let end = ContinuousClock.now + .seconds(seconds)
        while task != nil, status != .done, !isInFront, .now < end - .seconds(14) {
            let queue = await queueProgress()
            guard queue.total < queue.sent + BackgroundPlan.quickBytes else { break }
            await Self.rest(.milliseconds(300))
        }
        guard !isInFront, !isContinued else { return }
        await handOver(until: end)
    }

    func queueProgress() async -> (sent: UInt64, total: UInt64) {
        let waiting = (try? await session?.uploads()) ?? []
        return waiting.filter { !$0.waitsForAlbum }.reduce((0, 0)) { ($0.0 + $1.sentBytes, $0.1 + $1.totalBytes) }
    }

    private func handOver(until end: ContinuousClock.Instant) async {
        (isAwake, needsRun) = (false, false)
        stop()
        while task != nil, !isInFront, .now < end - .seconds(2) { await Self.rest(.milliseconds(50)) }
        guard let session, settings.isOn, pause == nil else { return }
        if mayHoldUnwanted { guard (try? await makeCleanPlan(session)) != nil else { return } }
        var last = Duration.zero
        for bytes in BackgroundPlan.steps {
            let start = ContinuousClock.now
            guard !isInFront, BackgroundPlan.hasTime(forNext: last, left: start.duration(to: end)) else { return }
            guard let parts = try? await session.takeBackgroundParts(maxBytes: bytes), !parts.isEmpty else { return }
            // The app takes back what the system has, and these came too late for that.
            guard !isInFront else { return (try? await session.recallBackgroundParts()) ?? () }
            BackgroundUploads.shared.send(parts, usesCellular: settings.usesCellular)
            // Less than was asked for: nothing else waits. No part is larger than 16 MB.
            if parts.reduce(0, { $0 + $1.size }) + (16 << 20) < bytes { return }
            last = start.duration(to: .now)
        }
    }

    /// The system or a shortcut lets the app work for a moment. Finds new photos, sends what the time allows, and
    /// leaves the rest to the system. Returns how many photos the server has confirmed.
    @discardableResult
    func saveInBackground(until end: ContinuousClock.Instant? = nil, progress report: @MainActor (Double) -> Void = { _ in }) async -> Int {
        guard let session, settings.isOn else { return 0 }
        if isBusyInBackground {
            while isBusyInBackground, end.map({ .now < $0 }) ?? true { await Self.rest(.milliseconds(200)) }
            return 0
        }
        (isBusyInBackground, stopsInBackground) = (true, false)
        defer { isBusyInBackground = false }
        // Right after a start in the background nothing is known about the connection yet.
        for _ in 0..<20 where path == nil { await Self.rest(.milliseconds(100)) }
        let isAlone = !isInFront && !isContinued
        // Parts that were made ready when the time ran out never reached the system.
        if isAlone, await !BackgroundUploads.shared.isSending, !isInFront { try? await session.recallBackgroundParts() }
        let before = await savedCount(session)
        if isAlone { isAwake = true }
        wake()
        // The rest of the time is for making parts ready.
        let stopsAt = end.map { $0 - .seconds(9) }
        var atStart: Int?
        while task != nil, !stopsInBackground, !(isAlone && isInFront), stopsAt.map({ .now < $0 }) ?? true {
            if status == .running {
                atStart = max(atStart ?? 0, unsaved.count)
                let queue = await queueProgress()
                report(BackgroundPlan.progress(atStart: atStart ?? 0, left: unsaved.count, queueSent: queue.sent, queueTotal: queue.total))
            }
            await Self.rest(.milliseconds(300))
        }
        let isStillAlone = isAlone && !isInFront && !isContinued
        if isStillAlone { await handOver(until: end ?? .now + .seconds(stopsInBackground ? 4 : 20)) }
        guard let before, let after = await savedCount(session) else { return 0 }
        let count = max(0, after - before)
        if isStillAlone { BackgroundNote.add(count) }
        return count
    }

    /// Time is up. What was sent so far is kept.
    func stopInBackground() {
        stopsInBackground = true
        guard !isInFront, !isContinued else { return }
        (isAwake, needsRun) = (false, false)
        stop()
    }

    private func savedCount(_ session: PhotoSession) async -> Int? {
        guard let names = try? await BackupNames.load(session) else { return nil }
        // With all their files, a Live Photo without its film is not saved.
        return ledger.entries.values.count { !$0.isTrashed && names.hasAll($0.names) }
    }

    /// Waits the whole time also in a cancelled task, otherwise a loop would keep the processor busy.
    private static func rest(_ time: Duration) async { await Task.detached { try? await Task.sleep(for: time) }.value }
}

/// Runs the upload queue next to the work that fills it.
/// The queue is full and nothing in it is due yet.
private struct ServerWantsPause: Error {}

private final class Sender {
    private let session: PhotoSession
    private var task: Task<Void, Never>?
    private var failure: ClientError?
    private var hasNew = false
    private var isStopped = false

    init(_ session: PhotoSession) { self.session = session }

    func start() {
        hasNew = true
        guard task == nil, failure == nil, !isStopped else { return }
        task = Task {
            while hasNew, failure == nil, !isStopped {
                hasNew = false
                do { _ = try await session.runUploads(listener: nil) } catch { failure = error as? ClientError ?? .Conflict }
            }
            task = nil
        }
    }

    var isRunning: Bool { task != nil }

    func check() throws { if let failure { throw failure } }

    func finish() async throws {
        start()
        while let task {
            await task.value
            try Task.checkCancellation()
        }
        try check()
    }

    func stop() { isStopped = true }
}

private nonisolated extension UploadStatus {
    /// The photo is saved, only its album takes nothing new at the moment.
    var waitsForAlbum: Bool { error == "album_on_hold" }
}
