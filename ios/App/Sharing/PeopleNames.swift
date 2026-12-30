import PhotoClient
import SwiftUI

/// Own words for people instead of addresses. They are settings of the encrypted account, so the server cannot read them and
/// the people themselves never see them.
extension Account {
    private static let namePrefix = "person-name:"

    static func names(_ session: PhotoSession) async -> [String: String] {
        let settings = (try? await session.settings()) ?? []
        return settings.reduce(into: [:]) { names, setting in
            guard setting.name.hasPrefix(namePrefix), let name = try? JSONDecoder().decode(String.self, from: Data(setting.valueJson.utf8)), !name.isEmpty else { return }
            names[String(setting.name.dropFirst(namePrefix.count))] = name
        }
    }

    /// An empty name shows the address again.
    func setName(_ name: String, of person: String) async throws {
        let short = String(name.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(60))
        try await signedIn().setSetting(name: Self.namePrefix + person, valueJson: String(decoding: JSONEncoder().encode(short), as: UTF8.self))
        await changed()
    }

    func name(of person: String, _ email: String?) -> String { names[person] ?? Self.address(email) }

    /// Where it matters who it really is, the address stays visible.
    func fullName(of person: String, _ email: String?) -> String {
        names[person].map { String(localized: "\($0) (\(Self.address(email)))") } ?? Self.address(email)
    }

    func name(of person: AlbumMember) -> String { name(of: person.accountId, person.email) }

    static func address(_ email: String?) -> String {
        guard let email, !email.isEmpty else { return String(localized: "Unbekannte Adresse") }
        return email
    }
}

/// Name and address one below the other, the address only once.
struct PersonHeader: View {
    let id: String
    let email: String
    @Environment(Account.self) private var account

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: account.name(of: id, email)).font(.brand(17, .semibold))
            if account.names[id] != nil { Text(verbatim: Account.address(email)).font(.brand(15)).foregroundStyle(Theme.muted) }
        }
        .accessibilityElement(children: .combine)
    }
}

struct NameRow: View {
    let id: String
    @Environment(Account.self) private var account
    @State private var isNaming = false
    @State private var text = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                text = account.names[id] ?? ""
                isNaming = true
            } label: { RowLabel(icon: "pencil", title: account.names[id] == nil ? "Namen geben" : "Namen ändern", leadsSomewhere: false) }
                .buttonStyle(.plain)
                .accessibilityIdentifier("name-person")
            if let errorMessage { FormError(text: errorMessage).padding(16) }
        }
        .alert("Name", isPresented: $isNaming) {
            TextField("Name", text: $text).textInputAutocapitalization(.words).accessibilityIdentifier("person-name")
            Button("Speichern") {
                errorMessage = nil
                Task { do { try await account.setName(text, of: id) } catch { errorMessage = ErrorText.text(error) } }
            }
            Button("Abbrechen", role: .cancel) {}
        } message: { Text("Nur du siehst diesen Namen.") }
    }
}
