import Photos
import SwiftUI

/// The grid with selecting, sharing, deleting and opening photos. Used everywhere photos are listed.
struct GridScreen: View {
    let list: PhotoList
    @Binding var columns: Int
    @Binding var isSelecting: Bool
    var album: Album?
    var bottomInset: CGFloat = 20
    /// Scrolls along above the newest photos. Has to stay while selecting, see `restsWhileSelecting`.
    var top: AnyView?
    /// Of what the screen takes away while selecting. What takes its place is as tall, so the photos stay under the finger.
    var headerHeight: CGFloat = 60
    /// Stays between the heading and the photos.
    var above: AnyView?
    var onTopSection: (TimelineSection?) -> Void = { _ in }

    @State private var selection: Set<String> = []
    @State private var opened: OpenedPhoto?
    @State private var actions = PhotoActions()
    @State private var asksForever = false
    @State private var batch = EditBatch()
    @Environment(Account.self) private var account
    @Environment(BackupEngine.self) private var engine

    private struct OpenedPhoto: Identifiable { let id: String }

    var body: some View {
        PhotoGrid(
            list: list, columns: $columns, selection: $selection, isSelecting: $isSelecting,
            bottomInset: bottomInset, top: top,
            unsaved: engine.settings.isOn ? engine.unsaved.union(engine.leftOut) : [],
            onOpen: { Receipts.shared.clear(); opened = OpenedPhoto(id: list.item(at: $0).id) },
            onTopSection: onTopSection)
        .ignoresSafeArea(edges: isSelecting ? [] : .bottom)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if isSelecting { selectionHeader }
                above
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { if isSelecting { selectionBar } }
        .fullScreenCover(item: $opened) { PhotoPager(list: list, startID: $0.id, album: album) }
        .photoActions(actions)
        .editBatch(batch)
        .alert("Endgültig löschen?", isPresented: $asksForever) {
            Button("Endgültig löschen", role: .destructive) { actions.deleteForever(selected) { isSelecting = false } }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Was endgültig gelöscht ist, lässt sich nicht wiederherstellen.")
        }
        .onChange(of: isSelecting) { if isSelecting { Receipts.shared.clear() } else { selection = [] } }
        .onChange(of: list.version) { keepExistingSelection() }
    }

    private var selectionHeader: some View {
        HStack {
            Text("\(selection.count) ausgewählt")
                .font(.brand(24, .semibold, relativeTo: .title2))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .accessibilityAddTraits([.isHeader, .updatesFrequently])
            Spacer()
            if showsMore { more }
            Button { isSelecting = false } label: { Text("Fertig").font(.brand(17, .semibold)).lineLimit(1).frame(minWidth: 44, minHeight: 44).contentShape(.rect) }
                .buttonStyle(.plain)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .frame(minHeight: headerHeight)
        .background(Theme.background)
    }

    private var showsMore: Bool { (account.isSignedIn || EditClipboard.shared.look != nil) && list.source != .trash && !hasForeign }

    private var selectionBar: some View {
        VStack(spacing: 6) {
            Line()
            ActionBar(items: list.source == .trash ? trashItems : hasForeign ? foreignItems : [
                .init(icon: "square.and.arrow.up", label: "Teilen", id: "share") { actions.share(selected) },
                .init(icon: "rectangle.stack.badge.plus", label: "Album", id: "album") { actions.chooseAlbum(for: selected) { isSelecting = false } },
                .init(icon: allFavorites ? "heart.slash" : "heart", label: allFavorites ? "Kein Favorit" : "Favorit", id: "favorite") { actions.toggleFavorite(selected) },
            ] + removeItem + [
                .init(icon: "trash", label: "Löschen", id: "delete") { actions.delete(selected) { isSelecting = false } },
            ], isDisabled: selection.isEmpty)
        }
        .background(Theme.sheet.ignoresSafeArea())
    }

    private var removeItem: [ActionBar.Item] {
        guard let album, album.canAdd else { return [] }
        return [.init(icon: "rectangle.stack.badge.minus", label: "Aus Album", id: "remove") {
            actions.removeFromAlbum(selected, album) { isSelecting = false }
        }]
    }

    /// Only its owner can change a photo. Everybody can take a copy.
    private var hasForeign: Bool { list.source == album?.source && album?.isShared == true && selected.contains { !$0.isOwn } }

    private var foreignItems: [ActionBar.Item] {
        [
            .init(icon: "square.and.arrow.up", label: "Teilen", id: "share") { actions.share(selected) },
            .init(icon: "square.and.arrow.down", label: "In Fotos sichern", id: "save") { actions.saveToLibrary(selected) { isSelecting = false } },
        ] + (album?.isOwn == true ? removeItem : [])
    }

    private var trashItems: [ActionBar.Item] {
        [
            .init(icon: "arrow.uturn.backward", label: "Wiederherstellen", id: "restore") { actions.restore(selected) { isSelecting = false } },
            .init(icon: "trash", label: "Endgültig löschen", id: "delete-forever") { asksForever = true },
        ]
    }

    private var more: some View {
        Menu {
            let items = selected
            if items.contains(where: { account.fileID($0) != nil }) {
                let isArchive = list.source == .archive
                Button(isArchive ? "Aus dem Archiv nehmen" : "Archivieren", systemImage: "archivebox") { actions.setArchived(items, !isArchive) { isSelecting = false } }
            }
            if items.contains(where: { $0.backup != nil }) {
                Button("In Fotos sichern", systemImage: "square.and.arrow.down") { actions.saveToLibrary(items) { isSelecting = false } }
            }
            if EditBatch.canUse(items) {
                Button("Bearbeitung einsetzen", systemImage: "doc.on.clipboard") { batch.ask(items) { isSelecting = false } }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 20, weight: .medium)).frame(width: 44, height: 44).contentShape(.rect)
        }
        .disabled(selection.isEmpty)
        .accessibilityLabel("Mehr")
    }

    private var selected: [PhotoItem] { list.items(withIDs: selection) }

    private var allFavorites: Bool {
        !selection.isEmpty && selection.count <= 500 && selected.allSatisfy(\.isFavorite)
    }

    private func keepExistingSelection() {
        guard !selection.isEmpty else { return }
        let existing = Set(selected.map(\.id))
        if existing != selection { selection = existing }
    }
}

extension View {
    /// For what stands above the photos. It keeps its room, or the photos would jump.
    func restsWhileSelecting(_ isSelecting: Bool) -> some View { disabled(isSelecting).opacity(isSelecting ? 0.4 : 1) }
}
