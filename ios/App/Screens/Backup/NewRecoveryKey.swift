import PhotoClient
import SwiftUI

/// Makes a new recovery key. The old one stays valid until the new words were asked for and the server has confirmed them.
struct NewRecoveryKeyPage: View {
    private enum Step { case start, password, words, quiz, turnOn, done }

    /// What happens to the trusted contact. Without a choice it stays.
    var change: TrustedContactChange?
    @Environment(Account.self) private var account
    @State private var step = Step.start
    @State private var words: String?
    @State private var contact: TrustedContactInfo?
    @State private var removesContact = false
    /// Why the trusted contact cannot get the new key.
    @State private var contactProblem: LocalizedStringKey?
    @State private var needsPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch step {
            case .start: start
            case .password:
                Hint("Bestätige zuerst dein Passwort.")
                ConfirmForm { try await prepare() }
            case .words:
                RecoveryWords(words: words ?? "", accountID: account.session?.accountId() ?? "")
                Button { step = .quiz } label: { Text("Ich habe sie aufgeschrieben").frame(maxWidth: .infinity) }
                    .buttonStyle(PrimaryButtonStyle())
                    .accessibilityIdentifier("words-done")
            case .quiz:
                RecoveryQuiz(words: words ?? "") { step = .turnOn }
                TextButton(title: "Wörter noch einmal ansehen", id: "words-again") { step = .words }
            case .turnOn: turnOn
            case .done:
                Label("Dein neuer Recovery Key gilt ab jetzt.", systemImage: "checkmark.circle").font(.brand(17, .semibold)).accessibilityIdentifier("new-key-done")
                Hint("Wirf den Zettel mit den alten Wörtern weg.")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .holdsSidebar([.words, .quiz, .turnOn].contains(step))
        .task { contact = try? await account.openSession()?.account().trustedContact }
        .onDisappear { if step == .turnOn { account.checkRecoveryKey() } }
    }

    @ViewBuilder
    private var start: some View {
        Hint("Du bekommst 24 neue Wörter. Die alten gelten weiter, bis du die neuen aufgeschrieben und geprüft hast.")
        Hint("Wer die alten Wörter kannte und schon früher Daten dieses Kontos vom Server geholt hat, kann es weiterhin öffnen. Dann hilft nur ein neues Konto.")
        if case .replace = change {
            Hint("Deine bisherige Vertrauensperson kommt danach nicht mehr in dein Konto. Die neue bekommt den neuen Recovery Key.")
        } else if change == .remove {
            Hint("Danach hat dein Konto keine Vertrauensperson mehr.")
        } else if let contact {
            if contact.email.isEmpty {
                Hint("Dein Konto hat eine Vertrauensperson, deren Adresse dieses Gerät nicht kennt. Vergleiche zuerst ihren Sicherheitscode oder entferne sie im letzten Schritt.")
            } else {
                Hint("Deine Vertrauensperson \(account.fullName(of: contact.accountId, contact.email)) bekommt den neuen Recovery Key automatisch.")
            }
        }
        Button { step = .password } label: { Text("Neue Wörter erstellen").frame(maxWidth: .infinity) }
            .buttonStyle(PrimaryButtonStyle())
            .accessibilityIdentifier("new-key-start")
    }

    @ViewBuilder
    private var turnOn: some View {
        Hint("Alles richtig. Danach gelten nur noch die neuen Wörter.")
        if let contactProblem {
            Hint(contactProblem)
            Hint("Du kannst sie entfernen und den neuen Recovery Key trotzdem einschalten. Bis dahin gelten die alten Wörter.")
            Toggle(isOn: $removesContact) { Text("Vertrauensperson entfernen").font(.brand(16, .medium)) }.toggleStyle(InkToggleStyle())
        }
        WorkButton(title: "Neuen Recovery Key einschalten", isEnabled: contactProblem == nil || removesContact, id: "new-key-confirm") {
            guard let session = account.session, let words else { throw ClientError.Unauthorized }
            do {
                try await session.confirmNewRecoveryKey(words: words, trustedContact: removesContact ? .remove : change ?? contact.map { .keep(accountId: $0.accountId) } ?? .remove)
            } catch ClientError.NotVerified {
                contactProblem = "Der Sicherheitscode deiner Vertrauensperson ist nicht verglichen."
                return
            } catch ClientError.IdentityChanged {
                contactProblem = "Der Schlüssel deiner Vertrauensperson hat sich geändert."
                return
            } catch ClientError.NotFound {
                contact = try await session.account().trustedContact
                guard contact != nil, !removesContact else { throw WordsAreGone() }
                contactProblem = "Das Konto deiner Vertrauensperson gibt es nicht mehr."
                return
            } catch ClientError.Conflict {
                // Someone else than shown is the trusted contact now, or nobody. The person decides again.
                contact = try await session.account().trustedContact
                removesContact = false
                contactProblem = contact.map { $0.email.isEmpty ? "Deine Vertrauensperson hat sich gerade geändert, und dieses Gerät kennt ihre Adresse nicht." : "Deine Vertrauensperson hat sich gerade geändert. Jetzt ist es \(account.fullName(of: $0.accountId, $0.email))." }
                return
            } catch ClientError.RecentLoginRequired {
                // Writing the words down took longer than the confirmation lasts.
                needsPassword = true
                return
            }
            self.words = nil
            needsPassword = false
            step = .done
            AccessibilityNotification.Announcement(String(localized: "Dein neuer Recovery Key gilt ab jetzt.")).post()
        }
        if needsPassword {
            Hint("Bestätige noch einmal dein Passwort und tippe dann wieder auf „Einschalten“.")
            ConfirmForm { needsPassword = false }
        }
    }

    private struct WordsAreGone: LocalizedError {
        var errorDescription: String? { String(localized: "Diese neuen Wörter gelten nicht. Geh zurück und erstelle neue, die alten gelten weiter.") }
    }

    private func prepare() async throws {
        guard let session = account.session else { throw ClientError.Unauthorized }
        // Must be known for certain, otherwise the new key would silently remove them.
        contact = try await session.account().trustedContact
        do {
            words = try await session.prepareNewRecoveryKey()
        } catch ClientError.Conflict {
            // An earlier attempt was cut off. First find out what became of it.
            try await account.askRecoveryKeyState()
            words = try await session.prepareNewRecoveryKey()
        }
        step = .words
    }
}
