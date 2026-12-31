import SwiftUI

/// New photos go into an album by themselves. Off until somebody has chosen which ones.
struct AutoSharePage: View {
    let album: Album
    let done: () -> Void
    @Environment(PhotoLibrary.self) private var library
    @Environment(BackupEngine.self) private var engine
    @State private var usesDays = false
    @State private var folders: Set<String> = []
    @State private var from = Date.now
    @State private var to = Date.now + 7 * 86400
    @State private var withExisting = false
    @State private var existing = 0

    private var deviceAlbums: [Album] { library.albums.filter { !$0.isBackup && !$0.isLocked } }
    private var choice: AutoSharing.Choice { usesDays ? .days(from: from, to: to) : .folders(folders) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let rule = AutoSharing.shared.rule(for: album.id) { on(rule) } else { setup }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    @ViewBuilder
    private func on(_ rule: AutoSharing.Rule) -> some View {
        Label("Neue Fotos kommen von selbst in „\(album.title)“", systemImage: "checkmark.circle").font(.brand(17, .semibold)).accessibilityIdentifier("auto-on")
        Text(rule.choice.summary(library.albums)).font(.brand(16))
        if !engine.settings.isOn { Hint("Die Sicherung ist aus. Solange kommt nichts Neues dazu.") }
        Hint("Was schon im Album ist, bleibt nach dem Ausschalten dort.")
        WorkButton(title: "Ausschalten", id: "auto-off") {
            try AutoSharing.shared.turnOff(album.id)
            done()
        }
    }

    @ViewBuilder
    private var setup: some View {
        Hint("Neue Fotos aus deiner Auswahl kommen nach dem Sichern von selbst in dieses Album. Alle, die es öffnen können, sehen sie dann. Der Aufnahmeort wird nie mitgeschickt.")
        if !engine.settings.isOn { Hint("Dafür muss die Sicherung an sein. Schalte sie im Menü ein.") }
        Picker("Welche Fotos?", selection: $usesDays) {
            Text("Aus Ordnern").tag(false)
            Text("Aus einem Zeitraum").tag(true)
        }
        .pickerStyleForChoices()
        if usesDays {
            DatePicker("Von", selection: $from, displayedComponents: .date).font(.brand(16, .medium))
            DatePicker("Bis", selection: $to, in: from..., displayedComponents: .date).font(.brand(16, .medium))
        } else if deviceAlbums.isEmpty {
            Hint("Auf diesem Gerät gibt es noch keine Alben. Lege eines an oder nimm einen Zeitraum.")
        } else {
            VStack(spacing: 0) {
                ForEach(deviceAlbums) { folder in
                    let isChosen = folders.contains(folder.id)
                    Button { if isChosen { folders.remove(folder.id) } else { folders.insert(folder.id) } } label: {
                        HStack(spacing: 14) {
                            Image(systemName: isChosen ? "checkmark.circle.fill" : "circle").font(.system(size: 22)).accessibilityHidden(true)
                            Text(folder.title).font(.brand(16, .medium)).multilineTextAlignment(.leading)
                            Spacer(minLength: 8)
                            Text(folder.count.formatted()).font(.brand(15)).foregroundStyle(Theme.muted)
                        }
                        .frame(minHeight: 48)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isChosen ? .isSelected : [])
                    .accessibilityIdentifier("folder-\(folder.title)")
                    Line()
                }
            }
        }
        if existing > 0 {
            Toggle(isOn: $withExisting) { Text("Auch die \(existing) vorhandenen Fotos teilen").font(.brand(16, .medium)) }.toggleStyle(InkToggleStyle()).accessibilityIdentifier("auto-existing")
        }
        WorkButton(title: "Einschalten", isEnabled: engine.settings.isOn && (usesDays || !folders.isEmpty), id: "auto-start") {
            try await AutoSharing.shared.turnOn(choice, for: album.id, withExisting: withExisting && existing > 0)
        }
        .task(id: choice) {
            withExisting = false
            await LockedAlbums.shared.ready()
            existing = await AutoSharing.photos(choice).subtracting(LockedAlbums.shared.photos).count
        }
        .onChange(of: from) { if to < from { to = from } }
    }
}

extension AutoSharing.Choice {
    func summary(_ albums: [Album]) -> String {
        switch self {
        case .folders(let ids):
            let names = albums.filter { ids.contains($0.id) }.map(\.title)
            return names.isEmpty ? String(localized: "Die gewählten Ordner gibt es nicht mehr.") : String(localized: "Aus: \(names.formatted(.list(type: .and)))")
        case .days(let from, let to): return String(localized: "Aufgenommen vom \(from.formatted(date: .long, time: .omitted)) bis \(to.formatted(date: .long, time: .omitted))")
        }
    }
}

/// All albums that get photos by themselves, to be found without opening each of them.
struct AutoShareList: View {
    @Environment(PhotoLibrary.self) private var library
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let errorMessage { FormError(text: errorMessage).padding(16) }
            if AutoSharing.shared.rules.isEmpty { Hint("Kein Album bekommt Fotos von selbst.").padding(16) }
            ForEach(AutoSharing.shared.rules, id: \.album) { rule in
                let title = library.albums.first { $0.id == rule.album }?.title ?? String(localized: "Album")
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title).font(.brand(16, .medium))
                        Text(rule.choice.summary(library.albums)).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                    }
                    Spacer(minLength: 0)
                    Button { do { try AutoSharing.shared.turnOff(rule.album) } catch { errorMessage = ErrorText.text(error) } } label: { Text("Ausschalten").font(.brand(15, .semibold)).frame(minWidth: 44, minHeight: 44).contentShape(.rect) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Automatisches Teilen in „\(title)“ ausschalten")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                Line()
            }
        }
    }
}
