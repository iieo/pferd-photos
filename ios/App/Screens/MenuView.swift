import PhotoClient
import SwiftUI

struct MenuView: View {
    enum Page: Hashable { case trusted, trustedFind, trustedCode(String), trustedDays(String), trustedAccess(String), changeKey(TrustedContactChange), autoShare, backup, scope, freeSpace, account, words, newKey, devices, password, passkeys, organization, deleteAccount, setup, resumeSetup, about, licenses, memories, photoImport, people, findPerson, safetyCode(String), lock, notices, faces, contents }

    @Binding var columns: Int
    @Environment(PhotoLibrary.self) private var library
    @Environment(Account.self) private var account
    @Environment(PhotoIndex.self) private var index
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Until then the row says nothing rather than something wrong.
    @State private var facesAreKnown = false
    @State private var noticesAreDenied: Bool?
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
        case .scope: "Was gesichert wird"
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
        case .contents: "Inhalte erkennen"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch pages.last {
        case .none, .setup, .resumeSetup: menu
        case .backup: BackupPage(open: open)
        case .scope: BackupScopePage()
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
        case .contents: ContentsPage()
        case .findPerson: FindPersonPage { pages[pages.count - 1] = .safetyCode($0) }
        case .safetyCode(let id): VStack(alignment: .leading, spacing: 8) {
            NameRow(id: id)
            SafetyCodeView(personID: id)
        }
        }
    }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 20) {
            if account.isSignedIn {
                RowGroup { accountRow }
                backupGroup
                AccountNotices(open: open)
            } else {
                setupCard.padding(.horizontal, 16)
            }
            if account.isUsable {
                RowGroup(title: "Teilen") {
                    row("person.2", "Kontakte", .people)
                    if !AutoSharing.shared.rules.isEmpty { row("rectangle.stack.badge.play", "Automatisch teilen", .autoShare, String(localized: "\(AutoSharing.shared.rules.count) Alben")) }
                }
            }
            RowGroup(title: "Ansicht und Suche") {
                sizeRow
                row("clock.arrow.circlepath", "Rückblicke", .memories)
                row("text.viewfinder", "Inhalte erkennen", .contents, Self.state(index.isOn))
                if FaceComparer.isAvailable { row("person.crop.square", "Gesichter", .faces, facesAreKnown ? Self.state(FaceIndex.shared.isOn) : "") }
            }
            RowGroup(title: "Schutz") {
                row("lock", "Sperre", .lock, lockState)
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                } label: { RowLabel(icon: "photo.badge.checkmark", title: "Zugriff auf Fotos", value: access) }
                    .accessibilityHint("Öffnet die Einstellungen")
                    .accessibilityIdentifier("menu-access")
            }
            RowGroup(title: "App") {
                if account.isUsable { row("bell", "Mitteilungen", .notices, noticesAreDenied.map { Self.state(!$0 && Notices.shared.isOn) } ?? "") }
                Button { open(.photoImport) } label: { RowLabel(icon: "square.and.arrow.down", title: "Importieren", value: ImportRun.shared.isBusy ? String(localized: "Läuft") : ImportRun.shared.canResume ? String(localized: "Angehalten") : "") }
                    .accessibilityIdentifier("menu-import")
                row("info.circle", "Über die App", .about)
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 16)
        .buttonStyle(.plain)
        .task {
            if FaceIndex.isReady { await FaceIndex.shared.check() }
            facesAreKnown = true
        }
        .task(id: scenePhase) { if scenePhase == .active { noticesAreDenied = await Notices.shared.status() == .denied } }
    }

    private var accountRow: some View {
        Button { open(.account) } label: {
            HStack(spacing: 14) {
                if !typeSize.isAccessibilitySize { Image(systemName: "person.crop.circle").font(.system(size: 26, weight: .regular)).frame(width: 30).accessibilityHidden(true) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: account.email).font(.brand(17, .semibold)).lineLimit(typeSize.isAccessibilitySize ? 3 : 1).truncationMode(.middle)
                    Text(verbatim: URL(string: account.serverURL)?.host() ?? account.serverURL).font(.brand(15)).foregroundStyle(Theme.muted).lineLimit(typeSize.isAccessibilitySize ? 3 : 1).truncationMode(.middle)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted).accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(.rect)
        }
        .accessibilityLabel("Konto \(account.email)")
        .accessibilityIdentifier("menu-account")
    }

    /// The state of the backup, and below it everything that changes it.
    private var backupGroup: some View {
        RowGroup {
            BackupCard(open: open)
            if account.isRecoveryChecked, account.isUsable {
                row("arrow.up.circle", "Sicherung", .backup, Self.state(account.engine.settings.isOn))
                row("photo.on.rectangle", "Was gesichert wird", .scope, account.engine.settings.scope)
                row("iphone", "Speicherplatz freigeben", .freeSpace)
            }
        }
    }

    private var sizeRow: some View {
        Stepper(value: Binding(get: { levels.count - 1 - position }, set: { columns = levels[levels.count - 1 - $0] }), in: 0...levels.count - 1) {
            HStack(spacing: 14) {
                if !typeSize.isAccessibilitySize { Image(systemName: "square.grid.3x3").font(.system(size: 18, weight: .medium)).frame(width: 24).accessibilityHidden(true) }
                Text("Bildgröße").font(.brand(16, .medium))
            }
        }
        .accessibilityValue("Stufe \(levels.count - position) von \(levels.count)")
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 50)
    }

    private func row(_ icon: String, _ title: LocalizedStringKey, _ page: Page, _ value: String = "") -> some View {
        Button { open(page) } label: { RowLabel(icon: icon, title: title, value: value) }.accessibilityIdentifier("menu-\(page)")
    }

    private static func state(_ isOn: Bool) -> String { isOn ? String(localized: "An") : String(localized: "Aus") }

    private var lockState: String {
        let locked = LockedAlbums.shared.entries.count
        return AppLock.shared.isOn || locked == 0 ? Self.state(AppLock.shared.isOn) : String(localized: "\(locked) Alben")
    }

    private var access: String {
        switch library.access {
        case .full: String(localized: "Alle")
        case .limited: String(localized: "Auswahl")
        case .denied, .unknown: String(localized: "Aus")
        }
    }

    private let levels = GridZoom.levels
    private var position: Int { levels.firstIndex(of: columns) ?? 0 }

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

private struct ContentsPage: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RowGroup(note: "Die App merkt sich Motive, Orte und Text in deinen Bildern. So findest du sie über die Suche, und ähnliche Bilder werden zu Stapeln.") { IndexToggle() }
            IndexProgress().padding(.horizontal, 16)
        }
        .padding(.top, 8)
    }
}

private struct AboutView: View {
    let openLicenses: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            RowGroup {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Brand.name).font(.brand(19, .semibold, relativeTo: .title3)).accessibilityAddTraits(.isHeader)
                    Text("Version \(Bundle.main.appVersion)").foregroundStyle(Theme.muted)
                    Text("Freie Software unter der AGPL-3.0.").foregroundStyle(Theme.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            RowGroup {
                if let source = Brand.source { link("curlybraces", "Quellcode ansehen", source) }
                if let imprint = Brand.imprint { link("building.2", "Impressum", imprint) }
                if let privacy = Brand.privacy { link("hand.raised", "Datenschutz", privacy) }
                Button(action: openLicenses) { RowLabel(icon: "doc.text", title: "Lizenzen der Bausteine") }.accessibilityIdentifier("licenses")
            }
            RowGroup(title: "Woher Daten kommen") {
                Text("Die Karte lädt Ausschnitte von Apple. Apple sieht dabei, welche Gegend du ansiehst, aber nicht deine Fotos. Ortsnamen für die Suche sind Teil der App und stammen von Natural Earth. Motive und Text erkennt dieses Gerät selbst.")
                    .foregroundStyle(Theme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        }
        .font(.brand(16))
        .buttonStyle(.plain)
        .padding(.top, 8)
        .padding(.bottom, 16)
    }

    private func link(_ icon: String, _ title: LocalizedStringKey, _ url: URL) -> some View { Link(destination: url) { RowLabel(icon: icon, title: title) }.foregroundStyle(Theme.ink) }
}
