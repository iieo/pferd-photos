import SwiftUI

struct TimelineView: View {
    @Environment(PhotoLibrary.self) private var library
    @Binding var columns: Int
    @Binding var isSelecting: Bool
    let openMenu: () -> Void
    @State private var top: TimelineSection?
    @State private var line = TopLine()
    @State private var headerHeight: CGFloat = 60
    @State private var openedTrip: Trip?
    @State private var opened: Opened?
    @State private var today = Self.day()
    @State private var wantsToday = false
    @AppStorage(MemoryPictures.overviewKey) private var showsMemories = true
    @AppStorage(Trip.settingKey) private var suggestsTrips = true
    /// The day on which the person closed the look back.
    @AppStorage("memoryHiddenOn") private var hiddenOn = ""
    @Environment(\.scenePhase) private var scenePhase

    private var wantsMemory: Bool { showsMemories && hiddenOn != today }

    private struct Opened: Identifiable {
        let id = UUID()
        let source: PhotoSource
        let title: String
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isSelecting {
                ScreenHeader(title: title) { MenuButton(action: openMenu) }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            }
            ReceiptBar()
            if let list = library.timeline {
                if list.count == 0 {
                    EmptyMessage(icon: "photo.on.rectangle", title: "Noch keine Fotos", message: "Sobald du ein Foto aufnimmst, erscheint es hier.")
                } else if line.isReady {
                    GridScreen(list: list, columns: $columns, isSelecting: $isSelecting, bottomInset: 110, top: topRow.map { AnyView($0.restsWhileSelecting(isSelecting)) }, headerHeight: headerHeight) { top = $0 }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: library.timeline == nil) {
            guard library.timeline != nil else { return }
            try? await Task.sleep(for: TopLine.patience)
            if !Task.isCancelled { line.stopWaiting() }
        }
        .task(id: "\(library.revision) \(today) \(wantsMemory)") {
            guard library.timeline != nil else { return }
            if wantsToday { openToday() }
            let (day, found) = (today, wantsMemory ? await TodayMemory.load(library) : nil)
            if !Task.isCancelled { line.found(found, day: day) }
        }
        .task(id: "\(library.revision) \(today) \(suggestsTrips)") {
            guard library.timeline != nil else { return }
            let found = await Trip.suggestion(library)
            if !Task.isCancelled { line.found(found) }
        }
        .onChange(of: [showsMemories, suggestsTrips]) { line.startOver() }
        .onChange(of: scenePhase) { if scenePhase == .background { line.leave() } }
        .onChange(of: library.timeline?.count == 0) { if $1 { isSelecting = false } }
        .fullPage(item: $openedTrip) { trip in TripPage(trip: trip) { answer(trip) } }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in today = Self.day() }
        .fullPage(item: $opened) { PhotoListScreen(source: $0.source, title: $0.title).swipesOutOfPanel() }
        .onOpenURL { if $0.scheme == MemoryShelf.link.scheme { openToday() } }
    }

    private static func day() -> String { Date.now.formatted(.iso8601.year().month().day()) }

    private var topRow: AnyView? {
        switch line.shown {
        case .trip(let trip):
            AnyView(SuggestionRow(cover: trip.cover, title: trip.title, detail: "Album aus \(trip.ids.count) Fotos anlegen?", hideLabel: "Für diese Reise nicht vorschlagen", id: "trip") { openedTrip = trip } hide: { answer(trip) })
        case .memory(let memory, _):
            AnyView(MemoryRow(memory: memory) { opened = Opened(source: memory.source, title: memory.title) } hide: {
                hiddenOn = today
                line.close()
            })
        case nil: nil
        }
    }

    private func answer(_ trip: Trip) {
        TripAnswers.answer(trip)
        line.close()
    }

    private func openToday() {
        // At a cold start the photos arrive later.
        wantsToday = library.timeline == nil
        guard !wantsToday else { return }
        Task {
            await AppLock.shared.whenOpen()
            guard let found = await TodayMemory.load(library), await OpenScreens.close() else { return }
            opened = Opened(source: found.source, title: found.title)
        }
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
    /// Where the way back leads, when it is not the screen before.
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
    @State private var sharing: AlbumSharing.Page?
    @State private var headerHeight: CGFloat = 60
    @State private var asksToEmpty = false
    @State private var asksToDelete = false
    @State private var asksToLock = false
    /// Keeps a locked album open as long as this screen is there.
    @State private var turn: OpenAlbum?

    private var isClosed: Bool { album.map { LockedAlbums.shared.isClosed($0.id) } ?? false }

    private struct ListKey: Hashable { let source: PhotoSource; let revision: Int; let isClosed: Bool }

    var body: some View {
        VStack(spacing: 0) {
            ReceiptBar()
            if isClosed, let album {
                LockedAlbumGate(album: album) { turn = $0 }
            } else if let list, list.count > 0 {
                GridScreen(list: list, columns: $columns, isSelecting: $isSelecting, album: currentAlbum, headerHeight: headerHeight, above: AnyView(rows))
            } else {
                rows
                if list == nil { ProgressView().frame(maxHeight: .infinity) } else {
                    EmptyMessage(icon: "photo.on.rectangle", title: "Hier ist noch nichts", message: source == .trash ? "Was du aus der Sicherung löschst, bleibt hier 30 Tage." : source == .archive ? "Archivierte Fotos bleiben gesichert und stehen nicht mehr unter „Fotos“." : album == nil ? "Dazu gibt es keine Fotos." : "Wähle unter „Fotos“ Bilder aus und tippe auf „Album“.")
                }
            }
        }
        .pageTop("\(currentAlbum?.title ?? title)", isSelecting: isSelecting, height: $headerHeight, back: close) { buttons }
        .background(Theme.background.ignoresSafeArea())
        .holdsPanel(isSelecting)
        .task(id: ListKey(source: source, revision: library.revision, isClosed: isClosed)) {
            let new = isClosed ? nil : await library.list(source)
            guard !Task.isCancelled else { return }
            list = new
            if new?.count == 0 { isSelecting = false }
        }
        .onChange(of: isClosed) { if isClosed { (isSelecting, isSharing, isRenaming) = (false, false, false) } }
        .photoActions(actions)
        .onChange(of: sharing) { if sharing != nil { isSharing = true } }
        .fullPage(isPresented: $isSharing, onDismiss: { sharing = nil }) { if let album = currentAlbum { AlbumSharing(album: album, first: sharing) { dismiss() } } }
        .card(isPresented: $isRenaming) { if let album = currentAlbum { RenameAlbumCard(album: album) } }
    }

    @ViewBuilder
    private var rows: some View {
        if let album = currentAlbum {
            VStack(spacing: 0) {
                AlbumWarnings(album: album) { sharing = .compare($0, nil) }
                if album.isShared { sharedLine(album) }
            }
            .restsWhileSelecting(isSelecting)
        }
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
        let isLocked = LockedAlbums.shared.isLocked(album.id)
        actions.run {
            // This ends the lock as well.
            if isLocked { guard try await DeviceKey.confirm(String(localized: "Damit nur du die Sperre ausschalten kannst.")) else { return } }
            guard try await album.delete() else { return }
            if LockedAlbums.shared.isLocked(album.id) { try await LockedAlbums.shared.unlock(album.id, in: library) }
            Receipts.shared.show(String(localized: "Album „\(album.title)“ gelöscht"))
            dismiss()
        }
    }

    private func lock(_ album: Album) {
        actions.run { if try await DeviceKey.confirm(String(localized: "Damit nur du dieses Album sperren kannst.")) { turn = try await LockedAlbums.shared.lock(album, in: library) } }
    }

    private func unlock(_ album: Album) {
        actions.run { if try await DeviceKey.confirm(String(localized: "Damit nur du die Sperre ausschalten kannst.")) { try await LockedAlbums.shared.unlock(album.id, in: library) } }
    }

    private var currentAlbum: Album? {
        guard let album else { return nil }
        return library.albums.first { $0.id == album.id } ?? album
    }

    @ViewBuilder
    private var buttons: some View {
        // They keep their place until the photos are there.
        let hasPhotos = !isClosed && (list?.count ?? 0) > 0
        Group {
            IconButton(icon: "checkmark.circle", label: "Auswählen") { isSelecting = true }
            if source == .trash {
                Button { asksToEmpty = true } label: { Text("Leeren").font(.brand(16, .semibold)).frame(minWidth: 44, minHeight: 44).padding(.horizontal, 8).contentShape(.rect) }
                    .alert("Papierkorb leeren?", isPresented: $asksToEmpty) {
                        Button("Endgültig löschen", role: .destructive) { actions.run { try await Account.shared.emptyTrash() } }
                        Button("Abbrechen", role: .cancel) {}
                    } message: {
                        Text("Was endgültig gelöscht ist, lässt sich nicht wiederherstellen.")
                    }
            }
        }
        .opacity(hasPhotos ? 1 : 0)
        .disabled(!hasPhotos)
        .accessibilityHidden(!hasPhotos)
        if let album = currentAlbum, !isClosed {
            if album.isBackup, album.isOwn {
                IconButton(icon: "person.crop.circle.badge.plus", label: "Album teilen") { isSharing = true }.accessibilityIdentifier("share-album")
            }
            Menu {
                if album.canEdit { Button("Name bearbeiten", systemImage: "pencil") { isRenaming = true } }
                if LockedAlbums.shared.isLocked(album.id) {
                    Button("Sperre aufheben", systemImage: "lock.open") { unlock(album) }
                } else {
                    Button("Album sperren", systemImage: "lock") { asksToLock = true }
                }
                if album.canEdit {
                    Button("Album löschen", systemImage: "trash", role: .destructive) {
                        // iOS asks by itself for the albums of the device.
                        if album.isBackup || LockedAlbums.shared.isLocked(album.id) { asksToDelete = true } else { delete(album) }
                    }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 20, weight: .medium)).frame(width: 44, height: 44).contentShape(.rect)
            }
            .accessibilityLabel("Mehr")
            .alert("Album sperren?", isPresented: $asksToLock) {
                Button("Sperren") { lock(album) }
                Button("Abbrechen", role: .cancel) {}
            } message: {
                album.isBackup ? Text("Auf diesem Gerät öffnet es dann nur mit Face ID, Touch ID oder dem Code. Seine Fotos fehlen überall sonst in der App und im Widget. Was auch in der Mediathek liegt, bleibt in Apples Fotos-App sichtbar.") : Text("Es öffnet dann nur mit Face ID, Touch ID oder dem Code des Geräts. Seine Fotos fehlen überall sonst in der App und im Widget. In Apples Fotos-App bleiben sie sichtbar.")
            }
            .alert("Album löschen?", isPresented: $asksToDelete) {
                Button("Album löschen", role: .destructive) { delete(album) }
                Button("Abbrechen", role: .cancel) {}
            } message: {
                let backup = album.isShared ? Text("Auch die Personen, mit denen du es teilst, sehen es dann nicht mehr. Deine Fotos bleiben in der Sicherung.") : Text("Deine Fotos bleiben in der Sicherung. Links zu diesem Album öffnen nicht mehr.")
                let unlocked = Text("Damit endet auch die Sperre. Die Fotos bleiben und sind danach wieder überall in der App zu sehen.")
                if !LockedAlbums.shared.isLocked(album.id) { backup } else if album.isBackup { Text("\(unlocked)\n\n\(backup)") } else { unlocked }
            }
        }
    }
}
