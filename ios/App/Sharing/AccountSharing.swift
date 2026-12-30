import Foundation
import PhotoClient

/// Sharing with people and through links. The client checks every key, here it only gets words and a new state afterwards.
extension Account {
    struct NoAccount: LocalizedError {
        var errorDescription: String? { String(localized: "Unter dieser Adresse gibt es hier kein Konto. Du kannst der Person stattdessen einen Link schicken.") }
    }

    struct OwnAddress: LocalizedError {
        var errorDescription: String? { String(localized: "Das ist deine eigene Adresse.") }
    }

    func findPerson(_ email: String) async throws -> Contact {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard address != self.email.lowercased() else { throw OwnAddress() }
        do { return try await signedIn().findContact(email: address) } catch ClientError.NotFound { throw NoAccount() }
    }

    func invite(_ person: String, to album: String, _ role: AlbumRole, leaveOutUnsafe: Bool) async throws {
        try await signedIn().invite(albumId: album, accountId: person, role: role, leaveOutUnsafe: leaveOutUnsafe)
        await changed()
    }

    func remove(_ person: String, fromAlbum id: String, withComments: Bool) async throws {
        do { try await signedIn().removeMember(albumId: id, accountId: person, deleteComments: withComments) } catch {
            await changed()
            throw error
        }
        await changed()
    }

    func leaveAlbum(_ id: String) async throws {
        try await signedIn().leaveAlbum(albumId: id)
        await changed()
    }

    /// `code` is the one that was on the screen while both were comparing.
    func verify(_ person: String, _ code: String) async throws {
        try await signedIn().verifyContact(accountId: person, safetyCode: code)
        await changed()
    }

    func createLink(_ link: NewLink, for album: String, leaveOutUnsafe: Bool) async throws -> SharedLink {
        let new = try await signedIn().createLink(albumId: album, link: link, leaveOutUnsafe: leaveOutUnsafe)
        await changed()
        return new
    }

    func endLink(_ id: String) async throws {
        try await signedIn().deleteLink(id: id)
        await changed()
    }
}
