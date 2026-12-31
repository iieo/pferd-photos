import Photos
import SwiftUI

/// What the backup did while the app was closed, and what keeps it from doing so right now.
struct BackgroundSection: View {
    @Environment(BackupEngine.self) private var engine
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var note = BackgroundNote()
    @State private var brakes: [BackgroundBrake] = []

    private struct Reason: Hashable { let phase: ScenePhase, status: Bool, usesCellular: Bool }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GroupTitle(text: "Bei geschlossener App")
            VStack(alignment: .leading, spacing: 14) {
                Text(Self.text(note)).font(.brand(16, .medium)).accessibilityIdentifier("background-last")
                ForEach(brakes, id: \.self) { brake in
                    VStack(alignment: .leading, spacing: 0) {
                        Label { Text(Self.text(brake)).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.circle").accessibilityHidden(true) }
                            .font(.brand(16))
                        if brake.opensSettings {
                            UnderlinedButton(title: "Einstellungen öffnen") { open(UIApplication.openSettingsURLString) }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("background-brake")
                }
                Hint("iOS entscheidet, wann die App weitermachen darf, am ehesten am Strom und im WLAN. Wische sie nicht aus der App-Übersicht nach oben weg. Dann pausiert die Sicherung, bis du die App wieder öffnest.")
                VStack(alignment: .leading, spacing: 0) {
                    Hint("Tipp: Lege in „Kurzbefehle“ unter „Automation“ für „Ladegerät“ die Aktion „Fotos sichern“ an und wähle „Sofort ausführen“. Dann startet die Sicherung, sobald du das iPhone lädst.")
                    UnderlinedButton(title: "Kurzbefehle öffnen") { open("shortcuts://") }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.pale, in: .rect(cornerRadius: 16))
        }
        .padding(.horizontal, 16)
        .task(id: Reason(phase: scenePhase, status: engine.status == .running, usesCellular: engine.settings.usesCellular)) { look() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.backgroundRefreshStatusDidChangeNotification).receive(on: RunLoop.main)) { _ in look() }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: RunLoop.main)) { _ in look() }
        .onChange(of: engine.pause) { look() }
    }

    private func look() {
        note = .load()
        brakes = BackgroundBrake.all(.init(
            refresh: UIApplication.shared.backgroundRefreshStatus, access: PHPhotoLibrary.authorizationStatus(for: .readWrite),
            isLowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, ignoresLowPower: engine.ignoresLowPower, pause: engine.pause))
    }

    private func open(_ address: String) {
        if let url = URL(string: address) { openURL(url) }
    }

    private static func text(_ note: BackgroundNote) -> String {
        guard let date = note.savedAt else { return String(localized: "Bisher wurde hier noch nichts gesichert.") }
        return String(localized: "Zuletzt \(note.count) Fotos gesichert, \(date.formatted(.relative(presentation: .named)))")
    }

    private static func text(_ brake: BackgroundBrake) -> String {
        switch brake {
        case .refreshOff: String(localized: "Die Hintergrundaktualisierung ist aus. iOS startet die App dann nicht von selbst zum Sichern.")
        case .refreshRestricted: String(localized: "Die Hintergrundaktualisierung ist auf diesem Gerät gesperrt, zum Beispiel durch die Bildschirmzeit.")
        case .chosenPhotosOnly: String(localized: "Die App sieht nur ausgewählte Fotos. Neue sichert sie erst, wenn sie auf alle zugreifen darf.")
        case .lowPower: String(localized: "Der Stromsparmodus ist an. Solange macht die Sicherung Pause.")
        case .lowData: String(localized: "Der Datensparmodus ist an. Danach geht es weiter.")
        case .onlyWifi: String(localized: "Gerade ist kein WLAN da. Mobilfunk ist für die Sicherung ausgeschaltet.")
        case .noConnection: String(localized: "Gerade gibt es keine Verbindung.")
        }
    }
}
