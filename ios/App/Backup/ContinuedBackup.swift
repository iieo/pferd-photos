import BackgroundTasks
import Observation
import UIKit

/// A backup the person has started and that goes on at full speed after leaving the app, from iOS 26.
/// The system shows its progress and a way to stop it.
@Observable
final class ContinuedBackup {
    static let shared = ContinuedBackup()

    private(set) var isRunning = false
    private(set) var problem: String?
    /// Kept as an object, because the type does not exist on older systems.
    @ObservationIgnored private var task: BGTask?
    @ObservationIgnored private var watch: Task<Void, Never>?

    static var isAvailable: Bool { if #available(iOS 26, *) { true } else { false } }

    private var engine: BackupEngine { Account.shared.engine }

    /// Only from a tap, the system allows nothing else.
    func start() {
        guard #available(iOS 26, *), !isRunning else { return }
        problem = nil
        // A name can only be registered once while the app runs.
        let name = "\(Bundle.main.bundleIdentifier ?? "app").continued.\(UUID().uuidString)"
        let isKnown = BGTaskScheduler.shared.register(forTaskWithIdentifier: name, using: .main) { task in
            nonisolated(unsafe) let task = task
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
                ContinuedBackup.shared.run(task)
            }
        }
        let request = BGContinuedProcessingTaskRequest(identifier: name, title: String(localized: "Fotos werden gesichert"), subtitle: String(localized: "\(engine.unsaved.count) Fotos fehlen noch."))
        // Later would mean that leaving the app now stops it, although it was promised.
        request.strategy = .fail
        do {
            guard isKnown else { throw CocoaError(.featureUnsupported) }
            try BGTaskScheduler.shared.submit(request)
        } catch {
            problem = String(localized: "Das iPhone lässt das gerade nicht zu. Lass die App offen oder versuche es später noch einmal.")
        }
    }

    @available(iOS 26, *)
    private func run(_ task: BGContinuedProcessingTask) {
        guard !isRunning, engine.isOpen else { return task.setTaskCompleted(success: false) }
        (self.task, isRunning, engine.isContinued) = (task, true, true)
        task.expirationHandler = { Task { @MainActor in await ContinuedBackup.shared.end(isExpired: true) } }
        let atStart = engine.unsaved.count
        task.progress.totalUnitCount = 1_000_000
        engine.wake()
        watch = Task {
            while !Task.isCancelled {
                let queue = await engine.queueProgress()
                guard !Task.isCancelled else { return }
                let left = engine.unsaved.count
                let progress = BackgroundPlan.progress(atStart: atStart, left: left, queueSent: queue.sent, queueTotal: queue.total)
                // New photos come in between, and a bar that goes back looks broken.
                task.progress.completedUnitCount = max(task.progress.completedUnitCount, Int64(progress * 1_000_000))
                if case .paused = engine.status {
                    task.updateTitle(task.title, subtitle: String(localized: "Pause, \(left) Fotos fehlen noch"))
                } else {
                    task.updateTitle(task.title, subtitle: String(localized: "\(engine.saved) von \(engine.total) gesichert"))
                }
                switch engine.status {
                case .done, .off, .blocked: return await end(isExpired: false)
                default: try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    /// Stopped by the person, by the system, or because there is nothing left to do.
    private func end(isExpired: Bool) async {
        guard let task else { return }
        self.task = nil
        if isExpired { watch?.cancel() }
        (isRunning, engine.isContinued) = (false, false)
        let isComplete = engine.status == .done && engine.unsaved.isEmpty
        if UIApplication.shared.applicationState == .background {
            await engine.appWentToBackground(seconds: isExpired ? 4 : 20)
        }
        if isComplete, #available(iOS 26, *), let task = task as? BGContinuedProcessingTask { task.progress.completedUnitCount = task.progress.totalUnitCount }
        task.setTaskCompleted(success: isComplete)
    }
}
