import Foundation

nonisolated enum NoticeKind: String, Codable, CaseIterable, Sendable { case photos, comments, guests, trusted, backup }

/// Where a tap leads. Stands in the notification, so it has to be readable from text again.
nonisolated enum NoticeTarget: Equatable, Sendable {
    case album(String), albums, inbox, trusted, backup

    var text: String {
        switch self {
        case .album(let id): "album:\(id)"
        case .albums: "albums"
        case .inbox: "inbox"
        case .trusted: "trusted"
        case .backup: "backup"
        }
    }

    init?(_ text: String) {
        switch text {
        case "albums": self = .albums
        case "inbox": self = .inbox
        case "trusted": self = .trusted
        case "backup": self = .backup
        default:
            guard text.hasPrefix("album:"), text.count > 6 else { return nil }
            self = .album(String(text.dropFirst(6)))
        }
    }
}

nonisolated struct NoticeMessage: Equatable, Sendable {
    let kind: NoticeKind
    let title: String
    let body: String
    let target: NoticeTarget
}

nonisolated struct NoticeSettings: Codable, Equatable, Sendable {
    var kinds: Set<NoticeKind> = []
    /// Names of people and albums, also readable on the lock screen.
    var showsNames = false
    var muted: Set<String> = []

    private static let key = "noticeSettings"
    static func load() -> NoticeSettings { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? .init() }
    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key) }
    static func forget() { UserDefaults.standard.removeObject(forKey: key) }
}

/// One new photo or comment of somebody else.
nonisolated struct NoticeItem: Sendable, Equatable {
    let id: String
    var author: String?
}

nonisolated struct NoticeAlbum: Sendable, Equatable {
    let id: String
    let title: String
    var items: [NoticeItem]
}

/// What the person has already seen, and what a notification has already said. Only identifiers.
nonisolated struct NoticeMemory: Codable, Equatable, Sendable {
    var seen: [NoticeKind: Set<String>] = [:]
    var told: [NoticeKind: Set<String>] = [:]
    /// Last time the backup was complete or got further.
    var backupWasFine: Date?
    var left = 0
    /// For this time a notification about the backup was planned. Once it is over, it was shown.
    var alarm: Date?

    static let alarmDays = 3.0

    /// Everything not seen yet, if at least one of it was never announced. Announces everything together, so that one
    /// notification replaces the one before.
    mutating func news(_ kind: NoticeKind, _ current: Set<String>) -> Set<String>? {
        let new = current.subtracting(seen[kind] ?? [])
        defer { told[kind] = new }
        return new.isSubset(of: told[kind] ?? []) ? nil : new
    }

    mutating func markSeen(_ kind: NoticeKind, _ current: Set<String>) {
        seen[kind] = current
        told[kind] = []
    }

    mutating func forgetBackup() { (alarm, backupWasFine) = (nil, nil) }

    /// Returns when to warn, `nil` when that is already planned or was already said.
    mutating func nextAlarm(isFine: Bool, left: Int, now: Date) -> Date? {
        if isFine || left < self.left || backupWasFine == nil { backupWasFine = now }
        self.left = left
        let due = (backupWasFine ?? now).addingTimeInterval(Self.alarmDays * 86400)
        // A few hours more or less are not worth planning it anew.
        if let alarm, alarm <= now ? (backupWasFine ?? .distantPast) < alarm : abs(due.timeIntervalSince(alarm)) < 3600 { return nil }
        alarm = max(due, now.addingTimeInterval(60))
        return alarm
    }
}

/// Puts the news into words, few enough for a lock screen.
nonisolated enum NoticeText {
    static func photos(_ albums: [NoticeAlbum], withNames: Bool) -> NoticeMessage? {
        let albums = albums.filter { !$0.items.isEmpty }
        let count = albums.reduce(0) { $0 + $1.items.count }
        guard count > 0 else { return nil }
        let title = String(localized: "Neue Fotos")
        let target = albums.count == 1 ? NoticeTarget.album(albums[0].id) : .albums
        guard withNames else {
            return NoticeMessage(kind: .photos, title: title, body: albums.count == 1 ? String(localized: "\(count) neue Fotos in einem geteilten Album") : String(localized: "\(count) neue Fotos in \(albums.count) geteilten Alben"), target: target)
        }
        if albums.count == 1 {
            let people = authors(albums)
            let body = people.count == 1 ? String(localized: "\(people[0]) hat \(count) Fotos hinzugefügt") : people.count == 2 ? String(localized: "\(count) neue Fotos von \(people.formatted())") : String(localized: "\(count) neue Fotos")
            return NoticeMessage(kind: .photos, title: albums[0].title, body: body, target: target)
        }
        return NoticeMessage(kind: .photos, title: title, body: albums.count == 2 ? String(localized: "\(count) neue Fotos in \(albums.map { "„\($0.title)“" }.formatted())") : String(localized: "\(count) neue Fotos in \(albums.count) geteilten Alben"), target: target)
    }

    static func comments(_ albums: [NoticeAlbum], withNames: Bool) -> NoticeMessage? {
        let albums = albums.filter { !$0.items.isEmpty }
        let count = albums.reduce(0) { $0 + $1.items.count }
        guard count > 0 else { return nil }
        let target = albums.count == 1 ? NoticeTarget.album(albums[0].id) : .albums
        let people = authors(albums)
        let body = withNames && (1...2).contains(people.count) ? String(localized: "\(count) neue Kommentare von \(people.formatted())") : String(localized: "\(count) neue Kommentare zu geteilten Fotos")
        return NoticeMessage(kind: .comments, title: withNames && albums.count == 1 ? albums[0].title : String(localized: "Neue Kommentare"), body: body, target: target)
    }

    static func guests(_ count: Int) -> NoticeMessage? {
        count == 0 ? nil : NoticeMessage(kind: .guests, title: String(localized: "Fotos von Gästen"), body: String(localized: "\(count) Fotos warten im Eingang auf dich"), target: .inbox)
    }

    /// Empty when somebody is not known, because then the sentence would be wrong.
    private static func authors(_ albums: [NoticeAlbum]) -> [String] {
        let names = albums.flatMap(\.items).map(\.author)
        return names.contains(nil) ? [] : Set(names.compactMap(\.self)).sorted()
    }
}
