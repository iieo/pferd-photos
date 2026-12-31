import PhotoClient
import SwiftUI

/// Everyone this account shares with or has looked up, to compare the safety code.
struct PeoplePage: View {
    let open: (MenuView.Page) -> Void
    @Environment(Account.self) private var account
    @State private var people: [Contact]?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            RowGroup(note: "Vergleiche mit jeder Person einmal den Sicherheitscode. So merkst du, wenn jemand die Schlüssel vertauscht.") {
                Button { open(.findPerson) } label: { RowLabel(icon: "magnifyingglass", title: "Person suchen") }.accessibilityIdentifier("find-contact")
            }
            if people == nil, errorMessage == nil { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
            if let errorMessage { FormError(text: errorMessage).padding(.horizontal, 16) }
            RowGroup {
                ForEach(people ?? [], id: \.accountId) { person in
                    Button { open(.safetyCode(person.accountId)) } label: {
                        DetailRow(icon: person.trust == .verified ? "checkmark.shield" : "person", title: Text(verbatim: account.name(of: person.accountId, person.email)), detail: account.names[person.accountId] == nil ? note(person.trust) : Text("\(Text(verbatim: Account.address(person.email))) · \(note(person.trust))"), isWarning: person.trust == .changed)
                    }
                    .accessibilityIdentifier("contact-\(person.email)")
                }
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 16)
        .buttonStyle(.plain)
        .task(id: account.lastSync) {
            do { (people, errorMessage) = (try await account.signedIn().contacts(), nil) } catch { if !Task.isCancelled, people == nil { errorMessage = ErrorText.text(error) } }
        }
    }

    private func note(_ trust: Trust) -> Text {
        switch trust {
        case .verified: Text("Verglichen")
        case .unverified: Text("Nicht verglichen")
        case .changed: Text("Schlüssel geändert, bitte vergleichen")
        }
    }
}

struct FindPersonPage: View {
    let found: (String) -> Void
    @Environment(Account.self) private var account
    @State private var email = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            FormField(label: "E-Mail-Adresse", text: $email, kind: .person, note: "Die Person braucht ein Konto auf diesem Server.", id: "person-email")
            WorkButton(title: "Weiter", isEnabled: email.contains("@"), id: "find-person") { found(try await account.findPerson(email).accountId) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}
