import Photos
import SwiftUI

extension BackupSettings {
    /// For the end of a row.
    @MainActor var scope: String {
        if savesNothing { return String(localized: "Nichts") }
        if let albums { return String(localized: "\(albums.count) Alben") }
        return savesEveryKind ? String(localized: "Alle Fotos") : String(localized: "Teilweise")
    }
}

/// What is saved: everything or some albums, and which kinds.
struct BackupScopePage: View {
    @Environment(BackupEngine.self) private var engine
    @Environment(PhotoLibrary.self) private var library

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            ScopeChoice()
            if let sharingNote { GroupNote(sharingNote).padding(.horizontal, 16) }
            ScopeKinds()
            if engine.settings.albums != nil { ScopeAlbums() }
        }
        .padding(.top, 8)
        .padding(.bottom, 16)
    }

    /// A rule that waits for photos which are never saved would do nothing without saying so.
    private var sharingNote: LocalizedStringKey? {
        guard let chosen = engine.settings.albums, !AutoSharing.shared.rules.isEmpty else { return nil }
        let folders = AutoSharing.shared.rules.reduce(into: Set<String>()) { if case .folders(let ids) = $1.choice { $0.formUnion(ids) } }
        let left = library.albums.filter { folders.contains($0.id) && !chosen.contains($0.id) }.map(\.title)
        if !left.isEmpty { return "Automatisch geteilt werden nur gesicherte Fotos. Dafür fehlen in deiner Auswahl: \(left.formatted(.list(type: .and)))" }
        return "Automatisch geteilt werden nur gesicherte Fotos, also nur welche aus diesen Alben."
    }
}

/// The same questions while setting up. The albums have a page of their own there, so that the way on stays in sight.
struct ScopeSetup: View {
    let chooseAlbums: () -> Void
    @Environment(BackupEngine.self) private var engine

    var body: some View {
        @Bindable var engine = engine
        VStack(alignment: .leading, spacing: 20) {
            ScopeChoice(chosen: chooseAlbums)
            if engine.settings.albums != nil {
                RowGroup {
                    Button(action: chooseAlbums) { RowLabel(icon: "checklist", title: "Alben auswählen", value: engine.settings.albums?.count.formatted() ?? "") }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("scope-choose")
                }
            }
            ScopeKinds()
            RowGroup { ToggleRow(icon: "antenna.radiowaves.left.and.right", title: "Auch über Mobilfunk", isOn: $engine.settings.usesCellular) }
        }
    }
}

private struct ScopeChoice: View {
    /// After changing to albums.
    var chosen: () -> Void = {}
    @Environment(BackupEngine.self) private var engine
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let onlyAlbums = engine.settings.albums != nil
        VStack(alignment: .leading, spacing: 8) {
            RowGroup {
                row("photo.on.rectangle", "Alle Fotos", isOn: !onlyAlbums) { engine.settings.saveAlbumsOnly(false) }.accessibilityIdentifier("scope-all")
                row("rectangle.stack", "Ausgewählte Alben", isOn: onlyAlbums) {
                    engine.settings.saveAlbumsOnly(true)
                    chosen()
                }
                .accessibilityIdentifier("scope-albums")
            }
            GroupNote(onlyAlbums
                ? "Neue Fotos in diesen Alben werden von selbst gesichert. Fotos, die in keinem davon liegen, bleiben nur auf diesem Gerät."
                : "Auch Fotos ohne Album und alle, die noch dazukommen.")
                .padding(.horizontal, 16)
            GroupNote("Was schon gesichert ist, bleibt gesichert. Etwas abzuwählen löscht nichts.").padding(.horizontal, 16)
        }
    }

    private func row(_ icon: String, _ title: LocalizedStringKey, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                if !typeSize.isAccessibilitySize { Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(width: 24).accessibilityHidden(true) }
                Text(title).font(.brand(16, .medium)).multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                CheckMark(isOn: isOn)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minHeight: 50)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct CheckMark: View {
    let isOn: Bool
    var body: some View { Image(systemName: isOn ? "checkmark.circle.fill" : "circle").font(.system(size: 21)).foregroundStyle(isOn ? Theme.ink : Theme.muted).accessibilityHidden(true) }
}

private struct ScopeKinds: View {
    @Environment(BackupEngine.self) private var engine

    var body: some View {
        @Bindable var engine = engine
        let hasNone = !(engine.settings.photos || engine.settings.videos || engine.settings.screenshots)
        RowGroup(title: "Davon", note: hasNone ? "Alles ist ausgeschaltet. So wird nichts gesichert." : nil) {
            ToggleRow(icon: "photo", title: "Fotos", isOn: $engine.settings.photos).accessibilityIdentifier("scope-photos")
            ToggleRow(icon: "video", title: "Videos", isOn: $engine.settings.videos).accessibilityIdentifier("scope-videos")
            ToggleRow(icon: "camera.viewfinder", title: "Bildschirmfotos", isOn: $engine.settings.screenshots).accessibilityIdentifier("scope-screenshots")
        }
    }
}

/// The albums of this device with a check mark. iOS has no folders, other apps put their photos into albums as well.
struct ScopeAlbums: View {
    @Environment(BackupEngine.self) private var engine
    @Environment(PhotoLibrary.self) private var library
    @Environment(\.openURL) private var openURL
    @State private var facts: Facts?
    @State private var text = ""

    /// What the list of the library does not say.
    private nonisolated struct Facts: Sendable {
        var known: Set<String> = []
        /// Shared through iCloud. They do not belong to the library, so the backup never takes anything from them.
        var foreign: Set<String> = []
        var favorites = 0
        var cover: PhotoItem?

        @concurrent
        static func load(locked: Set<String>) async -> Facts {
            var facts = Facts()
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { album, _, _ in
                if album.assetCollectionSubtype == .albumCloudShared { facts.foreign.insert(album.localIdentifier) } else { facts.known.insert(album.localIdentifier) }
            }
            if BackupSettings.collection(BackupSettings.favorites) != nil { facts.known.insert(BackupSettings.favorites) }
            PhotoSource.favorites.fetch().enumerateObjects { asset, _, _ in
                guard !locked.contains(asset.localIdentifier) else { return }
                facts.favorites += 1
                if facts.cover == nil { facts.cover = .device(asset) }
            }
            return facts
        }
    }

    private struct Row: Identifiable {
        let id: String
        let title: String
        let count: Int
        var cover: PhotoItem?
        var isLocked = false
    }

    private static let searchFrom = 10

    private var chosen: Set<String> { engine.settings.albums ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if library.access == .limited {
                NoticeCard(title: String(localized: "Alben sind gerade nicht zu sehen"), text: String(localized: "Du hast der App nur einzelne Fotos freigegeben. Alben zeigt iOS ihr erst, wenn sie auf alle Fotos zugreifen darf.")) {
                    UnderlinedButton(title: "Einstellungen öffnen") { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
                }
            } else if let facts {
                list(facts)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 200)
            }
        }
        .task(id: library.revision) {
            await LockedAlbums.shared.ready()
            facts = await Facts.load(locked: LockedAlbums.shared.photos)
        }
    }

    @ViewBuilder
    private func list(_ facts: Facts) -> some View {
        let all = rows(facts)
        let shown = all.filter { text.isEmpty || $0.title.localizedStandardContains(text) }
        let gone = chosen.subtracting(facts.known)
        let isComplete = !shown.isEmpty && shown.allSatisfy { chosen.contains($0.id) }
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(chosen.isEmpty ? "Kein Album ausgewählt, es wird nichts gesichert" : "\(chosen.count) ausgewählt")
                .font(.brand(15, .semibold)).foregroundStyle(chosen.isEmpty ? Theme.danger : Theme.muted)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("scope-count")
            Spacer(minLength: 0)
            Button { choose(shown.map(\.id), !isComplete) } label: {
                Text(isComplete ? "Keine auswählen" : "Alle auswählen").font(.brand(15, .semibold)).underline().multilineTextAlignment(.trailing).frame(minHeight: 44).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(shown.isEmpty)
            .accessibilityIdentifier("scope-every")
        }
        .padding(.horizontal, 32)
        if all.count > Self.searchFrom { SearchField(text: $text, prompt: "Alben durchsuchen", label: "Alben durchsuchen").padding(.horizontal, 16).padding(.bottom, 4) }
        if shown.isEmpty {
            Hint("Nichts gefunden").padding(.horizontal, 32).padding(.vertical, 12)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(shown) { row in
                    button(row)
                    if row.id != shown.last?.id { Line().padding(.horizontal, 16) }
                }
            }
            .background(Theme.pale, in: .rect(cornerRadius: 16))
            .padding(.horizontal, 16)
        }
        if !gone.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("\(gone.count) ausgewählte Alben gibt es auf diesem Gerät nicht mehr.").font(.brand(15)).foregroundStyle(Theme.muted)
                UnderlinedButton(title: "Aus der Auswahl nehmen") { engine.settings.albums?.subtract(gone) }.accessibilityIdentifier("scope-forget")
            }
            .padding(.horizontal, 32)
        }
        GroupNote("Auch Alben anderer Apps stehen hier, zum Beispiel von WhatsApp oder Instagram. Legst du später ein neues Album an, wähle es hier dazu.").padding(.horizontal, 16)
        if !facts.foreign.isEmpty { GroupNote("Geteilte Alben aus iCloud fehlen, denn ihre Fotos gehören nicht zu deiner Mediathek.").padding(.horizontal, 16) }
    }

    private func rows(_ facts: Facts) -> [Row] {
        [Row(id: BackupSettings.favorites, title: String(localized: "Favoriten"), count: facts.favorites, cover: facts.cover)]
            + library.albums.filter { !$0.isBackup && !facts.foreign.contains($0.id) }.map { Row(id: $0.id, title: $0.title, count: $0.count, cover: $0.cover, isLocked: $0.isLocked) }
    }

    private func choose(_ ids: [String], _ isOn: Bool) {
        if isOn { engine.settings.albums?.formUnion(ids) } else { engine.settings.albums?.subtract(ids) }
    }

    private func button(_ row: Row) -> some View {
        let isOn = chosen.contains(row.id)
        return Button { choose([row.id], !isOn) } label: {
            HStack(spacing: 12) {
                Group {
                    if row.isLocked { Theme.line.overlay { Image(systemName: "lock").font(.system(size: 17, weight: .medium)).foregroundStyle(Theme.muted) } } else { Thumbnail(item: row.cover, pixels: 160) }
                }
                .frame(width: 44, height: 44)
                .clipShape(.rect(cornerRadius: 10))
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: row.title).font(.brand(16, .medium)).multilineTextAlignment(.leading).lineLimit(3)
                    Text(row.isLocked ? String(localized: "Gesperrt") : String(localized: "\(row.count) Fotos")).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 8)
                CheckMark(isOn: isOn)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("scope-album-\(row.title)")
    }
}
