import Foundation
import Photos
import UIKit

/// What really happened while the app was not in front. Nothing here is an estimate.
nonisolated struct BackgroundNote: Codable, Equatable, Sendable {
    /// When the server last confirmed photos during a run in the background.
    var savedAt: Date?
    var count = 0

    static let key = "backgroundBackup"

    static func load() -> BackgroundNote { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? BackgroundNote() }

    static func add(_ count: Int, at date: Date = .now) {
        guard count > 0 else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(BackgroundNote(savedAt: date, count: count)), forKey: key)
    }
}

/// What keeps the backup from going on by itself, with the most lasting reason first.
nonisolated enum BackgroundBrake: CaseIterable, Hashable, Sendable {
    /// Only the first two can be changed by the person in the settings of this app.
    case refreshOff, chosenPhotosOnly, refreshRestricted, lowPower, lowData, onlyWifi, noConnection

    struct Conditions: Sendable {
        var refresh = UIBackgroundRefreshStatus.available
        var access = PHAuthorizationStatus.authorized
        var isLowPower = false
        /// The person has chosen to go on anyway.
        var ignoresLowPower = false
        var pause: BackupEngine.Pause?
    }

    static func all(_ now: Conditions) -> [BackgroundBrake] {
        allCases.filter {
            switch $0 {
            // In low power mode the system says the same, although the switch may be on.
            case .refreshOff: now.refresh == .denied && !now.isLowPower
            case .refreshRestricted: now.refresh == .restricted && !now.isLowPower
            case .chosenPhotosOnly: now.access == .limited
            case .lowPower: now.isLowPower && !now.ignoresLowPower
            case .lowData: now.pause == .lowData
            case .onlyWifi: now.pause == .onlyWifi
            case .noConnection: now.pause == .noConnection
            }
        }
    }

    var opensSettings: Bool { self == .refreshOff || self == .chosenPhotosOnly }
}

/// How much waits encrypted for the system, and how the seconds after leaving the app are used.
nonisolated enum BackgroundPlan {
    /// With so little left it is faster to send it now than to leave it to the system, which waits for power and Wi-Fi.
    static let quickBytes: UInt64 = 64 << 20
    /// Every step doubles, because each one asks the server again about the files before it.
    static let steps: [UInt64] = [32, 64, 128, 256, 512].map { $0 << 20 }

    struct Room: Equatable { let files: Int, bytes: UInt64 }

    /// Copies wait on this device, so a large stock is only for devices with plenty of space.
    static func room(free: Int64) -> Room { free > 6 << 30 ? Room(files: 100, bytes: 1 << 30) : Room(files: 40, bytes: 400 << 20) }

    /// Another step takes about twice as long as the last one.
    static func hasTime(forNext last: Duration, left: Duration) -> Bool { left > .seconds(1) && last * 2 < left }

    /// Between 0 and 1. `queue` is the part of the waiting files that was sent, so that a long video moves it too.
    static func progress(atStart: Int, left: Int, queueSent: UInt64, queueTotal: UInt64) -> Double {
        guard atStart > 0, left > 0 else { return 1 }
        let done = Double(max(0, atStart - left))
        let part = queueTotal > 0 ? min(1, Double(queueSent) / Double(queueTotal)) : 0
        return min(0.999, (done + part) / Double(atStart))
    }
}
