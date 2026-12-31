import AppIntents

/// For the Shortcuts app, where people can start it by themselves, for example whenever the charger is connected.
/// It says only numbers, because it may run while the phone is locked.
struct SavePhotosIntent: AppIntent, ProgressReportingIntent {
    static let title: LocalizedStringResource = "Fotos sichern"
    static let description = IntentDescription("Sichert neue Fotos auf deinem Server, ohne die App zu öffnen.")
    static let openAppWhenRun = false

    enum Failure: Error, CustomLocalizedStringResourceConvertible {
        case notSetUp
        var localizedStringResource: LocalizedStringResource { "Die Sicherung ist nicht eingerichtet oder ausgeschaltet. Öffne die App unter „Sicherung“." }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let started = ContinuousClock.now
        guard await Account.shared.openSession() != nil, Account.shared.isUsable, Account.shared.engine.settings.isOn else { throw Failure.notSetUp }
        let saved: Int
        if #available(iOS 27, *) {
            saved = try await savesLonger()
        } else {
            // The system gives 30 seconds.
            saved = await Account.shared.engine.saveInBackground(until: started + .seconds(25))
        }
        BackgroundWork.schedule()
        let left = Account.shared.engine.unsaved.count
        if left == 0, Account.shared.engine.hasNothingToSave { return .result(value: String(localized: "Es ist nichts zum Sichern ausgewählt.")) }
        return .result(value: left == 0 ? String(localized: "Alles gesichert") : String(localized: "Neu gesichert: \(saved). Es fehlen noch: \(left)."))
    }
}

@available(iOS 27, *)
extension SavePhotosIntent: LongRunningIntent, CancellableIntent {
    @MainActor
    fileprivate func savesLonger() async throws -> Int {
        let engine = Account.shared.engine
        let work: @concurrent @Sendable () async -> Int = {
            await engine.saveInBackground { @MainActor progress in
                self.progress.totalUnitCount = 1_000_000
                self.progress.completedUnitCount = max(self.progress.completedUnitCount, Int64(progress * 1_000_000))
            }
        }
        return try await performBackgroundTask(operation: work) { _ in
            Task { @MainActor in engine.stopInBackground() }
        }
    }
}
