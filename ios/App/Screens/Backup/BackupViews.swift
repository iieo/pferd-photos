import PhotoClient
import SwiftUI

/// What is true about the backup right now, in one sentence, and what helps.
struct BackupReport {
    enum Help { case openAgain, tryAgain, runNow, signIn, checkWords, turnOn, freeStorage }

    let icon: String
    let title: String
    let detail: String
    var progress: Double?
    var help: Help?

    static func make(_ account: Account, _ engine: BackupEngine) -> BackupReport {
        let left = engine.unsaved.count
        if account.phase == .ended {
            return .init(icon: "exclamationmark.circle", title: String(localized: "Abgemeldet"), detail: String(localized: "Der Server hat dieses Gerät abgemeldet. Bis du dich neu anmeldest, wird nichts gesichert."), help: .signIn)
        }
        if account.phase == .failed {
            let reason = account.openingProblem.map(ErrorText.text) ?? ""
            return .init(icon: "exclamationmark.circle", title: String(localized: "Dein Konto lässt sich nicht öffnen"), detail: String(localized: "Das liegt an diesem Gerät, nicht am Server. \(reason) Deine Fotos hier und die Sicherung auf dem Server sind nicht betroffen."), help: account.needsNewSignIn ? .signIn : .openAgain)
        }
        if !account.isRecoveryChecked {
            return .init(icon: "key", title: String(localized: "Recovery Key fehlt noch"), detail: String(localized: "Schreib die 24 Wörter auf, dann startet die Sicherung."), help: .checkWords)
        }
        let progress = engine.total > 0 ? Double(engine.saved) / Double(engine.total) : nil
        switch engine.status {
        case .off:
            return .init(icon: "pause.circle", title: String(localized: "Sicherung ist aus"), detail: String(localized: "Neue Fotos bleiben nur auf diesem Gerät."), help: .turnOn)
        case .checking:
            return .init(icon: "arrow.triangle.2.circlepath", title: String(localized: "Wird abgeglichen"), detail: String(localized: "Die App vergleicht deine Fotos mit der Sicherung."))
        case .running:
            let bytes = engine.openBytes > 0 ? Int64(clamping: engine.openBytes).formatted(.byteCount(style: .file)) : nil
            let detail = bytes.map { String(localized: "\(left) Fotos fehlen noch. Gerade werden \($0) gesendet.") } ?? String(localized: "\(left) Fotos fehlen noch.")
            return .init(icon: "arrow.up.circle", title: String(localized: "\(engine.saved) von \(engine.total) gesichert"), detail: detail, progress: progress)
        case .paused(let pause):
            let reason = switch pause {
            case .noConnection: String(localized: "Keine Verbindung zum Server. Es geht von selbst weiter.")
            case .onlyWifi: String(localized: "Wartet auf WLAN. Mobilfunk kannst du unter „Sicherung“ erlauben.")
            case .lowData: String(localized: "Der Datensparmodus ist an. Danach geht es weiter.")
            case .lowPower: String(localized: "Der Stromsparmodus ist an. Danach geht es weiter.")
            }
            return .init(icon: "pause.circle", title: left == 0 && engine.total > 0 ? String(localized: "Alles gesichert") : String(localized: "Pause, \(left) Fotos fehlen noch"), detail: reason, progress: left == 0 ? nil : progress, help: pause == .lowPower && left > 0 ? .runNow : nil)
        case .blocked(let obstacle):
            let reason = switch obstacle {
            case .storageFull: String(localized: "Dein Speicher auf dem Server ist voll. Leere den Papierkorb oder frage den Betreiber nach mehr Platz.")
            case .deviceFull: String(localized: "Auf diesem Gerät ist weniger als 1 GB frei. Zum Verschlüsseln braucht die App etwas Platz.")
            case .busy(let until?): String(localized: "Der Server braucht eine Pause. Weiter geht es von selbst um \(until.formatted(date: .omitted, time: .shortened)).")
            case .busy: String(localized: "Der Server braucht eine Pause. Es geht von selbst weiter.")
            case .server: String(localized: "Der Server nimmt gerade nichts an. Mit deinen Fotos ist alles in Ordnung, die App versucht es weiter.")
            }
            return .init(icon: "exclamationmark.circle", title: String(localized: "\(left) Fotos nicht gesichert"), detail: reason, progress: progress, help: obstacle.help(canFree: engine.saved > 0))
        case .done where left > 0 && engine.resumesAt != nil:
            return .init(icon: "clock", title: String(localized: "\(left) Fotos warten"), detail: String(localized: "Der Server hat sie noch nicht angenommen. Der nächste Versuch ist um \((engine.resumesAt ?? .now).formatted(date: .omitted, time: .shortened))."), progress: progress, help: .tryAgain)
        case .done where left > 0:
            let icloud = engine.failures.values.count { $0 == .notDownloaded }
            let detail = icloud > 0 ? String(localized: "\(icloud) Originale ließen sich nicht aus iCloud laden.") : String(localized: "Diese Dateien konnte die App nicht lesen oder der Server hat sie abgelehnt.")
            return .init(icon: "exclamationmark.circle", title: String(localized: "\(left) Fotos nicht gesichert"), detail: detail, progress: progress, help: .tryAgain)
        case .done:
            let when = account.lastSync.map { String(localized: "Letzter Abgleich: \($0.formatted(.relative(presentation: .named)))") } ?? String(localized: "Noch kein Abgleich mit dem Server.")
            if account.syncProblem != nil {
                return .init(icon: "exclamationmark.circle", title: String(localized: "Keine Verbindung zum Server"), detail: when, help: .tryAgain)
            }
            let skipped = engine.leftOut.count
            let detail = skipped > 0 ? when + "\n" + String(localized: "\(skipped) Fotos sind nur auf diesem Gerät, weil ihre Kopie gelöscht wurde.") : when
            return .init(icon: "checkmark.circle", title: engine.total == 0 ? String(localized: "Nichts zu sichern") : String(localized: "Alles gesichert"), detail: detail)
        }
    }
}

private extension BackupEngine.Obstacle {
    /// During a pause of the whole account another try would not reach the server.
    func help(canFree: Bool) -> BackupReport.Help? {
        switch self {
        case .busy: nil
        case .deviceFull: canFree ? .freeStorage : .tryAgain
        case .storageFull, .server: .tryAgain
        }
    }
}

struct BackupCard: View {
    let open: (MenuView.Page) -> Void
    @Environment(Account.self) private var account
    @Environment(BackupEngine.self) private var engine

    var body: some View {
        let report = BackupReport.make(account, engine)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: report.icon).font(.system(size: 18, weight: .medium)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(report.title).font(.brand(17, .semibold)).monospacedDigit().accessibilityIdentifier("backup-status")
                    Text(report.detail).font(.brand(15)).foregroundStyle(Theme.muted).monospacedDigit()
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("backup-card")
            if let progress = report.progress { ProgressView(value: progress).tint(Theme.ink).accessibilityLabel("Gesichert") }
            if let help = report.help { button(help) }
        }
        .padding(16)
        .background(Theme.pale, in: .rect(cornerRadius: 16))
    }

    private func button(_ help: BackupReport.Help) -> some View {
        let (title, action): (LocalizedStringKey, () -> Void) = switch help {
        case .openAgain: ("Erneut versuchen", account.start)
        case .tryAgain: ("Noch einmal versuchen", { engine.tryAgain(); account.syncSoon() })
        case .runNow: ("Trotzdem sichern", engine.runDespiteLowPower)
        case .signIn: ("Neu anmelden", { open(.setup) })
        case .checkWords: ("Wörter ansehen", { open(.resumeSetup) })
        case .turnOn: ("Einschalten", { open(.backup) })
        case .freeStorage: ("Speicherplatz freigeben", { open(.freeSpace) })
        }
        return Button(action: action) { Text(title).font(.brand(16, .semibold)).underline().frame(minHeight: 44).contentShape(.rect) }
            .buttonStyle(.plain)
            .padding(.leading, 30)
            .padding(.vertical, -6)
            .accessibilityIdentifier("backup-help")
    }
}

/// Calm warnings about the safety of the account, each with what to do now.
struct AccountNotices: View {
    let open: (MenuView.Page) -> Void
    @Environment(Account.self) private var account

    var body: some View {
        ForEach(account.tamperedAlbums, id: \.self) { id in
            let album = account.snapshot?.albums.first { $0.id == id }
            NoticeCard(title: String(localized: "Mit „\(album?.title ?? String(localized: "Album"))“ stimmt etwas nicht"), text: AlbumHoldCard.text(album?.hold ?? .olderState)) {
                if album?.hold == .olderState { RestoreAlbumButton(id: id) }
            }
        }
        if account.missing.files + account.missing.albums > 0 { MissingCard() }
        if !account.news.returned.isEmpty {
            NoticeCard(title: String(localized: "Gelöschtes ist wieder da"), text: String(localized: "Wieder da: \(Self.text(account.news.returned)). Du hattest das endgültig gelöscht, und der Server hat es trotzdem wieder. Das passiert, wenn er aus einer älteren Datensicherung aufgebaut wurde. Frage den Betreiber, wenn du davon nichts weißt. Andere sehen es nicht mehr. Willst du es nicht behalten, lösche es unter „Fotos“ oder „Alben“ noch einmal und leere den Papierkorb.")) {
                UnderlinedButton(title: "Verstanden") {
                    var news = account.news
                    news.returned = SyncNews.Count()
                    account.setNews(news)
                }
            }
        }
        if !account.news.lost.isEmpty {
            NoticeCard(title: String(localized: "Auf dem Server fehlt etwas"), text: String(localized: "Verloren: \(Self.text(account.news.lost)). Niemand hat das gelöscht. Was noch auf diesem Gerät liegt, wird neu gesichert. Frage den Betreiber, ob er den Rest zurückholen kann.")) {
                UnderlinedButton(title: "Verstanden") {
                    var news = account.news
                    news.lost = SyncNews.Count()
                    account.setNews(news)
                }
            }
        }
        if let request = account.accessRequest { AccessRequestCard(request: request) { open(.changeKey(.remove)) } }
        if account.leftOutCount > 0 {
            NoticeCard(title: String(localized: "Nicht alles wird geteilt"), text: String(localized: "Bei \(account.leftOutCount) Dateien ließ sich der Aufnahmeort nicht sicher entfernen. Sie sind nicht mehr in geteilten Alben und bleiben in deiner Sicherung.")) {
                UnderlinedButton(title: "Verstanden") { account.setLeftOut(0) }
            }
        }
        ForEach(account.notices, id: \.self) { notice in
            let (title, text) = Self.content(notice)
            NoticeCard(title: title, text: text) {
                UnderlinedButton(title: notice == .checkWords ? "Verglichen" : "Verstanden") { account.dismiss(notice) }
            }
        }
    }

    private static func text(_ count: SyncNews.Count) -> String {
        var parts: [String] = []
        if count.files > 0 { parts.append(String(localized: "\(count.files) Fotos")) }
        if count.albums > 0 { parts.append(String(localized: "\(count.albums) Alben")) }
        return parts.formatted(.list(type: .and))
    }

    private static func content(_ notice: AccountNotice) -> (String, String) {
        switch notice {
        case .newKeyIsValid: (String(localized: "Dein neuer Recovery Key gilt"), String(localized: "Die Verbindung war abgebrochen, aber der Server hat ihn übernommen. Die alten Wörter gelten nicht mehr."))
        case .oldKeyIsValid: (String(localized: "Dein alter Recovery Key gilt weiter"), String(localized: "Der neue wurde nicht gespeichert. Wirf den Zettel mit den neuen Wörtern weg und behalte den alten."))
        case .keyReplacedElsewhere: (String(localized: "Ein anderes Gerät hat den Recovery Key ersetzt"), String(localized: "Sieh dir unter „Konto“ die gültigen Wörter an und schreib sie auf. Warst du das nicht, ändere sofort dein Passwort."))
        case .checkWords: (String(localized: "Prüfe deinen Recovery Key"), String(localized: "Vor der Anmeldung hier wurde ein neuer erstellt, und es blieb offen, ob er gilt. Vergleiche deinen Zettel mit den Wörtern unter „Konto“, „Recovery Key ansehen“. Weichen sie ab, schreib die angezeigten auf."))
        case .historyMissing: (String(localized: "Der Server hat nicht alles geschickt"), String(localized: "Seit der Anmeldung fehlen Entscheidungen von früher, zum Beispiel verglichene Sicherheitscodes. Vergleiche sie neu, bevor du etwas teilst, und frage den Betreiber nach dem Grund."))
        }
    }
}

/// The server has lost a large part, or somebody has put an old state back.
private struct MissingCard: View {
    @Environment(Account.self) private var account
    @State private var asks = false

    var body: some View {
        let (files, albums) = account.missing
        NoticeCard(
            title: files > 0 ? String(localized: "Der Server liefert \(files) Fotos nicht mehr") : String(localized: "Der Server liefert \(albums) Alben nicht mehr"),
            text: String(localized: "Niemand hat sie gelöscht. Hier bleiben sie sichtbar. Gib auf keinem Gerät Speicherplatz frei und frage den Betreiber, ob er sie aus seiner Datensicherung zurückholen kann. Kommen sie zurück, verschwindet dieser Hinweis von selbst.")
        ) {
            UnderlinedButton(title: "Sie kommen nicht zurück") { asks = true }
        }
        .confirmationDialog("Den Verlust annehmen?", isPresented: $asks, titleVisibility: .visible) {
            Button("Nicht mehr anzeigen", role: .destructive) { actions.run { try await account.forgetMissing() } }
            Button("Abbrechen", role: .cancel) {}
        } message: { Text("Die fehlenden Fotos verschwinden aus der App. Was noch auf diesem Gerät liegt, wird neu gesichert.") }
        .photoActions(actions)
    }

    @State private var actions = PhotoActions()
}

/// A calm frame for something that needs attention.
struct NoticeCard<Actions: View>: View {
    let title: String
    let text: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 18, weight: .medium)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.brand(17, .semibold))
                Text(text).font(.brand(15)).foregroundStyle(Theme.muted)
                actions
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.ink, lineWidth: 1.5) }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("account-notice")
    }
}

struct UnderlinedButton: View {
    let title: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) { Text(title).font(.brand(16, .semibold)).underline().multilineTextAlignment(.leading).frame(minHeight: 44).contentShape(.rect) }.buttonStyle(.plain)
    }
}

/// Says in an album why it takes nothing new.
struct AlbumHoldCard: View {
    let album: Album

    var body: some View {
        if let hold = album.hold {
            NoticeCard(title: String(localized: "Neue Fotos warten"), text: Self.text(hold)) {
                if hold == .olderState { RestoreAlbumButton(id: album.id) }
            }
        }
    }

    static func text(_ hold: AlbumHold) -> String {
        switch hold {
        case .renewingKey: String(localized: "Das Album bekommt gerade einen neuen Schlüssel, weil jemand nicht mehr dabei ist oder erst bestätigt werden muss. Was du hinzufügst, kommt mit einem der nächsten Abgleiche hinein.")
        case .unexpectedMembers: String(localized: "Der Server nennt in diesem Album Personen, die du nicht hinzugefügt hast. Sie bekommen keinen neuen Schlüssel und sehen nichts Neues. Frage den Betreiber.")
        case .olderState: String(localized: "Der Server hat von diesem Album nur einen älteren Stand. Das passiert, wenn er aus einer Sicherung wiederhergestellt wurde. Hat der Betreiber das nicht getan, stimmt etwas nicht.")
        }
    }
}

private struct RestoreAlbumButton: View {
    let id: String
    @Environment(Account.self) private var account
    @State private var asks = false
    @State private var isWorking = false
    @State private var errorMessage: String?

    var body: some View {
        if let errorMessage { Text(errorMessage).font(.brand(15)).foregroundStyle(Theme.danger) }
        UnderlinedButton(title: isWorking ? "Bitte warten" : "Stand dieses Geräts wiederherstellen") { asks = true }
            .disabled(isWorking)
            .confirmationDialog("Stand dieses Geräts wiederherstellen?", isPresented: $asks, titleVisibility: .visible) {
                Button("Wiederherstellen") { restore() }
                Button("Abbrechen", role: .cancel) {}
            } message: {
                Text("Frage vorher den Betreiber, ob er den Server aus einer Sicherung wiederhergestellt hat. Dieses Gerät ersetzt dann alles, was der Server über das Album sagt, und lädt die bekannten Mitglieder wieder ein.")
            }
    }

    private func restore() {
        isWorking = true
        errorMessage = nil
        Task {
            defer { isWorking = false }
            do { try await account.restoreAlbum(id) } catch ClientError.Decrypt {
                errorMessage = String(localized: "Auch dieses Gerät hat den neueren Stand nicht. Versuche es auf einem anderen Gerät mit diesem Konto.")
            } catch { errorMessage = ErrorText.text(error) }
        }
    }
}

/// What is saved and how, used while setting up and later in the menu.
struct BackupOptions: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(BackupEngine.self) private var engine
    @Environment(PhotoLibrary.self) private var library

    private var here: [Album] { library.albums.filter { !$0.isBackup } }

    var body: some View {
        @Bindable var engine = engine
        VStack(alignment: .leading, spacing: 0) {
            if !here.isEmpty {
                Picker("Umfang", selection: Binding(get: { engine.settings.albums != nil }, set: { engine.settings.albums = $0 ? [] : nil })) {
                    Text("Alle Fotos").tag(false)
                    Text("Nur Alben").tag(true)
                }
                .pickerStyleForChoices()
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            if let chosen = engine.settings.albums {
                ForEach(here) { album in
                    Button {
                        if chosen.contains(album.id) { engine.settings.albums?.remove(album.id) } else { engine.settings.albums?.insert(album.id) }
                    } label: {
                        HStack(spacing: 12) {
                            Thumbnail(item: album.cover, pixels: 160).frame(width: 44, height: 44).clipShape(.rect(cornerRadius: 10))
                            Text(album.title).font(.brand(16, .medium))
                            Spacer(minLength: 0)
                            Image(systemName: chosen.contains(album.id) ? "checkmark.circle.fill" : "circle").font(.system(size: 20)).accessibilityHidden(true)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 5)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(chosen.contains(album.id) ? .isSelected : [])
                }
                if chosen.isEmpty { Text("Wähle mindestens ein Album.").font(.brand(15)).foregroundStyle(Theme.muted).padding(.horizontal, 16).padding(.vertical, 6) }
                Line().padding(.top, 6)
            }
            toggle("photo", "Fotos", $engine.settings.photos)
            Line()
            toggle("video", "Videos", $engine.settings.videos)
            Line()
            toggle("camera.viewfinder", "Bildschirmfotos", $engine.settings.screenshots)
            Line()
            toggle("antenna.radiowaves.left.and.right", "Auch über Mobilfunk", $engine.settings.usesCellular)
        }
    }

    private func toggle(_ icon: String, _ title: LocalizedStringKey, _ value: Binding<Bool>) -> some View {
        Toggle(isOn: value) {
            HStack(spacing: 14) {
                if !typeSize.isAccessibilitySize { Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(width: 24).accessibilityHidden(true) }
                Text(title).font(.brand(16, .medium))
            }
        }
        .toggleStyle(InkToggleStyle())
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(minHeight: 50)
    }
}

/// The switch of the system in the one color of the app, visible in light and dark.
struct InkToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch).tint(Theme.accent)
    }
}

struct BackupPage: View {
    @Environment(BackupEngine.self) private var engine

    var body: some View {
        @Bindable var engine = engine
        VStack(alignment: .leading, spacing: 0) {
            Toggle(isOn: $engine.settings.isOn) { Text("Neue Fotos sichern").font(.brand(17, .semibold)) }
                .toggleStyle(InkToggleStyle())
                .padding(16)
                .background(Theme.pale, in: .rect(cornerRadius: 16))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .accessibilityIdentifier("backup-on")
            BackupOptions()
            Hint("Was du hier abwählst, bleibt in der Sicherung, wenn es schon dort ist.").padding(16)
        }
    }
}

/// Removes photos from this device that are safely in the backup.
struct FreeSpacePage: View {
    enum Age: Int, CaseIterable { case month = 30, year = 365, all = 0 }

    @Environment(Account.self) private var account
    @Environment(BackupEngine.self) private var engine
    @State private var age = Age.month
    @State private var found: FreeSpace.Candidates?
    @State private var checked: Int?
    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Hint("Löscht Fotos von diesem Gerät, die vollständig in der Sicherung liegen. Hier siehst du sie weiter, geladen wird bei Bedarf.")
            Picker("Alter", selection: $age) {
                Text("Älter als 30 Tage").tag(Age.month)
                Text("Älter als 1 Jahr").tag(Age.year)
                Text("Alle").tag(Age.all)
            }
            .pickerStyleForChoices()
            if let found {
                if found.assets.isEmpty {
                    if result == nil { Text("Gerade gibt es nichts zu löschen.").font(.brand(17, .semibold)).accessibilityIdentifier("free-nothing") }
                } else {
                    Text("\(found.assets.count) Fotos, \(found.bytes.formatted(.byteCount(style: .file)))").font(.brand(17, .semibold)).accessibilityIdentifier("free-count")
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 4), spacing: 2) {
                        ForEach(found.assets.prefix(12), id: \.localIdentifier) { Thumbnail(item: .device($0), pixels: 240).aspectRatio(1, contentMode: .fit) }
                    }
                    .clipShape(.rect(cornerRadius: 12))
                    .accessibilityHidden(true)
                    Label("Nutzt du „iCloud-Fotos“, löscht Apple sie auch auf deinen anderen Apple-Geräten. Aus „Zuletzt gelöscht“ verschwinden sie nach 30 Tagen, erst dann wird der Platz frei.", systemImage: "info.circle")
                        .font(.brand(15)).foregroundStyle(Theme.muted)
                    if let checked { Text("Der Server wird gefragt: \(checked) von \(found.assets.count)").font(.brand(15)).monospacedDigit().foregroundStyle(Theme.muted) }
                    WorkButton(title: "Von diesem Gerät löschen", id: "free-delete") {
                        checked = 0
                        defer { checked = nil }
                        let count = try await FreeSpace.delete(found.assets, account) { checked = $0 }
                        if let count { result = String(localized: "\(count) Fotos gelöscht") }
                        await load()
                    }
                }
                if let result { Text(result).font(.brand(16, .semibold)).accessibilityIdentifier("free-result") }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .task(id: age) { await load() }
    }

    private func load() async {
        found = await FreeSpace.candidates(account, before: age == .all ? .distantFuture : Date.now - Double(age.rawValue) * 86400)
    }
}

struct LicensesPage: View {
    nonisolated struct Entry: Decodable, Sendable { let license: String; let packages: [String]; let text: String }

    @State private var entries: [Entry] = []

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                DisclosureGroup {
                    Text(verbatim: entry.text).font(.brand(13, relativeTo: .footnote)).foregroundStyle(Theme.muted).frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 12)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: entry.packages.joined(separator: ", ")).font(.brand(15, .medium)).multilineTextAlignment(.leading).lineLimit(3)
                        Text(verbatim: entry.license).font(.brand(13, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                    }
                    .padding(.vertical, 8)
                }
                .padding(.horizontal, 16)
                Line()
            }
        }
        .task { entries = await Self.load() }
    }

    @concurrent
    private nonisolated static func load() async -> [Entry] {
        let font = Bundle.main.url(forResource: "BricolageGrotesque-OFL", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        let packages = Bundle.main.url(forResource: "licenses", withExtension: "json").flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        return font.map { [Entry(license: "OFL-1.1", packages: ["Bricolage Grotesque"], text: $0)] + packages } ?? packages
    }
}
