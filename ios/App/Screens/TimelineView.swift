import SwiftUI

struct TimelineView: View {
    @Environment(PhotoLibrary.self) private var library
    @Binding var columns: Int
    @Binding var isSelecting: Bool
    let openMenu: () -> Void
    @State private var top: TimelineSection?
    @State private var memory: TodayMemory?
    @State private var opened: Opened?
    @State private var today = Self.day()
    @State private var wantsToday = false
    @AppStorage(MemoryPictures.overviewKey) private var showsMemories = true
    /// The day on which the person closed the look back.
    @AppStorage("memoryHiddenOn") private var hiddenOn = ""

    private struct Opened: Identifiable {
        let id = UUID()
        let source: PhotoSource
        let title: String
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isSelecting {
                ScreenHeader(title: title) { MenuButton(action: openMenu) }
            }
            if let list = library.timeline {
                if list.count == 0 {
                    EmptyMessage(icon: "photo.on.rectangle", title: "Noch keine Fotos", message: "Sobald du ein Foto aufnimmst, erscheint es hier.")
                } else {
                    GridScreen(list: list, columns: $columns, isSelecting: $isSelecting, bottomInset: 110, top: memoryRow) { top = $0 }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(library.revision) \(today)") {
            memory = await TodayMemory.load(library)
            if wantsToday, library.timeline != nil { openToday() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in today = Self.day() }
        .fullScreenCover(item: $opened) { MemoryScreen(source: $0.source, title: $0.title) }
        .onOpenURL { if $0.scheme == MemoryShelf.link.scheme { openToday() } }
    }

    private static func day() -> String { Date.now.formatted(.iso8601.year().month().day()) }

    private var memoryRow: AnyView? {
        guard let memory, showsMemories, hiddenOn != today, !isSelecting else { return nil }
        return AnyView(MemoryRow(memory: memory) { opened = Opened(source: memory.source, title: memory.title) } hide: { hiddenOn = today })
    }

    private func openToday() {
        // At a cold start the photos arrive later.
        wantsToday = library.timeline == nil
        guard !wantsToday else { return }
        Task {
            guard let found = await TodayMemory.load(library), await closeWhatIsOpen() else { return }
            opened = Opened(source: found.source, title: found.title)
        }
    }

    /// Only what could be swiped away as well, never a recovery key that is being written down.
    private func closeWhatIsOpen() async -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let root = scenes.first?.keyWindow?.rootViewController, let first = root.presentedViewController else { return true }
        var shown: UIViewController? = first
        while let current = shown {
            if current.isModalInPresentation { return false }
            shown = current.presentedViewController
        }
        await withCheckedContinuation { done in root.dismiss(animated: false) { done.resume() } }
        return true
    }

    private var title: String {
        guard let top else { return String(localized: "Fotos") }
        return GridZoom.grouping(for: columns) == .day ? DateText.monthAndYear(top.start) : DateText.year(top.start)
    }
}

/// Photos of an album, a search or a memory on a pushed screen.
struct PhotoListScreen: View {
    let source: PhotoSource
    let title: String
    var album: Album?
    /// For a list that is not part of a navigation.
    var close: (() -> Void)?

    @Environment(Account.self) private var account
    @Environment(PhotoLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var list: PhotoList?
    @State private var columns = 3
    @State private var isSelecting = false
    @State private var actions = PhotoActions()
    @State private var isRenaming = false
    @State private var isSharing = false
    @State private var sharing: AlbumSharingSheet.Page?
    @State private var asksToEmpty = false
    @State private var asksToDelete = false

    var body: some View {
        VStack(spacing: 0) {
            if let album = currentAlbum, !isSelecting {
                AlbumWarnings(album: album) { sharing = .compare($0, nil) }
                if album.isShared { sharedLine(album) }
            }
            if let list {
                if list.count == 0 {
                    EmptyMessage(icon: "photo.on.rectangle", title: "Hier ist noch nichts", message: source == .trash ? "Was du aus der Sicherung löschst, bleibt hier 30 Tage." : source == .archive ? "Archivierte Fotos bleiben gesichert und stehen nicht mehr unter „Fotos“." : album == nil ? "Dazu gibt es keine Fotos." : "Wähle unter „Fotos“ Bilder aus und tippe auf „Album“.")
                } else {
                    GridScreen(list: list, columns: $columns, isSelecting: $isSelecting, album: currentAlbum)
                }
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle(currentAlbum?.title ?? title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(isSelecting ? .hidden : .visible, for: .navigationBar)
        .toolbar { toolbar }
        .task(id: library.revision) { list = await library.list(source) }
        .photoActions(actions)
        .onChange(of: sharing) { if sharing != nil { isSharing = true } }
        .sheet(isPresented: $isSharing, onDismiss: { sharing = nil }) { if let album = currentAlbum { AlbumSharingSheet(album: album, first: sharing) { dismiss() } } }
        .sheet(isPresented: $isRenaming) { if let album = currentAlbum { RenameAlbumSheet(album: album) } }
    }

    private func sharedLine(_ album: Album) -> some View {
        Button { isSharing = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "person.2").font(.system(size: 14, weight: .medium)).accessibilityHidden(true)
                (album.isOwn ? Text("Geteilt mit \(album.people.count) Personen") : Text("Von \(album.people.first { $0.role == .owner }.map { account.name(of: $0) } ?? "")"))
                    .font(.brand(15)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("shared-line")
    }

    private func delete(_ album: Album) {
        actions.run { if try await album.delete() { dismiss() } }
    }

    private var currentAlbum: Album? {
        guard let album else { return nil }
        return library.albums.first { $0.id == album.id } ?? album
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if let close { ToolbarItem(placement: .topBarLeading) { Button("Schließen", systemImage: "xmark", action: close) } }
        if let list, list.count > 0 {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Auswählen", systemImage: "checkmark.circle") { isSelecting = true }
            }
        }
        if source == .trash, let list, list.count > 0 {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Leeren") { asksToEmpty = true }
                    .confirmationDialog("Papierkorb leeren?", isPresented: $asksToEmpty, titleVisibility: .visible) {
                        Button("Endgültig löschen", role: .destructive) { actions.run { try await Account.shared.emptyTrash() } }
                        Button("Abbrechen", role: .cancel) {}
                    } message: {
                        Text("Was endgültig gelöscht ist, lässt sich nicht wiederherstellen.")
                    }
            }
        }
        if let album = currentAlbum, album.isBackup, album.isOwn {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Album teilen", systemImage: "person.crop.circle.badge.plus") { isSharing = true }.accessibilityIdentifier("share-album")
            }
        }
        if let album = currentAlbum, album.canEdit {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Mehr", systemImage: "ellipsis") {
                    Button("Umbenennen", systemImage: "pencil") { isRenaming = true }
                    Button("Album löschen", systemImage: "trash", role: .destructive) {
                        // iOS asks by itself for the albums of the device.
                        if album.isBackup { asksToDelete = true } else { delete(album) }
                    }
                }
                .confirmationDialog("Album löschen?", isPresented: $asksToDelete, titleVisibility: .visible) {
                    Button("Album löschen", role: .destructive) { delete(album) }
                    Button("Abbrechen", role: .cancel) {}
                } message: {
                    album.isShared ? Text("Auch die Personen, mit denen du es teilst, sehen es dann nicht mehr. Deine Fotos bleiben in der Sicherung.") : Text("Deine Fotos bleiben in der Sicherung. Links zu diesem Album öffnen nicht mehr.")
                }
            }
        }
    }
}
