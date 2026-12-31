import SwiftUI
import UIKit

/// Closes the app after it was left, and covers it as soon as it is not in front any more.
/// Only looks are kept out. The backup goes on, and nothing about the encryption changes.
@Observable
final class AppLock {
    static let shared = AppLock()
    static let delays = [0, 1, 5, 15]

    private(set) var isOn = LockFile.current.isOn
    private(set) var minutes = LockFile.current.minutes
    private(set) var isLocked = LockFile.current.isOn
    /// Nothing is built before that, so nothing can flash up at the start.
    private(set) var wasOpened = !LockFile.current.isOn
    /// The list of locked albums can never be read again, see `LockFile.isLost`. The person decides whether to go on without it.
    private(set) var hasLostLocks = LockFile.current.isLost
    private(set) var isAsking = false
    private(set) var problem: String?

    /// Locked albums that were open when the app was left also need the key again.
    var needsKey: Bool { isLocked || LockedAlbums.shared.needsKey }

    @ObservationIgnored private var leftAt: ContinuousClock.Instant?
    @ObservationIgnored private var hasAsked = false
    @ObservationIgnored private var curtains: [ObjectIdentifier: LockCurtain] = [:]
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Has to happen before the first screen appears.
    func watch() {
        func on(_ name: Notification.Name, _ work: @escaping @MainActor (Any?) -> Void) {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
                nonisolated(unsafe) let object = note.object
                MainActor.assumeIsolated { work(object) }
            }
        }
        on(UIScene.willDeactivateNotification) { [self] in cover($0, isLeaving: true) }
        on(UIScene.didEnterBackgroundNotification) { [self] in cover($0) }
        on(UIScene.willEnterForegroundNotification) { [self] scene in
            // At the start only this one comes.
            if !wasOpened { cameBack() }
            cover(scene)
        }
        on(UIScene.didActivateNotification) { [self] scene in
            cover(scene)
            if needsKey, !hasAsked, !hasLostLocks { Task { await open() } }
        }
        on(UIScene.didDisconnectNotification) { [self] in if let scene = $0 as? UIScene { curtains[ObjectIdentifier(scene)] = nil } }
        on(UIApplication.didEnterBackgroundNotification) { [self] _ in left() }
        on(UIApplication.willEnterForegroundNotification) { [self] _ in cameBack() }
        // Whoever waits for the first unlock goes on, also in the background.
        on(UIApplication.protectedDataDidBecomeAvailableNotification) { _ in _ = LockedAlbums.shared.isReadable }
    }

    private func left() {
        leftAt = .now
        LockedAlbums.shared.wasLeft()
        if isOn, minutes == 0 { isLocked = true }
        coverAll()
    }

    private func cameBack() {
        hasAsked = false
        problem = nil
        let file = LockFile.current
        _ = LockedAlbums.shared.isReadable
        (isOn, minutes, hasLostLocks) = (file.isOn, file.minutes, file.isLost)
        // This clock goes on while the device sleeps and cannot be turned back.
        if isOn, !wasOpened || leftAt.map({ $0.duration(to: .now) >= .seconds(minutes * 60) }) ?? true { isLocked = true }
        if !isOn, !wasOpened { (isLocked, wasOpened) = (false, true) }
        coverAll()
    }

    func open() async {
        guard needsKey, !isAsking else { return }
        (hasAsked, isAsking, problem) = (true, true, nil)
        defer { isAsking = false }
        do {
            guard try await DeviceKey.confirm(isLocked ? String(localized: "Damit nur du deine Fotos siehst.") : String(localized: "Damit nur du dieses Album siehst.")) else { return }
            if hasLostLocks { try LockFile.startOver() }
            let file = LockFile.current
            guard !file.isUnreadable, LockedAlbums.shared.isReadable else { throw DeviceKey.Failure.notConfirmed }
            (isOn, minutes, isLocked, wasOpened, hasLostLocks) = (file.isOn, file.minutes, false, true, false)
            LockedAlbums.shared.wasConfirmed()
            uncover()
        } catch {
            problem = ErrorText.text(error)
            AccessibilityNotification.Announcement(ErrorText.text(error)).post()
        }
    }

    /// Instead of the key, when only an album is closed. Everything above the album goes first: a stack, a comparison or the
    /// editor would still show its photos. The curtain stays until nothing of it is left.
    func leaveAlbums() async {
        guard !isLocked, !isAsking else { return }
        (isAsking, problem) = (true, nil)
        defer { isAsking = false }
        guard !PanelControl.isAnyHeld else { return refuse(String(localized: "Hier sind noch Änderungen offen, die nicht gesichert sind. Entsperre, um sie zu sichern oder zu verwerfen.")) }
        guard await closeScreens() else { return refuse(String(localized: "Das hat nicht geklappt. Versuche es noch einmal.")) }
        // The app was closed meanwhile, or the key was shown.
        guard !isLocked, LockedAlbums.shared.needsKey else { return }
        LockedAlbums.shared.closeAll()
        uncover()
    }

    private func refuse(_ text: String) {
        problem = text
        AccessibilityNotification.Announcement(text).post()
    }

    private func closeScreens() async -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.filter { $0.session.role == .windowApplication }
        func covered() -> [UIViewController] { scenes.flatMap(\.windows).compactMap(\.rootViewController).filter { $0.presentedViewController != nil } }
        for _ in 0..<40 {
            let open = covered()
            if open.isEmpty { return true }
            // One that is just appearing cannot be closed yet.
            for screen in open where screen.presentedViewController?.isBeingPresented == false && screen.presentedViewController?.isBeingDismissed == false { screen.dismiss(animated: false) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return covered().isEmpty
    }

    private func uncover() {
        coverAll()
        guard !isLocked else { return }
        waiting.forEach { $0.resume() }
        waiting = []
    }

    /// For everything that wants to show something from outside, such as a widget or a notification.
    func whenOpen() async {
        guard isLocked else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    // MARK: Settings

    /// Turning it on and off needs the key. Nothing changes when the person cancels.
    func set(_ isOn: Bool) async throws {
        let reason = isOn ? String(localized: "Damit nur du die App sperren kannst.") : String(localized: "Damit nur du die Sperre ausschalten kannst.")
        guard isOn != self.isOn, try await DeviceKey.confirm(reason) else { return }
        try LockFile.change { $0.isOn = isOn }
        self.isOn = isOn
        // The home screen is not behind the lock.
        if isOn { MemoryPictures.empty() }
        coverAll()
    }

    func setMinutes(_ minutes: Int) throws {
        guard Self.delays.contains(minutes) else { return }
        try LockFile.change { $0.minutes = minutes }
        self.minutes = minutes
    }

    // MARK: Covering

    private func coverAll() { UIApplication.shared.connectedScenes.forEach { cover($0) } }

    private func cover(_ scene: Any?, isLeaving: Bool = false) {
        guard let scene = scene as? UIWindowScene, scene.session.role == .windowApplication else { return }
        let isAway = (isLeaving || scene.activationState != .foregroundActive) && (isOn || LockedAlbums.shared.hasOpen)
        let id = ObjectIdentifier(scene)
        guard needsKey || isAway else {
            curtains[id]?.lift()
            return
        }
        let curtain = curtains[id] ?? LockCurtain(scene)
        curtains[id] = curtain
        curtain.fall(isClosed: needsKey)
    }
}
