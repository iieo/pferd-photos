import Observation
import PhotoClient
import UIKit
import UserNotifications

/// Notifications that this device makes itself after it has compared with the server. No push service is involved, so
/// nobody else learns anything, and they come only when iOS lets the app look.
@Observable
final class Notices: NSObject {
    static let shared = Notices()

    private(set) var settings = NoticeSettings.load()
    /// Where a tapped notification leads, until the screen has gone there.
    var target: NoticeTarget?
    @ObservationIgnored private var memory: NoticeMemory?
    @ObservationIgnored private var last: Task<Void, Never>?
    private nonisolated static let maximumAuthors = 40

    private var file: URL { BackupFiles.data.appending(path: "notices.json") }
    private var center: UNUserNotificationCenter { .current() }
    var isOn: Bool { !settings.kinds.isEmpty && Account.shared.isSignedIn }
    private var withNames: Bool { settings.showsNames && !AppLock.shared.isOn }

    /// Before the app has finished launching, or the tap that started it gets lost.
    func listen() { center.delegate = self }

    // MARK: Settings

    func status() async -> UNAuthorizationStatus { await center.notificationSettings().authorizationStatus }

    /// Asks for permission the first time. Returns `false` when it is missing.
    func set(_ kind: NoticeKind, _ isOn: Bool) async -> Bool {
        if isOn {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return false }
            settings.kinds.insert(kind)
        } else {
            settings.kinds.remove(kind)
            remove(kind)
        }
        settings.save()
        await run { notices in
            if kind == .backup, isOn { notices.memory?.forgetBackup() }
            await notices.markSeen(all: true)
        }
        BackgroundWork.schedule()
        return true
    }

    func setNames(_ isOn: Bool) { settings.showsNames = isOn; settings.save() }

    func setMuted(_ album: String, _ isMuted: Bool) {
        if isMuted { settings.muted.insert(album) } else { settings.muted.remove(album) }
        settings.save()
        Task { await run { await $0.markSeen() } }
    }

    /// After signing out nothing of the account is left here.
    func forget() {
        NoticeSettings.forget()
        (settings, memory, target) = (.init(), nil, nil)
        try? FileManager.default.removeItem(at: file)
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }

    // MARK: Looking

    /// The person is in the app or just left it, so everything that is there counts as seen.
    func appWasUsed() async {
        guard isOn else { return }
        for kind in [NoticeKind.photos, .comments, .guests, .backup] { center.removeDeliveredNotifications(withIdentifiers: [kind.rawValue]) }
        await run { await $0.markSeen() }
    }

    /// After a sync in the background.
    func look() async {
        guard isOn, UIApplication.shared.applicationState == .background else { return }
        await run { await $0.lookNow() }
    }

    /// After the backup was at work in the background.
    func backupChanged() async {
        guard settings.kinds.contains(.backup) else { return }
        await run { await $0.watchBackup() }
    }

    /// One after the other, they work with the same memory.
    private func run(_ work: @escaping (Notices) async -> Void) async {
        let previous = last
        let task = Task {
            await previous?.value
            guard isOn, let session = Account.shared.session else { return }
            if memory == nil { memory = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(NoticeMemory.self, from: $0) } ?? NoticeMemory() }
            await work(self)
            // Signed out or in again meanwhile, then `forget` was right.
            guard isOn, Account.shared.session === session, let memory else { return }
            try? JSONEncoder().encode(memory).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        last = task
        let time = UIApplication.shared.beginBackgroundTask()
        await task.value
        UIApplication.shared.endBackgroundTask(time)
    }

    private func markSeen(all: Bool = false) async {
        guard let albums = await albums() else { return }
        for kind in [NoticeKind.photos, .comments] where all || settings.kinds.contains(kind) { memory?.markSeen(kind, await Self.ids(kind, albums)) }
        memory?.markSeen(.guests, Set(guests.map(\.id)))
        await watchTrusted(isSeen: true)
        await watchBackup()
    }

    private func lookNow() async {
        // Which albums are locked is only known after the first unlock.
        guard let albums = await albums() else { return }
        for kind in [NoticeKind.photos, .comments] where settings.kinds.contains(kind) {
            guard let new = memory?.news(kind, await Self.ids(kind, albums)), !new.isEmpty else { continue }
            let found = await details(kind, new, in: albums)
            if let message = kind == .photos ? NoticeText.photos(found, withNames: withNames) : NoticeText.comments(found, withNames: withNames) { await post(message) }
        }
        if settings.kinds.contains(.guests), let new = memory?.news(.guests, Set(guests.map(\.id))), let message = NoticeText.guests(new.count) { await post(message) }
        await watchTrusted(isSeen: false)
        await watchBackup()
    }

    /// Without muted and locked ones.
    private func albums() async -> [Album]? {
        guard LockedAlbums.shared.isReadable else { return nil }
        if Account.shared.snapshot == nil { await Account.shared.reload() }
        return Account.shared.snapshot?.albums.filter { $0.isShared && isAllowed($0.id) }
    }

    private func isAllowed(_ album: String) -> Bool { !settings.muted.contains(album) && !LockedAlbums.shared.isLocked(album) }

    private var guests: [InboxFile] { Account.shared.inbox.filter { isAllowed($0.albumId) } }

    /// Of other people. The own changes, also from another device, are no news.
    private static func ids(_ kind: NoticeKind, _ albums: [Album]) async -> Set<String> {
        guard let session = Account.shared.session else { return [] }
        var found: Set<String> = []
        for album in albums {
            if kind == .photos {
                found.formUnion(((try? await BackupSnapshot.photos(session, .album(albumId: album.id))) ?? []).filter { !$0.isOwn }.map { "\(album.id) \($0.fileID)" })
            } else { found.formUnion(((try? await session.comments(albumId: album.id, fileId: nil)) ?? []).filter { !$0.isOwn }.map { "\(album.id) \($0.id)" }) }
        }
        return found
    }

    private func details(_ kind: NoticeKind, _ ids: Set<String>, in albums: [Album]) async -> [NoticeAlbum] {
        let account = Account.shared
        guard let session = account.session else { return [] }
        let byAlbum = Dictionary(grouping: ids.map { $0.split(separator: " ", maxSplits: 1).map(String.init) }.filter { $0.count == 2 }) { $0[0] }.mapValues { $0.map { $0[1] } }
        var result: [NoticeAlbum] = []
        for album in albums {
            guard let new = byAlbum[album.id] else { continue }
            var authors: [String: String] = [:]
            if withNames, kind == .comments {
                for comment in (try? await session.comments(albumId: album.id, fileId: nil)) ?? [] { authors[comment.id] = account.name(of: comment.authorId, comment.authorEmail) }
            } else if withNames, ids.count <= Self.maximumAuthors {
                for file in new {
                    guard let owner = try? await session.file(id: file).ownerId, let person = album.people.first(where: { $0.accountId == owner }) else { continue }
                    authors[file] = account.name(of: person)
                }
            }
            result.append(NoticeAlbum(id: album.id, title: album.title, items: new.map { NoticeItem(id: $0, author: authors[$0]) }))
        }
        return result
    }

    // MARK: Trusted contact

    /// Its days are known in advance, so iOS can say it even if the app never gets another chance to look.
    private func watchTrusted(isSeen: Bool) async {
        // Before the first answer of the server nobody knows whether there is a request.
        guard settings.kinds.contains(.trusted), let session = Account.shared.session, Account.shared.lastSync != nil else { return }
        let account = Account.shared
        let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(NoticeKind.trusted.rawValue) }
        var planned: Set<String> = []
        if let request = account.accessRequest {
            let isClaimed = request.claimedAt != nil
            let until = Date(milliseconds: request.availableAt ?? 0)
            let id = "\(request.accountId) \(request.requestedAt ?? 0) \(isClaimed)"
            if isSeen { memory?.markSeen(.trusted, [id]) } else if memory?.news(.trusted, [id]) != nil {
                let body = isClaimed ? String(localized: "Deine Vertrauensperson hat jetzt deinen Recovery Key. Öffne die App, wenn du das nicht willst.") : until <= .now ? String(localized: "Deine Vertrauensperson kann jetzt in dein Konto. Öffne die App, wenn du das nicht willst.") : String(localized: "Deine Vertrauensperson möchte in dein Konto. Tust du nichts, geht das ab \(until.formatted(date: .long, time: .shortened)).")
                await post(NoticeMessage(kind: .trusted, title: String(localized: "Zugang zu deinem Konto"), body: body, target: .trusted))
            }
            let dayBefore = until.addingTimeInterval(-86400)
            if !isClaimed, dayBefore > .now {
                planned.insert("trusted-soon")
                await post(NoticeMessage(kind: .trusted, title: String(localized: "Zugang zu deinem Konto"), body: String(localized: "Ab \(until.formatted(date: .abbreviated, time: .shortened)) kann deine Vertrauensperson in dein Konto. Bis dahin kannst du in der App ablehnen."), target: .trusted), id: "trusted-soon", at: dayBefore)
            }
        } else {
            memory?.markSeen(.trusted, [])
            center.removeDeliveredNotifications(withIdentifiers: [NoticeKind.trusted.rawValue, "trusted-soon"])
            center.removePendingNotificationRequests(withIdentifiers: ["trusted-soon"])
        }
        // The other way round: this account may help somebody after the waiting time.
        guard let others = try? await session.trustedAccounts() else { return }
        for other in others {
            guard let at = other.availableAt.map(Date.init(milliseconds:)), at > .now else { continue }
            let id = "trusted-help-\(other.accountId)"
            planned.insert(id)
            await post(NoticeMessage(kind: .trusted, title: String(localized: "Die Wartezeit ist vorbei"), body: String(localized: "Du kannst jemandem wieder in sein Konto helfen. Sieh in der App nach, ob die Anfrage noch gilt."), target: .trusted), id: id, at: at)
        }
        center.removePendingNotificationRequests(withIdentifiers: pending.filter { !planned.contains($0) })
    }

    // MARK: Backup

    /// Planned ahead and moved on whenever the backup is fine. So it also comes when iOS never lets the app look.
    private func watchBackup() async {
        let engine = Account.shared.engine
        guard settings.kinds.contains(.backup) else { return }
        guard engine.settings.isOn else {
            memory?.forgetBackup()
            return remove(.backup)
        }
        let isFine = engine.status == .done && engine.unsaved.isEmpty && Account.shared.syncProblem == nil && Account.shared.lastSync.map { $0 > .now.addingTimeInterval(-3600) } == true
        guard let time = memory?.nextAlarm(isFine: isFine, left: engine.unsaved.count, now: .now) else { return }
        await post(NoticeMessage(kind: .backup, title: String(localized: "Sicherung prüfen"), body: String(localized: "Seit 3 Tagen wurde sie nicht fertig, oder die App konnte nicht nachsehen. Öffne sie, dann geht es weiter oder du siehst den Grund."), target: .backup), at: time)
    }

    // MARK: iOS

    /// The same identifier replaces the notification before, so there is never more than one of a kind.
    private func post(_ message: NoticeMessage, id: String? = nil, at time: Date? = nil) async {
        let content = UNMutableNotificationContent()
        (content.title, content.body, content.sound) = (message.title, message.body, .default)
        content.threadIdentifier = message.kind.rawValue
        content.userInfo = ["target": message.target.text]
        let trigger = time.map { UNTimeIntervalNotificationTrigger(timeInterval: max(1, $0.timeIntervalSinceNow), repeats: false) }
        try? await center.add(UNNotificationRequest(identifier: id ?? message.kind.rawValue, content: content, trigger: trigger))
    }

    private func remove(_ kind: NoticeKind) {
        var ids = [kind.rawValue]
        if kind == .trusted { ids.append("trusted-soon") }
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
        guard kind == .trusted else { return }
        Task {
            let help = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix("trusted-help-") }
            center.removePendingNotificationRequests(withIdentifiers: help)
        }
    }
}

extension Notices: UNUserNotificationCenterDelegate {
    /// Whoever is in the app sees the news there.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        notification.request.identifier.hasPrefix(NoticeKind.trusted.rawValue) ? [.banner, .sound] : []
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier, let text = response.notification.request.content.userInfo["target"] as? String, let target = NoticeTarget(text) else { return }
        await MainActor.run { self.target = target }
    }
}
