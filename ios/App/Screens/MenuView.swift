import PhotoClient
import SwiftUI

struct MenuView: View {
    enum Page: Hashable { case trusted, trustedFind, trustedCode(String), trustedDays(String), trustedAccess(String), changeKey(TrustedContactChange), autoShare, backup, freeSpace, account, words, newKey, devices, password, passkeys, organization, deleteAccount, setup, resumeSetup, about, licenses, memories, photoImport, people, findPerson, safetyCode(String), lock, notices, faces }

    @Binding var columns: Int
    @Environment(PhotoLibrary.self) private var library
    @Environment(Account.self) private var account
    @Environment(\.openURL) private var openURL
    @State private var pages: [Page]

    /// A notification can lead right to one of the pages.
    init(columns: Binding<Int>, first: Page? = nil) {
        _columns = columns
        pages = first.map { [$0] } ?? []
    }

    var body: some View {
        switch pages.last {
        case .setup: SetupView { pages.removeLast() }
        case .resumeSetup: SetupView(resuming: true) { pages.removeLast() }
        default:
            PanelPage(title: title, page: pages, back: pages.isEmpty ? nil : { pages.removeLast() }) { content }
        }
    }

    private func open(_ page: Page) { pages.append(page) }

    private var title: LocalizedStringKey {
        switch pages.last {
        case .none, .setup, .resumeSetup: "Menü"
        case .backup: "Sicherung"
        case .freeSpace: "Speicherplatz freigeben"
        case .account: "Konto"
        case .words: "Recovery Key"
        case .newKey, .changeKey: "Neuer Recovery Key"
        case .devices: "Angemeldete Geräte"
        case .password: "Passwort ändern"
        case .passkeys: "Passkeys"
        case .organization: "Organisation"
        case .deleteAccount: "Konto löschen"
        case .about: "Über die App"
        case .licenses: "Lizenzen"
        case .memories: "Rückblicke"
        case .photoImport: "Importieren"
        case .people: "Kontakte"
        case .trusted, .trustedDays, .trustedAccess: "Vertrauensperson"
        case .findPerson, .trustedFind: "Person suchen"
        case .safetyCode, .trustedCode: "Sicherheitscode"
        case .autoShare: "Automatisch teilen"
        case .lock: "Sperre"
        case .notices: "Mitteilungen"
        case .faces: "Gesichter"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch pages.last {
        case .none, .setup, .resumeSetup: menu
        case .backup: BackupPage()
        case .freeSpace: FreeSpacePage()
        case .account: AccountPage(open: open)
        case .words: RecoveryWordsAgain()
        case .newKey: NewRecoveryKeyPage()
        case .devices: DevicesPage()
        case .password: PasswordPage { pages.removeLast() }
        case .passkeys: PasskeysPage()
        case .organization: OrganizationPage()
        case .deleteAccount: DeleteAccountPage { pages = [] }
        case .about: AboutView { open(.licenses) }
        case .licenses: LicensesPage()
        case .memories: MemoryPage()
        case .photoImport: ImportPage()
        case .people: PeoplePage(open: open)
        case .trusted: TrustedPage(open: open)
        case .trustedFind: FindPersonPage { pages.removeLast(); open(.trustedCode($0)) }
        case .trustedCode(let id): TrustedCodePage(person: id) { pages.removeLast(); open(.trustedDays(id)) }
        case .trustedDays(let id): TrustedDaysPage(person: id) { pages.removeLast(); open(.changeKey(.replace(accountId: id, waitDays: $0))) } done: { pages.removeLast() }
        case .trustedAccess(let id): TrustedAccessPage(id: id) { pages.removeLast() }
        case .changeKey(let change): NewRecoveryKeyPage(change: change)
        case .autoShare: AutoShareList()
        case .lock: LockPage()
        case .notices: NoticesPage()
        case .faces: FaceSettingsPage { open(.setup) }
        case .findPerson: FindPersonPage { pages[pages.count - 1] = .safetyCode($0) }
        case .safetyCode(let id): VStack(alignment: .leading, spacing: 8) {
            NameRow(id: id)
            SafetyCodeView(personID: id)
        }
        }
    }

    private var menu: some View {
        VStack(spacing: 0) {
            Group {
                if account.isSignedIn { BackupCard(open: open) } else { setupCard }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            if account.isSignedIn {
                AccountNotices(open: open)
                if account.isRecoveryChecked, account.isUsable {
                    row("arrow.up.circle", "Sicherung", .backup)
                    Line()
                    row("iphone", "Speicherplatz freigeben", .freeSpace)
                    Line()
                }
                if account.isUsable {
                    row("person.2", "Kontakte", .people)
                    Line()
                    if !AutoSharing.shared.rules.isEmpty {
                        row("rectangle.stack.badge.play", "Automatisch teilen", .autoShare)
                        Line()
                    }
                }
                row("person.crop.circle", "Konto", .account)
            }
            SectionTitle(text: "Ansicht").padding(.vertical, -5)
            Stepper(value: Binding(get: { levels.count - 1 - index }, set: { columns = levels[levels.count - 1 - $0] }), in: 0...levels.count - 1) {
                HStack(spacing: 14) {
                    Image(systemName: "square.grid.3x3").font(.system(size: 18, weight: .medium)).frame(width: 24).accessibilityHidden(true)
                    VStack(alignment: .leading) {
                        Text("Bildgröße").font(.brand(16, .medium))
                        Text("Oder mit zwei Fingern zoomen").font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                    }
                }
            }
            .accessibilityValue("Stufe \(levels.count - index) von \(levels.count)")
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Line()
            IndexToggle()
            Line()
            if FaceComparer.isAvailable {
                row("person.crop.square", "Gesichter", .faces)
                Line()
            }
            row("clock.arrow.circlepath", "Rückblicke", .memories)
            Line()
            row("lock", "Sperre", .lock)
            if account.isUsable {
                Line()
                row("bell", "Mitteilungen", .notices)
            }
            SectionTitle(text: "App").padding(.vertical, -5)
            Button { open(.photoImport) } label: { RowLabel(icon: "square.and.arrow.down", title: "Importieren", value: ImportRun.shared.isBusy ? String(localized: "Läuft") : ImportRun.shared.canResume ? String(localized: "Angehalten") : "") }
                .accessibilityIdentifier("menu-import")
            Line()
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            } label: {
                RowLabel(icon: "photo.badge.checkmark", title: "Zugriff auf Fotos", value: library.access == .full ? String(localized: "Alle") : String(localized: "Auswahl"))
            }
            Line()
            row("info.circle", "Über die App", .about)
        }
        .environment(\.rowHeight, 46)
        .buttonStyle(.plain)
    }

    private func row(_ icon: String, _ title: LocalizedStringKey, _ page: Page) -> some View {
        Button { open(page) } label: { RowLabel(icon: icon, title: title) }.accessibilityIdentifier("menu-\(page)")
    }

    private let levels = GridZoom.levels
    private var index: Int { levels.firstIndex(of: columns) ?? 0 }

    private var setupCard: some View {
        Button { open(.setup) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: "arrow.up.circle").font(.system(size: 18, weight: .medium)).frame(width: 24).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Sicherung einrichten").font(.brand(17, .semibold))
                    Text("Bisher liegen deine Fotos nur in der Mediathek. Sichere sie verschlüsselt auf deinem Server.")
                        .font(.brand(15)).foregroundStyle(Theme.muted).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted).accessibilityHidden(true)
            }
            .padding(16)
            .background(Theme.pale, in: .rect(cornerRadius: 16))
            .contentShape(.rect)
        }
        .accessibilityIdentifier("setup-backup")
    }
}

private struct AboutView: View {
    let openLicenses: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(Brand.name).font(.brand(19, .semibold, relativeTo: .title3)).accessibilityAddTraits(.isHeader)
            Text("Version \(Bundle.main.appVersion)").foregroundStyle(Theme.muted)
            Text("Freie Software unter der AGPL-3.0.")
            if let source = Brand.source { link("Quellcode ansehen", source) }
            if let imprint = Brand.imprint { link("Impressum", imprint) }
            if let privacy = Brand.privacy { link("Datenschutz", privacy) }
            Button(action: openLicenses) { RowLabel(icon: "doc.text", title: "Lizenzen der Bausteine").padding(.horizontal, -16) }
                .buttonStyle(.plain)
                .accessibilityIdentifier("licenses")
            Text("Woher Daten kommen").font(.brand(17, .semibold)).accessibilityAddTraits(.isHeader).padding(.top, 12)
            Text("Die Karte lädt Ausschnitte von Apple. Apple sieht dabei, welche Gegend du ansiehst, aber nicht deine Fotos. Ortsnamen für die Suche sind Teil der App und stammen von Natural Earth. Motive und Text erkennt dieses Gerät selbst.").foregroundStyle(Theme.muted)
        }
        .font(.brand(16))
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func link(_ title: LocalizedStringKey, _ url: URL) -> some View {
        Link(destination: url) { Text(title).font(.brand(16, .semibold)).underline().frame(minHeight: 44).contentShape(.rect) }
    }
}
