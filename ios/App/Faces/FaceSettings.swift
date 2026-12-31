import SwiftUI

/// Asks before anything is looked at, afterwards it shows how far the search is.
struct FaceSettingsPage: View {
    let setUpBackup: () -> Void
    /// After switching on, where the page was only opened for that.
    var finished: (() -> Void)?
    @Environment(Account.self) private var account
    @State private var isChecked = false
    @State private var asksToDelete = false
    @State private var isBusy = false
    @State private var errorMessage: String?
    private var index: FaceIndex { .shared }
    private var people: FacePeople { .shared }

    private var hasData: Bool { index.done > 0 || !people.named.isEmpty || !people.groups.isEmpty || !people.hidden.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !FaceIndex.isReady { missingBackup } else if !isChecked, index.status == .unknown { ProgressView().frame(maxWidth: .infinity, minHeight: 200) } else if index.isOn || hasData { state } else { question }
        }
        .task {
            index.wake()
            await index.check()
            isChecked = true
        }
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Personen in deinen Fotos").font(.brand(19, .semibold, relativeTo: .title3)).accessibilityAddTraits(.isHeader)
            Hint("Dein iPhone sucht Gesichter und legt ähnliche zusammen. Die Namen gibst du ihnen.")
            Hint("Damit es Gesichter vergleichen kann, merkt es sich deren Merkmale. Das sind biometrische Daten. Erkannt wird nur auf diesem Gerät. Merkmale und Namen werden verschlüsselt gesichert, damit deine anderen Geräte sie auch haben. Der Server kann sie nicht lesen.")
            Hint("Du kannst es jederzeit ausschalten und alles wieder löschen.")
        }
        .padding(.horizontal, 16)
    }

    private var missingBackup: some View {
        VStack(alignment: .leading, spacing: 16) {
            explanation
            Hint("Dafür brauchst du die Sicherung. Dort liegen die Namen verschlüsselt.").padding(.horizontal, 16)
            if !account.isSignedIn {
                Button(action: setUpBackup) { Text("Sicherung einrichten").frame(maxWidth: .infinity) }
                    .buttonStyle(PrimaryButtonStyle()).padding(.horizontal, 16).accessibilityIdentifier("faces-setup")
            }
        }
    }

    private var question: some View {
        VStack(alignment: .leading, spacing: 16) {
            explanation
            WorkButton(title: "Einschalten", id: "faces-on") {
                try await index.turnOn()
                AccessibilityNotification.Announcement(String(localized: "Gesichter werden jetzt gesucht.")).post()
                finished?()
            }
            .padding(.horizontal, 16)
        }
    }

    private var state: some View {
        VStack(alignment: .leading, spacing: 0) {
            FaceProgressView().padding(.bottom, 8)
            Toggle(isOn: Binding(get: { index.isOn }, set: { set($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Gesichter erkennen").font(.brand(16, .medium))
                    Text("Nur auf diesem Gerät. Ist es aus, bleiben Namen und Gruppen. Neue Fotos werden nicht durchgesehen.").font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                }
            }
            .toggleStyle(InkToggleStyle())
            .disabled(isBusy)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .accessibilityIdentifier("faces-toggle")
            Line()
            Hint("Fotos, die andere mit dir teilen, werden nicht durchsucht. Gesperrte Fotos werden nicht durchsucht und nicht gezeigt. Merkmale, die schon vor dem Sperren gefunden wurden, bleiben verschlüsselt gespeichert.").padding(16)
            TextButton(title: "Alle Gesichtsdaten löschen", role: .destructive, id: "faces-delete") { asksToDelete = true }
                .disabled(isBusy)
                .alert("Alle Gesichtsdaten löschen?", isPresented: $asksToDelete) {
                    Button("Löschen", role: .destructive) { run { try await index.deleteEverything() } }
                    Button("Abbrechen", role: .cancel) {}
                } message: { Text("Alle Merkmale, Namen und Gruppen werden gelöscht, auch die von gesperrten Fotos. Deine anderen Geräte löschen sie, sobald sie sich wieder mit dem Server abgleichen. Die Suche nach Gesichtern ist dann überall aus. Deine Fotos bleiben. Das lässt sich nicht rückgängig machen.") }
        }
        .holdsPanel(isBusy)
        .problemAlert($errorMessage)
    }

    private func set(_ isOn: Bool) { run { if isOn { try await index.turnOn() } else { try await index.turnOff() } } }

    private func run(_ work: @escaping () async throws -> Void) {
        (isBusy, errorMessage) = (true, nil)
        Task {
            defer { isBusy = false }
            do { try await work() } catch { errorMessage = ErrorText.text(error) }
        }
    }
}

struct FaceProgressView: View {
    private var index: FaceIndex { .shared }

    var body: some View {
        if index.isOn {
            VStack(alignment: .leading, spacing: 8) {
                if index.done < index.total { ProgressView(value: Double(index.done), total: Double(index.total)).tint(Theme.ink) }
                Text(text).font(.brand(15)).foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 16)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("faces-progress")
        }
    }

    private var text: LocalizedStringKey {
        switch index.status {
        case .unknown, .off, .working: "\(index.done) von \(index.total) Fotos durchgesehen."
        case .sorting: "\(index.done) von \(index.total) Fotos durchgesehen. Ähnliche Gesichter werden gerade zusammengelegt."
        case .paused(.lowPower): "\(index.done) von \(index.total) Fotos durchgesehen. Im Stromsparmodus ist Pause."
        case .paused(.battery): "\(index.done) von \(index.total) Fotos durchgesehen. Weiter geht es, wenn der Akku geladen wird."
        case .paused(.warm): "\(index.done) von \(index.total) Fotos durchgesehen. Das Gerät ist warm und bekommt eine Pause."
        case .paused(.wifi): "\(index.done) von \(index.total) Fotos durchgesehen. Die übrigen liegen in der Sicherung und warten auf WLAN."
        case .done: "Alle \(index.total) Fotos sind durchgesehen."
        }
    }
}
