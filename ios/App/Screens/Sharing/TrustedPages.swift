import PhotoClient
import SwiftUI

/// Someone who gets into the account after a waiting time, in case its owner no longer does.
struct TrustedPage: View {
    let open: (MenuView.Page) -> Void
    @Environment(Account.self) private var account
    @State private var contact: TrustedContactInfo?
    @State private var others: [TrustedAccount] = []
    @State private var isLoaded = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let errorMessage { FormError(text: errorMessage).padding(16) }
            if isLoaded {
                if let request = account.accessRequest { AccessRequestCard(request: request) { open(.changeKey(.remove)) } }
                if let contact {
                    DetailRow(icon: "person", title: Text(verbatim: account.fullName(of: contact.accountId, contact.email)), detail: Text("Kommt \(contact.waitDays) Tage nach einer Anfrage in dein Konto"), leadsSomewhere: false).accessibilityIdentifier("trusted-contact")
                    Line()
                    Button { open(.trustedFind) } label: { RowLabel(icon: "person.2", title: "Andere Person wählen") }.accessibilityIdentifier("trusted-replace")
                    Line()
                    Button { open(.changeKey(.remove)) } label: { RowLabel(icon: "person.badge.minus", title: "Vertrauensperson entfernen").foregroundStyle(Theme.danger) }.accessibilityIdentifier("trusted-remove")
                    Hint("Für beides bekommst du einen neuen Recovery Key, weil die bisherige Person den alten hat.").padding(16)
                } else {
                    Hint("Verlierst du Passwort und Recovery Key, kommt diese Person nach einer Wartezeit in dein Konto und kann dir helfen. Fragt sie an, bekommst du eine E-Mail und kannst ablehnen.").padding(16)
                    Button { open(.trustedFind) } label: { RowLabel(icon: "person.badge.plus", title: "Person auswählen") }.accessibilityIdentifier("trusted-choose")
                }
                if !others.isEmpty {
                    SectionTitle(text: "Du bist Vertrauensperson für").padding(.top, 10)
                    ForEach(others, id: \.accountId) { other in
                        Button { open(.trustedAccess(other.accountId)) } label: { DetailRow(icon: "person", title: Text(verbatim: account.fullName(of: other.accountId, other.email)), detail: other.note) }
                            .accessibilityIdentifier("trusted-\(other.email)")
                        Line()
                    }
                }
            } else if errorMessage == nil { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
        }
        .buttonStyle(.plain)
        .task(id: account.accessRequest) { await load() }
    }

    private func load() async {
        do {
            let session = try account.signedIn()
            (contact, others) = (try await session.account().trustedContact, try await session.trustedAccounts())
            isLoaded = true
        } catch { errorMessage = ErrorText.text(error) }
    }
}

extension TrustedAccount {
    var note: Text {
        guard let availableAt else { return Text("Wartezeit \(waitDays) Tage") }
        let date = Date(milliseconds: availableAt)
        return date <= .now ? Text("Zugang ist jetzt möglich") : Text("Zugang möglich ab \(date.formatted(date: .long, time: .shortened))")
    }
}

/// The trusted contact wants to get in. Doing nothing means yes, so it has to be seen everywhere.
struct AccessRequestCard: View {
    let request: TrustedContactInfo
    let changeKey: () -> Void
    @Environment(Account.self) private var account

    var body: some View {
        let name = request.email.isEmpty ? String(localized: "Deine Vertrauensperson") : account.fullName(of: request.accountId, request.email)
        let date = Date(milliseconds: request.availableAt ?? 0)
        if let claimedAt = request.claimedAt {
            NoticeCard(
                title: String(localized: "\(name) hat deinen Recovery Key"),
                text: String(localized: "Seit \(Date(milliseconds: claimedAt).formatted(date: .long, time: .shortened)) kann diese Person alles in deinem Konto öffnen. Ablehnen hilft nicht mehr. Willst du das nicht, erstelle einen neuen Recovery Key. Was sie schon gesehen oder geladen hat, bleibt ihr.")
            ) { UnderlinedButton(title: "Neuen Recovery Key erstellen", action: changeKey) }
        } else { NoticeCard(
            title: String(localized: "\(name) möchte in dein Konto"),
            text: date <= .now ? String(localized: "Die Wartezeit ist vorbei, die Person kommt jetzt hinein. Lehne ab, wenn du das nicht willst.") : String(localized: "Tust du nichts, kommt die Person am \(date.formatted(date: .long, time: .shortened)) hinein.")
        ) {
            WorkTextButton(title: "Ablehnen", role: .destructive, id: "reject-access") {
                do { try await account.signedIn().rejectTrustedContact() } catch {
                    await account.askServer()
                    throw error
                }
                await account.askServer()
            }
        } }
    }
}

/// Has to be compared, because this person gets the key to everything.
struct TrustedCodePage: View {
    let person: String
    let done: () -> Void
    @Environment(Account.self) private var account
    @State private var isVerified = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isVerified {
                Button(action: done) { Text("Weiter").frame(maxWidth: .infinity) }.buttonStyle(PrimaryButtonStyle()).padding(.horizontal, 16).accessibilityIdentifier("trusted-next")
            }
            SafetyCodeView(personID: person, done: { done() })
        }
        .task { isVerified = (try? await account.session?.contact(accountId: person).trust) == .verified }
    }
}

struct TrustedDaysPage: View {
    let person: String
    let replaces: (UInt32) -> Void
    let done: () -> Void
    @Environment(Account.self) private var account
    @State private var days: UInt32 = 14
    @State private var isAsking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Wartezeit").font(.brand(17, .semibold)).accessibilityAddTraits(.isHeader)
            Picker("Wartezeit", selection: $days) { ForEach([UInt32(7), 14, 30, 60], id: \.self) { Text("\($0) Tage").tag($0) } }.pickerStyleForChoices()
            Hint("So lange kannst du eine Anfrage ablehnen. Nimm mehr Tage, wenn du selten in deine E-Mails schaust.")
            Hint("Die Wartezeit hält der Server ein. Wer ihn betreibt und sich mit dieser Person abspricht, könnte sie umgehen.")
            if isAsking {
                Hint("Bestätige zuerst dein Passwort.")
                ConfirmForm { try await save() }
            } else {
                WorkButton(title: "Als Vertrauensperson festlegen", id: "trusted-save") { try await save() }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func save() async throws {
        let session = try account.signedIn()
        guard try await session.account().trustedContact == nil else { return replaces(days) }
        do { try await session.setTrustedContact(accountId: person, waitDays: days) } catch ClientError.RecentLoginRequired {
            isAsking = true
            return
        } catch ClientError.Conflict { return replaces(days) }
        done()
    }
}

/// The other side: getting into an account that has named this one.
struct TrustedAccessPage: View {
    let id: String
    let done: () -> Void
    @Environment(Account.self) private var account
    @State private var other: TrustedAccount?
    @State private var claimed: ClaimedAccount?
    @State private var errorMessage: String?
    @State private var asksToRequest = false
    @State private var asksToResign = false
    @State private var needsPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let errorMessage { FormError(text: errorMessage) }
            if let claimed {
                PersonHeader(id: claimed.accountId, email: claimed.email)
                RecoveryWords(words: claimed.recoveryWords, accountID: claimed.accountId, hint: "Mit diesen 24 Wörtern lässt sich ein neues Passwort setzen. Gib sie nur an \(claimed.email) weiter, oder melde dich ab und wähle beim Anmelden „Passwort vergessen“.")
            } else if let other { content(other) } else if errorMessage == nil { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .task { await load() }
        .confirmationDialog("Zugang anfragen?", isPresented: $asksToRequest, titleVisibility: .visible) {
            Button("Anfragen") { run { try await $0.requestTrustedAccess(accountId: id) } }
            Button("Abbrechen", role: .cancel) {}
        } message: { Text("Die Person bekommt sofort eine E-Mail und kann ablehnen.") }
        .confirmationDialog("Nicht mehr Vertrauensperson sein?", isPresented: $asksToResign, titleVisibility: .visible) {
            Button("Aufhören", role: .destructive) {
                run {
                    try await $0.resignTrustedAccess(accountId: id)
                    done()
                }
            }
            Button("Abbrechen", role: .cancel) {}
        } message: { Text("Du kommst dann nicht mehr in dieses Konto.") }
    }

    @ViewBuilder
    private func content(_ other: TrustedAccount) -> some View {
        PersonHeader(id: other.accountId, email: other.email)
        other.note.font(.brand(16)).foregroundStyle(Theme.muted).accessibilityIdentifier("trusted-state")
        if let availableAt = other.availableAt {
            if Date(milliseconds: availableAt) <= .now {
                Hint("Du siehst gleich den Recovery Key dieses Kontos. Damit lässt sich ein neues Passwort setzen.")
                if needsPassword { ConfirmForm { try await claim() } } else { WorkButton(title: "Recovery Key ansehen", id: "trusted-claim", work: claim) }
            } else { Hint("Bis dahin kann die Person ablehnen. Du bekommst vorher nichts zu sehen.") }
        } else {
            Hint("Kommt diese Person nicht mehr in ihr Konto, kannst du hier Zugang anfragen. Lehnt sie nicht ab, bekommst du nach \(other.waitDays) Tagen ihren Recovery Key.")
            Button { asksToRequest = true } label: { Text("Zugang anfragen").frame(maxWidth: .infinity) }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("trusted-request")
        }
        TextButton(title: "Nicht mehr Vertrauensperson sein", role: .destructive, id: "trusted-resign") { asksToResign = true }
    }

    private func load() async {
        do {
            other = try await account.signedIn().trustedAccounts().first { $0.accountId == id }
            if other == nil { errorMessage = String(localized: "Du bist nicht mehr Vertrauensperson für dieses Konto.") }
        } catch { errorMessage = ErrorText.text(error) }
    }

    private func claim() async throws {
        do { claimed = try await account.signedIn().claimTrustedAccess(accountId: id) } catch ClientError.RecentLoginRequired { needsPassword = true } catch ClientError.Forbidden { throw TooEarly() }
    }

    private struct TooEarly: LocalizedError { var errorDescription: String? { String(localized: "Die Wartezeit läuft noch, oder die Person hat abgelehnt.") } }

    private func run(_ work: @escaping (PhotoSession) async throws -> Void) {
        errorMessage = nil
        Task {
            do {
                try await work(account.signedIn())
                await load()
            } catch ClientError.Conflict { errorMessage = String(localized: "Diese Person hat gerade erst abgelehnt. Du kannst 7 Tage danach wieder anfragen.") } catch { errorMessage = ErrorText.text(error) }
        }
    }
}
