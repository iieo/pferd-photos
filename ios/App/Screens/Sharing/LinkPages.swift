import PhotoClient
import SwiftUI
import UniformTypeIdentifiers

extension SharedLink {
    var name: String { label.isEmpty ? String(localized: "Ohne Namen") : label }
    var isOver: Bool { expiresAt.map { Date(milliseconds: $0) <= .now } ?? false }

    /// The most important things in one line.
    var summary: String {
        if isRevoked { return String(localized: "Wird beendet") }
        if isTampered { return String(localized: "Vom Server verändert, bitte beenden") }
        if isOver { return String(localized: "Abgelaufen") }
        var parts = [String(localized: "\(Int(clamping: views)) Aufrufe")]
        if let expiresAt { parts.append(String(localized: "bis \(Date(milliseconds: expiresAt).formatted(date: .abbreviated, time: .omitted))")) }
        if password != nil { parts.append(String(localized: "mit Passwort")) }
        if allowUpload { parts.append(String(localized: "Gäste dürfen hinzufügen")) }
        return parts.joined(separator: ", ")
    }
}

struct NewLinkPage: View {
    private enum Length: Int, CaseIterable { case day = 1, week = 7, month = 30, year = 365, always = 0 }

    let album: Album
    let created: (SharedLink) -> Void
    @Environment(Account.self) private var account
    @State private var label = ""
    @State private var length = Length.month
    @State private var allowsUpload = false
    @State private var limit = 100
    @State private var password = ""
    @State private var showsMore = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            FormField(label: "Für wen?", text: $label, note: "Nur du siehst das. Nimm für jede Person einen eigenen Link, dann kannst du ihn einzeln beenden.", id: "link-label")
            row("Gültig") {
                Picker("Gültig", selection: $length) {
                    Text("1 Tag").tag(Length.day)
                    Text("7 Tage").tag(Length.week)
                    Text("30 Tage").tag(Length.month)
                    Text("1 Jahr").tag(Length.year)
                    Text("Bis ich ihn beende").tag(Length.always)
                }
                .accessibilityIdentifier("link-length")
            }
            Button { withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { showsMore.toggle() } } label: {
                HStack {
                    Text("Mehr").font(.brand(16, .semibold))
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 13, weight: .semibold)).rotationEffect(.degrees(showsMore ? 180 : 0)).accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(showsMore ? Text("Ausgeklappt") : Text("Eingeklappt"))
            .accessibilityIdentifier("link-more")
            if showsMore {
                VStack(alignment: .leading, spacing: 16) {
                    FormField(label: "Passwort", text: $password, note: "Ohne das Passwort lässt sich der Link nicht öffnen. Schick es auf einem anderen Weg.", id: "link-password")
                    Toggle(isOn: $allowsUpload) { Text("Gäste dürfen Fotos hinzufügen").font(.brand(16, .medium)) }.toggleStyle(InkToggleStyle()).accessibilityIdentifier("link-upload")
                    if allowsUpload {
                        row("Höchstens") {
                            Picker("Höchstens", selection: $limit) { ForEach([10, 50, 100, 500], id: \.self) { Text("\($0) Dateien").tag($0) } }
                        }
                        Hint("Ihre Fotos landen zuerst in deinem Eingang. Ins Album kommen sie erst, wenn du sie übernimmst.")
                    }
                }
            }
            Hint("Wer den Link hat, sieht das ganze Album, auch was du später hinzufügst, und kann die Fotos sichern. Der Aufnahmeort wird nie mitgeschickt.")
            SafeShareButton(title: "Link erstellen", id: "create-link") { leaveOut in
                let end = length == .always ? nil : (Date.now + Double(length.rawValue) * 86400).milliseconds
                let link = NewLink(label: label.trimmingCharacters(in: .whitespacesAndNewlines), password: password.isEmpty ? nil : password, expiresAt: end, allowUpload: allowsUpload, uploadLimit: allowsUpload ? UInt32(limit) : nil)
                created(try await account.createLink(link, for: album.id, leaveOutUnsafe: leaveOut))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func row(_ title: LocalizedStringKey, @ViewBuilder picker: () -> some View) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout())
        return layout {
            Text(title).font(.brand(16, .medium)).accessibilityHidden(true)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
            picker().pickerStyle(.menu).labelsHidden().accessibilityLabel(title).padding(.leading, typeSize.isAccessibilitySize ? -12 : 0)
        }
        .frame(minHeight: 44)
    }
}

struct LinkPage: View {
    let link: SharedLink
    let done: () -> Void
    let another: () -> Void
    @Environment(Account.self) private var account
    @State private var wasCopied = false
    @State private var asksToEnd = false
    @State private var isWorking = false
    @State private var errorMessage: String?

    private var isUsable: Bool { !link.isOver && !link.isRevoked && !link.isTampered }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: link.name).font(.brand(17, .semibold))
                Text(link.summary).font(.brand(15)).foregroundStyle(Theme.muted).accessibilityIdentifier("link-summary")
            }
            if link.isTampered { Hint("Der Server hat Album, Ende oder Rechte dieses Links verändert. Beende ihn und frage den Betreiber nach dem Grund.") }
            if link.isRevoked { Hint("Der Server hat das Ende noch nicht bestätigt. Die App versucht es beim nächsten Abgleich wieder.") }
            if isUsable, let url = URL(string: link.url) {
                Text(verbatim: link.url).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted).lineLimit(2).truncationMode(.middle).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.pale, in: .rect(cornerRadius: 14)).privacySensitive().accessibilityIdentifier("link-url")
                ShareLink(item: url) { Text("Link schicken").frame(maxWidth: .infinity) }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("send-link")
                TextButton(title: wasCopied ? "Kopiert" : "Link kopieren", id: "copy-link") {
                    // Contains the key of the album, so it does not stay there.
                    UIPasteboard.general.setItems([[UTType.url.identifier: url, UTType.utf8PlainText.identifier: link.url]], options: [.expirationDate: Date.now + 600])
                    wasCopied = true
                    AccessibilityNotification.Announcement(String(localized: "Kopiert")).post()
                }
                if let password = link.password {
                    LabeledContent { Text(verbatim: password).textSelection(.enabled).privacySensitive() } label: { Text("Passwort").foregroundStyle(Theme.muted) }.font(.brand(16))
                }
                TextButton(title: "Noch einen Link erstellen", id: "another-link", action: another)
            }
            Line()
            if let errorMessage { FormError(text: errorMessage) }
            TextButton(title: isWorking ? "Bitte warten" : "Link beenden", role: .destructive, id: "end-link") { asksToEnd = true }.disabled(isWorking)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .confirmationDialog("Link beenden?", isPresented: $asksToEnd, titleVisibility: .visible) {
            Button("Beenden", role: .destructive, action: end)
            Button("Abbrechen", role: .cancel) {}
        } message: { Text("Er lässt sich dann nicht mehr öffnen. Fotos, die schon jemand gesichert hat, bleiben dort.") }
    }

    private func end() {
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                try await account.endLink(link.id)
                done()
            } catch { errorMessage = ErrorText.text(error) }
        }
    }
}
