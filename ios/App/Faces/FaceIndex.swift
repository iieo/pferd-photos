import Observation
import PhotoClient
import UIKit

/// Looks for faces in the own photos of the backup, only after the person has switched it on.
@Observable
final class FaceIndex {
    /// `unknown` until it was looked up whether it is on.
    enum Status: Equatable { case unknown, off, working, sorting, paused(PhotoIndex.Pause), done }

    static let shared = FaceIndex()

    private(set) var status = Status.unknown
    private(set) var isOn = false
    private(set) var done = 0
    private(set) var total = 0

    @ObservationIgnored private weak var library: PhotoLibrary?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var needsRun = false
    @ObservationIgnored private var isAwake = false
    /// Could not be loaded since the app was started.
    @ObservationIgnored private var unreadable: Set<String> = []
    @ObservationIgnored private var needsSorting = true
    /// Somebody has left faces out and waits for them, so not even a low battery is a reason to wait.
    @ObservationIgnored private var isUrgent = false
    /// Decisions being saved now, and how many there have been.
    @ObservationIgnored private var openDecisions = 0
    @ObservationIgnored private var decisions = 0
    @ObservationIgnored private var writing: Task<Bool, Never>?
    @ObservationIgnored private let reader = FaceReader()

    /// Names and faces are kept in the backup, so it has to be there.
    static var isReady: Bool { FaceComparer.isAvailable && Account.shared.isUsable && Account.shared.isRecoveryChecked }

    func connect(to library: PhotoLibrary) {
        self.library = library
        FacePeople.shared.connect(to: library)
    }

    // MARK: Switching

    func turnOn() async throws {
        try await Account.shared.signedIn().setFaceSearch(isOn: true)
        (isOn, needsSorting, status) = (true, true, .working)
        wake()
    }

    /// For a page that cannot wait for the next look.
    func check() async {
        guard status == .unknown, Self.isReady, let session = await Account.shared.openSession(), let isOn = try? await session.isFaceSearchOn() else { return }
        let progress = isOn ? try? await session.faceProgress(modelName: FaceComparer.name, includeShared: false) : nil
        guard status == .unknown else { return }
        self.isOn = isOn
        if let progress { (done, total, status) = (Int(progress.scanned), Int(progress.total), progress.scanned < progress.total ? .working : .done) }
        if !isOn { status = .off }
    }

    /// Names and groups stay.
    func turnOff() async throws {
        try await Account.shared.signedIn().setFaceSearch(isOn: false)
        (isOn, status) = (false, .off)
        task?.cancel()
    }

    /// On all devices. The only step that cannot be taken back.
    func deleteEverything() async throws {
        let session = try Account.shared.signedIn()
        task?.cancel()
        await task?.value
        try await session.deleteFaceData()
        (isOn, status, done, total) = (false, .off, 0, 0)
        Receipts.shared.clear()
        FacePeople.shared.clear()
        Account.shared.syncSoon()
    }

    /// The account has changed. Another one has not agreed to anything yet.
    func forget() {
        task?.cancel()
        (isOn, status, done, total) = (false, .unknown, 0, 0)
        (needsSorting, isUrgent, unreadable) = (true, false, [])
        FacePeople.shared.clear()
    }

    // MARK: Running

    func appBecameActive() {
        isAwake = true
        wake()
    }

    func appWentToBackground() {
        isAwake = false
        needsRun = false
        task?.cancel()
    }

    /// Only while charging, the system decides when.
    func runInBackground() async {
        guard FaceComparer.isAvailable else { return }
        isAwake = true
        wake()
        while let task { await task.value }
        isAwake = false
    }

    /// Something changed in the library or the backup. Many calls in a row lead to one look.
    func wake() {
        guard FaceComparer.isAvailable else { return }
        needsRun = true
        guard isAwake, task == nil, library != nil else { return }
        task = Task(priority: .utility) {
            while needsRun, !Task.isCancelled {
                needsRun = false
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { await run() }
            }
            task = nil
            if needsRun, isAwake { wake() }
        }
    }

    /// Sorting that has started before a decision would undo it, so it stops and begins again.
    func deciding<Result>(_ work: () async throws -> Result) async rethrows -> Result {
        openDecisions += 1
        decisions += 1
        defer {
            openDecisions -= 1
            if needsSorting { wake() }
        }
        _ = await writing?.value
        return try await work()
    }

    /// Those who were left out are perhaps somebody who is already there.
    func sortLeftOut() {
        (needsSorting, isUrgent) = (true, true)
        wake()
    }

    private struct Job {
        let file: String
        let photo: PhotoItem
    }

    private func run() async {
        // Right after the start the account is still being opened.
        let session = await Account.shared.openSession()
        await FacePeople.shared.refresh()
        guard Self.isReady, let session else { return (isOn, status) = (false, .unknown) }
        guard let library, library.canRead else { return (isOn, status) = (false, .off) }
        // Another device may have deleted everything, then it is off here as well.
        guard let isOn = try? await session.isFaceSearchOn() else { return }
        self.isOn = isOn
        guard isOn else { return status = .off }
        guard let missing = try? await session.filesWithoutFaces(modelName: FaceComparer.name, limit: .max, includeShared: false),
              let progress = try? await session.faceProgress(modelName: FaceComparer.name, includeShared: false), !Task.isCancelled else { return }
        // Of some files the app shows no photo of their own, such as the version before an edit.
        let todo = missing.filter { !unreadable.contains($0) && !FacePeople.shared.isLocked($0) }
        let photos = await FacePeople.shared.photos(ofFiles: todo)
        let jobs = todo.compactMap { file in photos[file].map { Job(file: file, photo: $0) } }
        (done, total) = (Int(progress.scanned), Int(progress.scanned) + jobs.count)
        guard await look(at: jobs, session), !Task.isCancelled else { return }
        if needsSorting { await sort(session) }
        if done >= total, !Task.isCancelled, self.isOn { status = .done }
    }

    /// `false` when it cannot go on.
    private func look(at jobs: [Job], _ session: PhotoSession) async -> Bool {
        var waitsForWifi = false
        var new = 0
        for job in jobs {
            guard await canContinue(), isOn else { return false }
            // It may have been locked since.
            guard !FacePeople.shared.isLocked(job.file) else { continue }
            if job.photo.backup != nil, Account.shared.engine.isConnectionLimited || Account.shared.engine.pause == .noConnection {
                waitsForWifi = true
                continue
            }
            if status != .working { status = .working }
            let started = ContinuousClock.now
            do {
                if let faces = try await reader.faces(on: job.photo) {
                    try await session.saveFaces(fileId: job.file, modelName: FaceComparer.name, faces: faces)
                    new += faces.count
                    if !faces.isEmpty { needsSorting = true }
                } else { unreadable.insert(job.file) }
                done += 1
            } catch ClientError.NotFound { done += 1 } catch ClientError.FaceSearchOff {
                (isOn, status) = (false, .off)
                return false
            } catch is CancellationError { return false } catch { unreadable.insert(job.file); done += 1 }
            if new >= 1000 || isUrgent {
                new = 0
                await sort(session)
            }
            await rest(started)
        }
        if waitsForWifi { status = .paused(.wifi) }
        return true
    }

    /// Puts what was found together with what is known.
    private func sort(_ session: PhotoSession) async {
        if !isUrgent { guard await canContinue() else { return } }
        let (start, wasUrgent) = (decisions, isUrgent)
        guard openDecisions == 0 else { return }
        isUrgent = false
        status = .sorting
        guard let table = try? await FaceTable.load(session), let found = await table.sorted() else { return }
        var isComplete = true
        for first in stride(from: 0, to: found.count, by: 200) {
            guard !Task.isCancelled else { return }
            guard start == decisions, openDecisions == 0 else { return isUrgent = isUrgent || wasUrgent }
            let part = table.without(FacePeople.shared.asked, in: Array(found[first..<min(found.count, first + 200)]))
            isComplete = isComplete && part.isComplete
            let writing = Task { (try? await session.groupFaces(groupings: part.groupings)) != nil }
            self.writing = writing
            let isSaved = await writing.value
            self.writing = nil
            guard isSaved else { return }
        }
        needsSorting = !isComplete
        guard !found.isEmpty else { return }
        await FacePeople.shared.refresh()
        Account.shared.syncSoon()
    }

    /// On battery it works only half of the time, so the phone stays cool.
    private func rest(_ started: ContinuousClock.Instant) async {
        let isWarm = ProcessInfo.processInfo.thermalState != .nominal
        guard isWarm || !PhotoIndex.isCharging else { return }
        try? await Task.sleep(for: started.duration(to: .now) * (isWarm ? 3 : 1))
    }

    private func canContinue() async -> Bool {
        while !Task.isCancelled {
            if isUrgent, isOn, let session = Account.shared.session { await sort(session) }
            guard let pause = PhotoIndex.pause else { return true }
            if status != .paused(pause) { status = .paused(pause) }
            try? await Task.sleep(for: .seconds(5))
        }
        return false
    }
}

actor FaceReader {
    /// Large enough for people in the back of a group.
    private static let pixels: CGFloat = 1600
    /// Smaller ones cannot be told apart.
    private static let smallest = 28.0
    private var comparer: FaceComparer?

    /// `nil` when the picture cannot be loaded now, for example because it is only in iCloud.
    func faces(on photo: PhotoItem) async throws -> [DetectedFace]? {
        guard let image = await PictureReader.picture(of: photo, pixels: Self.pixels), let file = FaceComparer.file else { return nil }
        try Task.checkCancellation()
        let comparer = try comparer ?? FaceComparer(file)
        self.comparer = comparer
        return try autoreleasepool {
            try FaceFinder.faces(in: image).filter { $0.pixels >= Self.smallest }.map { face in
                DetectedFace(
                    area: FaceBox(x: face.area.minX, y: face.area.minY, width: face.area.width, height: face.area.height),
                    score: Double(face.quality), embedding: try comparer.numbers(for: face.picture))
            }
        }
    }
}
