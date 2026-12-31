import SwiftUI
import UserNotifications

struct NoticesPage: View {
    @Environment(Account.self) private var account
    @Environment(PhotoLibrary.self) private var library
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var notices = Notices.shared
    /// `nil` until iOS has answered.
    @State private var status: UNAuthorizationStatus?
    @State private var isAsking = false

    private var shared: [Album] { library.albums.filter { $0.isBackup && $0.isShared } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Hint("Dieses Gerät sieht selbst auf deinem Server nach, wenn iOS es lässt. Mitteilungen können deshalb Stunden später kommen oder ausbleiben, solange du die App nicht öffnest.").padding(.horizontal, 16).padding(.bottom, 10)
            if status == .denied {
                NoticeCard(title: String(localized: "Mitteilungen sind aus"), text: String(localized: "Erlaube sie in den Einstellungen dieses Geräts, dann kannst du hier wählen, welche du bekommst.")) {
                    UnderlinedButton(title: "Einstellungen öffnen") { if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) } }
                }
                .padding(.bottom, 10)
            }
            ForEach(NoticeKind.allCases, id: \.self) { kind in
                toggle(Text(kind.title), kind.detail, isOn: notices.settings.kinds.contains(kind)) { set(kind, $0) }
                    .disabled(status == .denied && !notices.settings.kinds.contains(kind) || isAsking)
                    .accessibilityIdentifier("notice-\(kind.rawValue)")
                Line()
            }
            SectionTitle(text: "Auf dem Sperrbildschirm").padding(.top, 8)
            toggle(Text("Namen zeigen"), AppLock.shared.isOn ? "Geht nicht, solange die App-Sperre an ist" : "Von Personen und Alben. Sonst steht dort nur, wie viel neu ist.", isOn: notices.settings.showsNames && !AppLock.shared.isOn) { notices.setNames($0) }
                .disabled(AppLock.shared.isOn)
                .accessibilityIdentifier("notice-names")
            if !shared.isEmpty {
                SectionTitle(text: "Alben mit Mitteilungen").padding(.top, 8)
                ForEach(shared) { album in
                    let isLocked = LockedAlbums.shared.isLocked(album.id)
                    toggle(Text(verbatim: album.title), isLocked ? "Gesperrte Alben melden sich nie" : nil, isOn: !isLocked && !notices.settings.muted.contains(album.id)) { notices.setMuted(album.id, !$0) }
                        .disabled(isLocked)
                    Line()
                }
            }
        }
        // The answer takes a moment, and what it adds would push the switches down.
        .opacity(status == nil ? 0 : 1)
        .disabled(status == nil)
        .accessibilityHidden(status == nil)
        .task(id: scenePhase) { if scenePhase == .active { status = await notices.status() } }
    }

    private func set(_ kind: NoticeKind, _ isOn: Bool) {
        isAsking = true
        Task {
            _ = await notices.set(kind, isOn)
            status = await notices.status()
            isAsking = false
        }
    }

    private func toggle(_ title: Text, _ detail: LocalizedStringKey?, isOn: Bool, set: @escaping @MainActor @Sendable (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: set)) {
            VStack(alignment: .leading, spacing: 2) {
                title.font(.brand(16, .medium))
                if let detail { Text(detail).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted) }
            }
        }
        .toggleStyle(InkToggleStyle())
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 50)
    }
}

private extension NoticeKind {
    var title: LocalizedStringKey {
        switch self {
        case .photos: "Neue Fotos in geteilten Alben"
        case .comments: "Neue Kommentare"
        case .guests: "Fotos von Gästen"
        case .trusted: "Vertrauensperson"
        case .backup: "Sicherung"
        }
    }

    var detail: LocalizedStringKey? {
        switch self {
        case .photos, .comments: nil
        case .guests: "Wenn etwas im Eingang wartet"
        case .trusted: "Wenn jemand in dein Konto möchte oder eine Wartezeit endet"
        case .backup: "Wenn sie 3 Tage lang nicht fertig wurde"
        }
    }
}
