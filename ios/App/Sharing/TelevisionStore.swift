import Foundation
import Observation
import PhotoClient

/// The server does not say which televisions are running, so this device remembers those it has started.
@Observable
final class TelevisionStore {
    static let shared = TelevisionStore()

    struct Running: Codable, Identifiable, Equatable {
        let code: String
        let safetyCode: String
        let album: String
        let until: Date
        var id: String { code }
        var television: Television { Television(code: code, safetyCode: safetyCode) }
    }

    private static let key = "televisions"
    private(set) var all = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([Running].self, from: $0) } ?? []

    func running(for album: String) -> [Running] { all.filter { $0.album == album && $0.until > .now } }

    func show(_ album: String, on television: Television) async throws {
        try await Account.shared.signedIn().showOnTelevision(television: television, albumId: album)
        // The server ends it after 12 hours by itself, and an album only runs on one television.
        save(all.filter { $0.until > .now && $0.album != album } + [Running(code: television.code, safetyCode: television.safetyCode, album: album, until: .now + 12 * 3600)])
    }

    func stop(_ running: Running) async throws {
        do { try await Account.shared.signedIn().stopTelevision(television: running.television) } catch ClientError.NotFound {
            // Has ended already.
        }
        save(all.filter { $0 != running })
    }

    func forget() { save([]) }

    private func save(_ new: [Running]) {
        all = new
        if new.isEmpty { UserDefaults.standard.removeObject(forKey: Self.key) } else { UserDefaults.standard.set(try? JSONEncoder().encode(new), forKey: Self.key) }
    }
}
