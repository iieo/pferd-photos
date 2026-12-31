import Photos
import SwiftUI

struct AlbumPicker: View {
    let items: [PhotoItem]
    let onAdded: (String, Account.AddResult, Receipts.Undo?) -> Void
    @Environment(PhotoLibrary.self) private var library
    @Environment(Account.self) private var account
    @State private var createsInBackup = false
    @Environment(PanelControl.self) private var panel
    @State private var isCreating = false
    @State private var newName = ""
    @State private var search = ""
    @State private var full: Set<String> = []
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var albums: [Album] { library.albums.filter { $0.canAdd && ($0.isBackup || allHere) } }
    private var allHere: Bool { items.allSatisfy { $0.asset != nil } }
    private var hasOnlyLocalAlbums: Bool { !allHere && library.albums.contains { $0.canAdd && !$0.isBackup } }
    private var showsForm: Bool { isCreating || albums.isEmpty }
    private var needsSearch: Bool { albums.count > 8 }

    private var found: [Album] {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || !needsSearch ? albums : albums.filter { $0.title.localizedStandardContains(text) }
    }

    var body: some View {
        PanelPage(title: showsForm ? "Neues Album" : "Zum Album hinzufügen", page: showsForm, back: isCreating && !albums.isEmpty ? { isCreating = false } : nil) {
            VStack(alignment: .leading, spacing: 16) {
                preview
                if showsForm { form } else { choice }
            }
        }
        .task(id: library.revision) { full = await Self.albumsContainingAll(items.compactMap(\.asset), among: albums) }
    }

    private var preview: some View {
        HStack(spacing: 12) {
            HStack(spacing: -18) {
                ForEach(Array(items.prefix(4).enumerated()), id: \.element.id) { index, item in
                    Thumbnail(item: item, pixels: 160)
                        .frame(width: 48, height: 48)
                        .clipShape(.rect(cornerRadius: 12))
                        .overlay { RoundedRectangle(cornerRadius: 12).stroke(Theme.background, lineWidth: 2) }
                        .zIndex(Double(-index))
                }
            }
            Text("\(items.count) Fotos").font(.brand(16, .medium)).foregroundStyle(Theme.muted)
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .combine)
    }

    // MARK: New album

    private var form: some View {
        VStack(alignment: .leading, spacing: 4) {
            if albums.isEmpty {
                Text(hasOnlyLocalAlbums
                    ? "Was nur in der Sicherung liegt, kann nur in ein gesichertes Album, und davon hast du noch keins. Gib dem ersten einen Namen, die Auswahl kommt gleich hinein."
                    : "Du hast noch keine Alben. Gib deinem ersten einen Namen, die Auswahl kommt gleich hinein.")
                    .font(.brand(16)).foregroundStyle(Theme.muted).padding(.horizontal, 16)
            }
            if account.isSignedIn, allHere { AlbumPlacePicker(isInBackup: $createsInBackup) }
            AlbumNameForm(button: "Anlegen und hinzufügen", name: $newName) { title in
                finish(title, try await Album.create(named: title, with: items, inBackup: createsInBackup || !allHere))
            }
        }
    }

    // MARK: Existing albums

    @ViewBuilder
    private var choice: some View {
        if let errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.circle").font(.brand(15)).foregroundStyle(Theme.danger).padding(.horizontal, 16)
        }
        if needsSearch { SearchField(text: $search, prompt: "Alben durchsuchen", label: "Alben durchsuchen").padding(.horizontal, 16) }
        AlbumGrid {
            Button { newName = found.isEmpty ? search : ""; isCreating = true } label: { NewAlbumTile() }
                .buttonStyle(.plain)
                .accessibilityIdentifier("new-album")
            ForEach(found) { album in
                if full.contains(album.id) {
                    AlbumTile(album: album, isFull: true)
                } else {
                    Button { add(to: album) } label: { AlbumTile(album: album) }
                        .buttonStyle(.plain)
                        .disabled(isSaving)
                }
            }
        }
        if found.isEmpty {
            Text("Kein Album heißt so.").font(.brand(16)).foregroundStyle(Theme.muted).padding(.horizontal, 16)
        }
    }

    private func add(to album: Album) {
        isSaving = true
        errorMessage = nil
        Task {
            defer { isSaving = false }
            do {
                let (result, undo) = try await Undoing.add(items, to: album)
                finish(album.title, result, undo: undo)
            } catch {
                errorMessage = ErrorText.text(error)
                AccessibilityNotification.Announcement(ErrorText.text(error)).post()
            }
        }
    }

    private func finish(_ title: String, _ result: Account.AddResult, undo: Receipts.Undo? = nil) {
        panel.close { onAdded(title, result, undo) }
    }

    @concurrent
    private nonisolated static func albumsContainingAll(_ assets: [PHAsset], among albums: [Album]) async -> Set<String> {
        let ids = Set(assets.map(\.localIdentifier))
        guard !ids.isEmpty else { return [] }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "localIdentifier IN %@", Array(ids))
        return Set(albums.filter { album in
            guard !album.isBackup, album.count >= ids.count, let collection = PhotoSource.album(album.id) else { return false }
            return PHAsset.fetchAssets(in: collection, options: options).count == ids.count
        }.map(\.id))
    }
}
