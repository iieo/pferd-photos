import PhotoClient
import SwiftUI

/// Everything between "no account" and a running backup, one question per page.
struct SetupView: View {
    enum Page: Hashable { case server, start, email, code, login, organization, forgot, claim, claimCode, words, quiz, options, albums }

    @Environment(Account.self) private var account
    @Environment(PanelControl.self) private var panel
    private let resuming: Bool
    private let leave: () -> Void
    private let firstAddress: String
    @State private var pages: [Page]
    @State private var server: PhotoServer?
    @State private var details: ServerDetails?
    @State private var address: String
    @State private var email = ""
    @State private var code = ""
    @State private var invite = ""
    @State private var password = ""
    @State private var enteredWords = ""
    @State private var accountID = ""
    @State private var ticket: String?
    @State private var locked: PendingSso?
    @State private var words: String?
    /// Waits for the answer whether unfinished uploads of the account so far may stay behind.
    @State private var leaving: CheckedContinuation<Bool, Never>?

    /// `resuming` continues after the words of a new account were not confirmed yet.
    init(resuming: Bool = false, leave: @escaping () -> Void) {
        self.leave = leave
        self.resuming = resuming
        _pages = State(initialValue: [resuming ? .words : .server])
        let known = Account.shared.serverURL
        firstAddress = known.isEmpty ? Bundle.main.object(forInfoDictionaryKey: "AppServer") as? String ?? "" : known
        _address = State(initialValue: firstAddress)
        _email = State(initialValue: Account.shared.email)
    }

    private var page: Page { pages.last ?? .server }

    var body: some View {
        PanelPage(title: title, page: page, back: back, keepsEntries: pages.count > 1) {
            content
                .padding(.horizontal, 16)
                .padding(.top, 8)
        }
        .holdsPanel(holds)
        .alert("Noch nicht alles gesichert", isPresented: Binding(get: { leaving != nil }, set: { if !$0 { answer(false) } })) {
            Button("Trotzdem anmelden", role: .destructive) { answer(true) }
            Button("Abbrechen", role: .cancel) { answer(false) }
        } message: {
            Text("Einiges aus deinem bisherigen Konto \(account.email) ist noch nicht gesichert und kommt dort auch nicht mehr an, wenn du dich mit einem anderen Konto anmeldest.")
        }
    }

    /// What would have to be typed, asked for or written down again.
    private var holds: Bool {
        if page == .options || page == .albums { return false }
        return [.code, .claimCode, .organization, .words, .quiz].contains(page) || address != firstAddress || email != account.email || !(password + enteredWords + invite + accountID).isEmpty
    }

    /// After the account exists there is no way back to the questions before.
    private var back: (() -> Void)? {
        if pages.count == 1 { return page == .server || resuming && page == .words ? leave : nil }
        return page == .words || page == .options ? nil : { pages.removeLast() }
    }

    private var title: LocalizedStringKey {
        switch page {
        case .server: "Sicherung einrichten"
        case .start: "Konto"
        case .email: "Konto anlegen"
        case .code: "E-Mail bestätigen"
        case .login: "Anmelden"
        case .organization: "Fotos entsperren"
        case .forgot: "Passwort vergessen"
        case .claim, .claimCode: "Konto übernehmen"
        case .words: "Dein Recovery Key"
        case .quiz: "Kurz prüfen"
        case .options: "Was wird gesichert?"
        case .albums: "Alben auswählen"
        }
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch page {
            case .server: serverPage
            case .start: startPage
            case .email: emailPage
            case .code: codePage
            case .login: loginPage
            case .organization: organizationPage
            case .forgot: forgotPage
            case .claim: claimPage
            case .claimCode: claimCodePage
            case .words: wordsPage
            case .quiz: RecoveryQuiz(words: words ?? "") { account.setRecoveryChecked(true); pages = [.options] }
            case .options: optionsPage
            case .albums: albumsPage
            }
        }
    }

    // MARK: Server

    @ViewBuilder
    private var serverPage: some View {
        Hint("Deine Fotos werden auf diesem Gerät verschlüsselt und dann auf deinen Server geladen. Wer den Server betreibt, kann sie nicht ansehen.")
        FormField(label: "Adresse deines Servers", text: $address, kind: .address, note: "Zum Beispiel photos.example.org", id: "server")
        WorkButton(title: "Weiter", isEnabled: !address.trimmingCharacters(in: .whitespaces).isEmpty, id: "server-next") {
            let server = try PhotoServer(config: Account.configuration(server: Self.complete(address)))
            details = try await server.server()
            self.server = server
            pages.append(.start)
        }
    }

    static func complete(_ address: String) -> String {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("://") { return text }
        #if DEBUG
        if text.hasPrefix("localhost") { return "http://\(text)" }
        #endif
        return "https://\(text)"
    }

    private func current() throws -> PhotoServer {
        guard let server else { throw ClientError.InvalidInput(field: "url") }
        return server
    }

    @ViewBuilder
    private var startPage: some View {
        if let details { Hint("Verbunden mit \(details.name).") }
        if details?.registration == .closed || account.isSignedIn {
            if !account.isSignedIn { Hint("Neue Konten legt hier nur der Betreiber an.") }
            Button { pages.append(.login) } label: { Text("Anmelden").frame(maxWidth: .infinity) }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("go-login")
            if details?.registration != .closed { TextButton(title: "Konto anlegen", id: "go-register") { pages.append(.email) } }
        } else {
            Button { pages.append(.email) } label: { Text("Konto anlegen").frame(maxWidth: .infinity) }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("go-register")
            TextButton(title: "Ich habe schon ein Konto", id: "go-login") { pages.append(.login) }
        }
        if details?.sso == true {
            WorkButton(title: "Mit deiner Organisation anmelden", id: "sso") { try await signInWithOrganization() }
        }
        links
    }

    @ViewBuilder
    private var links: some View {
        let pairs: [(LocalizedStringKey, String?)] = [("Datenschutz", details?.privacyUrl), ("Impressum", details?.imprintUrl)]
        HStack(spacing: 20) {
            ForEach(Array(pairs.enumerated()), id: \.offset) { _, pair in
                if let url = pair.1.flatMap(URL.init(string:)), url.scheme == "https" { Link(destination: url) { Text(pair.0).underline().frame(minWidth: 44, minHeight: 44).contentShape(.rect) } }
            }
        }
        .font(.brand(15))
    }

    // MARK: New account

    @ViewBuilder
    private var emailPage: some View {
        FormField(label: "E-Mail-Adresse", text: $email, kind: .email, note: "Dorthin schicken wir einen Code.", id: "email")
        if details?.registration == .invite {
            FormField(label: "Einladung", text: $invite, note: "Der Code, den du vom Betreiber bekommen hast.", id: "invite")
        }
        WorkButton(title: "Code schicken", isEnabled: email.contains("@") && (details?.registration != .invite || !invite.isEmpty), id: "send-code") {
            try await current().requestEmailCode(email: cleanEmail, purpose: .register)
            code = ""
            pages.append(.code)
        }
    }

    private var cleanEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    @ViewBuilder
    private var codePage: some View {
        if ticket == nil {
            Hint("Wir haben einen Code an \(cleanEmail) geschickt. Sieh auch im Spam nach.")
            FormField(label: "Code aus der E-Mail", text: $code, kind: .code, id: "code")
        } else {
            Hint("Für \(cleanEmail) gibt es noch kein Konto. Das Passwort entsperrt deine Fotos, deine Organisation kennt es nicht.")
            if details?.registration == .invite { FormField(label: "Einladung", text: $invite, id: "invite") }
        }
        newPasswordField
        WorkButton(title: "Konto anlegen", isEnabled: (ticket != nil || code.count >= 6) && password.count >= 10, id: "register") {
            let proof: RegistrationProof = ticket.map { .sso(ticket: $0) } ?? .emailCode(code: code.filter(\.isNumber))
            try await signIn(isNew: true) {
                let created = try await current().register(email: cleanEmail, proof: proof, invite: invite.isEmpty ? nil : invite.trimmingCharacters(in: .whitespaces), password: password)
                words = created.recoveryWords
                return created.session
            }
        }
    }

    private var newPasswordField: some View {
        FormField(label: "Neues Passwort", text: $password, kind: .newPassword, note: "Mindestens 10 Zeichen. Ein paar zufällige Wörter sind sicher und leicht zu merken.", id: "new-password")
    }

    // MARK: Sign in

    @ViewBuilder
    private var loginPage: some View {
        FormField(label: "E-Mail-Adresse", text: $email, kind: .email, id: "email")
        FormField(label: "Passwort", text: $password, kind: .password, id: "password")
        WorkButton(title: "Anmelden", isEnabled: email.contains("@") && !password.isEmpty, id: "login") {
            try await signIn {
                switch try await current().login(email: cleanEmail, password: password) {
                case .signedIn(let session): return session
                case .passkeyNeeded(let step):
                    let answer = try await SignInDialogs.shared.answer(step.request(), server: Self.complete(address))
                    return try await current().finishPasskey(step: step, credentialJson: answer)
                }
            }
        }
        TextButton(title: "Passwort vergessen", id: "forgot") { password = ""; pages.append(.forgot) }
    }

    private func signInWithOrganization() async throws {
        let server = try current()
        let request = try server.startSso()
        let code = try await SignInDialogs.shared.organizationCode(request.url)
        switch try await server.finishSso(code: code, verifier: request.verifier) {
        case .locked(let step): show(step)
        case .passkeyNeeded(let request):
            let answer = try await SignInDialogs.shared.answer(request, server: Self.complete(address))
            show(try await server.finishSsoPasskey(challengeId: request.challengeId, credentialJson: answer))
        case .unknown(let ticket, let email):
            self.ticket = ticket
            self.email = email
            password = ""
            pages.append(.code)
        }
    }

    private func show(_ step: PendingSso) {
        locked = step
        email = step.email()
        (password, enteredWords) = ("", "")
        pages.append(.organization)
    }

    @ViewBuilder
    private var organizationPage: some View {
        Hint("Deine Organisation hat dich bestätigt. Deine Fotos entsperrst nur du, mit deinem Passwort oder dem Recovery Key.")
        FormField(label: "Passwort", text: $password, kind: .password, id: "password")
        if password.isEmpty { FormField(label: "Oder die 24 Wörter", text: $enteredWords, kind: .words, id: "words") }
        WorkButton(title: "Entsperren", isEnabled: !password.isEmpty || !enteredWords.isEmpty, id: "unlock") {
            guard let locked else { return }
            try await signIn {
                password.isEmpty
                    ? try await current().unlockWithRecoveryWords(step: locked, words: enteredWords)
                    : try await current().unlockWithPassword(step: locked, password: password)
            }
        }
    }

    // MARK: Recovery

    @ViewBuilder
    private var forgotPage: some View {
        Hint("Mit deinem Recovery Key setzt du ein neues Passwort. Ohne die 24 Wörter kommt niemand an deine Fotos, auch der Betreiber nicht.")
        FormField(label: "E-Mail-Adresse", text: $email, kind: .email, id: "email")
        FormField(label: "Deine 24 Wörter", text: $enteredWords, kind: .words, note: "In der richtigen Reihenfolge, mit Leerzeichen dazwischen.", id: "words")
        newPasswordField
        WorkButton(title: "Passwort setzen", isEnabled: email.contains("@") && !enteredWords.isEmpty && password.count >= 10, id: "recover") {
            try await signIn { try await current().recover(email: cleanEmail, words: enteredWords, newPassword: password) }
        }
        TextButton(title: "Der Server wurde neu aufgesetzt", id: "go-claim") { pages.append(.claim) }
    }

    @ViewBuilder
    private var claimPage: some View {
        Hint("Hat der Server seine Datenbank verloren, sind deine Fotos noch da, aber dein Konto ist gesperrt. Mit Kontonummer und Recovery Key holst du es zurück.")
        FormField(label: "Kontonummer", text: $accountID, note: "Sie steht bei deinen 24 Wörtern.", id: "account-id")
        FormField(label: "E-Mail-Adresse", text: $email, kind: .email, id: "email")
        WorkButton(title: "Code schicken", isEnabled: !accountID.isEmpty && email.contains("@"), id: "send-code") {
            try await current().requestEmailCode(email: cleanEmail, purpose: .recoverFromStorage)
            code = ""
            pages.append(.claimCode)
        }
        TextButton(title: "Ich habe den Code vom Betreiber", id: "have-code") { code = ""; pages.append(.claimCode) }
            .disabled(accountID.isEmpty || !email.contains("@"))
    }

    @ViewBuilder
    private var claimCodePage: some View {
        FormField(label: "Code", text: $code, kind: .code, note: "Aus der E-Mail oder vom Betreiber.", id: "code")
        FormField(label: "Deine 24 Wörter", text: $enteredWords, kind: .words, id: "words")
        newPasswordField
        WorkButton(title: "Konto übernehmen", isEnabled: code.count >= 6 && !enteredWords.isEmpty && password.count >= 10, id: "claim") {
            try await signIn {
                try await current().recoverFromStorage(accountId: AccountNumber.plain(accountID), email: cleanEmail, code: code.filter(\.isNumber), words: enteredWords, newPassword: password)
            }
        }
    }

    // MARK: Finish

    private func answer(_ goesOn: Bool) {
        let waiting = leaving
        leaving = nil
        waiting?.resume(returning: goesOn)
    }

    private func signIn(isNew: Bool = false, _ work: () async throws -> PhotoSession) async throws {
        // A new account is another one even if the address is the same.
        if await account.leavesUploads(for: isNew ? nil : cleanEmail, server: Self.complete(address)) {
            let goesOn = await withCheckedContinuation { leaving = $0 }
            guard goesOn else { throw CancellationError() }
        }
        await account.closeForSignIn()
        do {
            let session = try await work()
            let goesOn = account.isSignedIn && session.keptLocalData()
            try await account.adopt(session, isRecoveryChecked: !isNew)
            (password, code, enteredWords, locked, ticket) = ("", "", "", nil, nil)
            // The same account keeps its choices.
            if goesOn { panel.close() } else { pages = [isNew ? .words : .options] }
        } catch {
            await account.reopen()
            throw error
        }
    }

    @ViewBuilder
    private var wordsPage: some View {
        if let words {
            RecoveryWords(words: words, accountID: account.session?.accountId() ?? "")
            Button { pages.append(.quiz) } label: { Text("Ich habe sie aufgeschrieben").frame(maxWidth: .infinity) }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("words-done")
        } else {
            LoadWords { words = $0 }
        }
    }

    @ViewBuilder
    private var optionsPage: some View {
        ScopeSetup { pages.append(.albums) }.padding(.horizontal, -16)
        if account.engine.settings.savesNothing { FormError(text: String(localized: "Wähle erst aus, was gesichert werden soll.")) }
        Button {
            account.engine.settings.isOn = true
            panel.close()
        } label: { Text("Sicherung starten").frame(maxWidth: .infinity) }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(account.engine.settings.savesNothing)
            .accessibilityIdentifier("start-backup")
        TextButton(title: "Später", id: "later") { panel.close() }
    }

    @ViewBuilder
    private var albumsPage: some View {
        Hint("Gesichert werden nur Fotos aus diesen Alben, auch alle, die noch dazukommen.")
        ScopeAlbums().padding(.horizontal, -16)
        Button { pages.removeLast() } label: { Text("Fertig").frame(maxWidth: .infinity) }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("albums-done")
    }
}
