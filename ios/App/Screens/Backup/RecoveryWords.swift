import LocalAuthentication
import PhotoClient
import SwiftUI
import UniformTypeIdentifiers

/// The words and the account number, hidden as soon as the app is not in front.
struct RecoveryWords: View {
    let words: String
    let accountID: String
    var hint: LocalizedStringKey = "Schreib diese 24 Wörter mit der Kontonummer auf Papier und bewahre sie sicher auf. Vergisst du dein Passwort, sind sie der einzige Weg zu deinen Fotos."
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var wasCopied = false

    private var list: [String] { words.split(separator: " ").map(String.init) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Hint(hint)
            VStack(alignment: .leading, spacing: 14) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .leading), count: typeSize.isAccessibilitySize ? 1 : 2), spacing: 8) {
                    ForEach(Array(list.enumerated()), id: \.offset) { index, word in
                        HStack(spacing: 8) {
                            Text((index + 1).formatted()).font(.brand(14, relativeTo: .footnote)).monospacedDigit().foregroundStyle(Theme.muted).frame(minWidth: 22, alignment: .trailing)
                            Text(word).font(.brand(17, .semibold))
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(index + 1): \(word)")
                        .accessibilityIdentifier("word-\(index + 1)")
                    }
                }
                Line()
                VStack(alignment: .leading, spacing: 2) {
                    Text("Kontonummer").font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                    AccountNumber(number: accountID)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity)
            .background(Theme.pale, in: .rect(cornerRadius: 16))
            .privacySensitive()
            .opacity(scenePhase == .active ? 1 : 0)
            TextButton(title: wasCopied ? "Kopiert, wird in 2 Minuten gelöscht" : "In die Zwischenablage kopieren", id: "copy-words", action: copy)
        }
    }

    private func copy() {
        // Stays on this device and disappears again.
        let text = String(localized: "Recovery Key: \(words)\nKontonummer: \(accountID)")
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true, .expirationDate: Date.now + 120])
        wasCopied = true
    }
}

/// In groups, because it is written down. Without them the system would also add hyphens at the end of a line.
struct AccountNumber: View {
    let number: String

    var body: some View {
        Text(verbatim: Self.grouped(number)).font(.system(.footnote, design: .monospaced)).textSelection(.enabled).accessibilityIdentifier("account-number")
    }

    nonisolated static func grouped(_ number: String) -> String {
        stride(from: 0, to: number.count, by: 4).map { String(number.dropFirst($0).prefix(4)) }.joined(separator: " ")
    }

    nonisolated static func plain(_ entered: String) -> String { entered.filter { !$0.isWhitespace }.lowercased() }
}

/// Asks for three of the words, so that nobody continues without having written them down.
struct RecoveryQuiz: View {
    let words: String
    let done: () -> Void
    @State private var positions: [Int] = []
    @State private var answers = ["", "", ""]
    @State private var isWrong = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Hint("Trag diese Wörter von deinem Zettel ein.")
            ForEach(Array(positions.enumerated()), id: \.offset) { index, position in
                FormField(label: "Wort \(position + 1)", text: $answers[index], id: "quiz-\(index)")
            }
            if isWrong { FormError(text: String(localized: "Mindestens ein Wort stimmt nicht. Geh zurück und sieh noch einmal nach.")) }
            Button(action: check) { Text("Prüfen").frame(maxWidth: .infinity) }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(answers.contains(where: \.isEmpty))
                .accessibilityIdentifier("quiz-check")
        }
        .onAppear { if positions.isEmpty { positions = Array((0..<24).shuffled().prefix(3)).sorted() } }
    }

    private func check() {
        let list = words.split(separator: " ").map(String.init)
        isWrong = !zip(positions, answers).allSatisfy { list.indices.contains($0) && list[$0] == $1.trimmingCharacters(in: .whitespaces).lowercased() }
        if isWrong {
            AccessibilityNotification.Announcement(String(localized: "Mindestens ein Wort stimmt nicht. Geh zurück und sieh noch einmal nach.")).post()
        } else { done() }
    }
}

/// The words come from the server, because another device can have replaced them.
struct LoadWords: View {
    let done: (String) -> Void
    @Environment(Account.self) private var account

    var body: some View {
        WorkButton(title: "Wörter laden", id: "load-words", startsAtOnce: true) {
            guard let session = await account.openSession() else { throw ClientError.Unauthorized }
            done(try await RecoveryWords.load(session))
        }
    }
}

extension RecoveryWords {
    struct NeedsConnection: LocalizedError {
        var errorDescription: String? { String(localized: "Deine Wörter kommen immer frisch vom Server, damit du nie veraltete aufschreibst. Prüfe deine Internetverbindung und versuche es noch einmal.") }
    }

    static func load(_ session: PhotoSession) async throws -> String {
        do { return try await session.recoveryWords() } catch ClientError.Network { throw NeedsConnection() }
    }
}

/// Shows the words again, only after Face ID or the code of the device.
struct RecoveryWordsAgain: View {
    @Environment(Account.self) private var account
    @State private var words: String?
    @State private var needsPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let words {
                RecoveryWords(words: words, accountID: account.session?.accountId() ?? "")
            } else if needsPassword {
                Hint("Dieses Gerät hat keinen Code. Bestätige stattdessen dein Passwort.")
                ConfirmForm { try await show() }
            } else {
                Hint("Achte darauf, dass dir niemand zusieht.")
                WorkButton(title: "Recovery Key anzeigen", id: "show-words") { try await unlock() }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func unlock() async throws {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { needsPassword = true; return }
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "Damit nur du deinen Recovery Key siehst.")) else { return }
        } catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) { return }
        try await show()
    }

    private func show() async throws {
        guard let session = await account.openSession() else { throw ClientError.Unauthorized }
        words = try await RecoveryWords.load(session)
    }
}
