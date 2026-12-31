import Observation
import Photos
import UIKit

/// Looks through all photos, newest first, while the app is open or the phone is charging.
/// What is already known can be searched meanwhile.
@Observable
final class PhotoIndex {
    enum Pause { case lowPower, battery, warm, wifi }
    enum Status: Equatable { case off, working, paused(Pause), done }

    static let shared = PhotoIndex()
    private static let key = "searchesContent"

    private(set) var status = Status.done
    private(set) var done = 0
    private(set) var total = 0
    /// Increases when there is more to find.
    private(set) var revision = 0
    private(set) var isOn = UserDefaults.standard.object(forKey: key) as? Bool ?? true

    @ObservationIgnored private weak var library: PhotoLibrary?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var needsRun = false
    @ObservationIgnored private var isAwake = false
    /// Could not be loaded since the app was started.
    @ObservationIgnored private var unreadable: Set<String> = []
    @ObservationIgnored private let reader = PictureReader()
    @ObservationIgnored private(set) var isFinished = false

    func connect(to library: PhotoLibrary) {
        self.library = library
        if isOn { Task { await showStacks() } }
    }

    func setOn(_ isOn: Bool) {
        guard isOn != self.isOn else { return }
        self.isOn = isOn
        UserDefaults.standard.set(isOn, forKey: Self.key)
        if isOn { return wake() }
        task?.cancel()
        Task {
            await task?.value
            guard !self.isOn else { return }
            await NoteBook.shared.deleteEverything()
            await TopicSorter.shared.forget()
            (status, done, total) = (.off, 0, 0)
            revision += 1
            library?.use(PhotoStacks())
        }
    }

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
        isAwake = true
        wake()
        while let task { await task.value }
        isAwake = false
    }

    /// Something changed in the library. Many calls in a row lead to one look.
    func wake() {
        guard isOn else { return status = .off }
        needsRun = true
        guard isAwake, task == nil, library != nil else { return }
        task = Task(priority: .utility) {
            while needsRun, !Task.isCancelled {
                needsRun = false
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { await run() }
            }
            task = nil
            if needsRun, isAwake { wake() }
        }
    }

    private func run() async {
        guard let library, library.canRead else { return }
        // Before the first unlock after a restart the key cannot be read.
        guard (try? await NoteBook.shared.open()) != nil else { return }
        let everything = await library.everything()
        let jobs = await NoteBook.shared.plan(everything, formerNames: library.formerNames).filter { !unreadable.contains($0.item.id) }
        guard !Task.isCancelled else { return }
        let new = jobs.count { $0.isNew || $0.isWithoutMeaning }
        total = everything.count
        done = total - new
        isFinished = false
        await look(at: jobs)
        await reader.rest()
        guard !Task.isCancelled, !needsRun else { return }
        await showStacks()
        guard done >= total else { return }
        await readTexts()
        guard !Task.isCancelled, !needsRun else { return }
        if await NoteBook.shared.withoutText().allSatisfy(unreadable.contains) { isFinished = true }
        status = .done
    }

    private func look(at jobs: [NoteBook.Job]) async {
        var results: [PictureReader.Result] = []
        var lastSave = ContinuousClock.now
        func save() async {
            guard !results.isEmpty else { return }
            await NoteBook.shared.finish(results)
            done += results.count { $0.note != nil || !$0.meanings.isEmpty }
            results = []
            lastSave = .now
            revision += 1
        }
        var waitsForWifi = false
        for job in jobs {
            guard await canContinue() else { break }
            if job.item.backup != nil, Account.shared.engine.isConnectionLimited || Account.shared.engine.pause == .noConnection {
                waitsForWifi = true
                continue
            }
            let counts = job.isNew || job.isWithoutMeaning
            if status != .working, counts { status = .working }
            let started = ContinuousClock.now
            if let result = await reader.read(job) { results.append(result) } else {
                unreadable.insert(job.item.id)
                if counts { done += 1 }
            }
            if lastSave.duration(to: .now) > .seconds(2) || results.count >= 50 { await save() }
            await rest(started)
        }
        await save()
        if waitsForWifi { status = .paused(.wifi) }
    }

    /// Reading text takes much longer than looking, so most pictures wait for the charger.
    private func readTexts() async {
        guard Self.isCharging, let library else { return }
        var results: [PictureReader.Result] = []
        for id in await NoteBook.shared.withoutText() where !unreadable.contains(id) {
            guard Self.isCharging, !needsRun, await canContinue() else { break }
            guard let item = await library.list(.items(ids: [id])).items(withIDs: [id]).first else { continue }
            if item.backup != nil, Account.shared.engine.isConnectionLimited { continue }
            if let result = await reader.readText(item) { results.append(result) } else { unreadable.insert(id) }
            if results.count >= 20 {
                await NoteBook.shared.finish(results)
                results = []
                revision += 1
            }
        }
        if !results.isEmpty {
            await NoteBook.shared.finish(results)
            revision += 1
        }
    }

    /// On battery it works only half of the time, so the phone stays cool and other things stay quick.
    private func rest(_ started: ContinuousClock.Instant) async {
        let isWarm = ProcessInfo.processInfo.thermalState != .nominal
        guard isWarm || !Self.isCharging else { return }
        try? await Task.sleep(for: started.duration(to: .now) * (isWarm ? 3 : 1))
    }

    /// Waits while the phone needs a break. `false` when the work should end.
    private func canContinue() async -> Bool {
        while !Task.isCancelled {
            guard let pause = Self.pause else { return true }
            if status != .paused(pause) { status = .paused(pause) }
            try? await Task.sleep(for: .seconds(5))
        }
        return false
    }

    static var pause: Pause? {
        if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue { return .warm }
        if ProcessInfo.processInfo.isLowPowerModeEnabled, !isCharging { return .lowPower }
        if UIDevice.current.batteryState == .unplugged, UIDevice.current.batteryLevel < 0.2 { return .battery }
        return nil
    }

    static var isCharging: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        [.charging, .full].contains(UIDevice.current.batteryState)
        #endif
    }

    // MARK: Stacks

    /// Photos move behind others only between two looks, not while somebody scrolls through a growing index.
    private func showStacks() async {
        guard (try? await NoteBook.shared.open()) != nil, isOn else { return }
        library?.use(await NoteBook.shared.stacks())
    }

    func dissolve(_ ids: [String]) async -> Receipts.Undo {
        let best = await NoteBook.shared.dissolve(ids)
        await showStacks()
        return { [self] in
            await NoteBook.shared.join(ids, best: best)
            await showStacks()
            return nil
        }
    }

    func choose(_ best: String, of ids: [String]) async {
        await NoteBook.shared.choose(best, of: ids)
        await showStacks()
    }
}
