import SwiftUI

/// Makes an album of a trip: choose the photos, name it, and share it only if the person wants to.
struct TripPage: View {
    private enum Step: Hashable { case photos, name, done, share }

    let trip: Trip
    /// Answered, so that it is not suggested again.
    let finished: () -> Void
    @Environment(PhotoLibrary.self) private var library
    @Environment(Account.self) private var account
    @Environment(PanelControl.self) private var panel
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var step = Step.photos
    @State private var items: [PhotoItem]?
    /// Taken in the same days, but nobody knows where.
    @State private var others: [PhotoItem] = []
    @State private var selection: Set<String> = []
    @State private var opened: Opened?
    @State private var name = ""
    @State private var goesToBackup = false
    @State private var albumID: String?
    @State private var albumName = ""
    /// On this device. It opens, so that the person sees what came of it.
    @State private var made: Album?

    private struct Opened: Identifiable {
        let list: PhotoList
        let id: String
    }

    private var chosen: [PhotoItem] { ((items ?? []) + others).filter { selection.contains($0.id) } }
    private var allHere: Bool { chosen.allSatisfy { $0.asset != nil } }

    var body: some View {
        if let made {
            NavigationStack { PhotoListScreen(source: made.source, title: made.title, album: made) { panel.close() } }
                .swipesOutOfPanel()
        } else if step == .share, let album = library.albums.first(where: { $0.id == albumID }) {
            AlbumSharing(album: album) { panel.close() }
        } else {
            PanelPage(title: title, page: step, back: step == .name ? { step = .photos } : nil, keepsEntries: true) {
                switch step {
                case .photos: photos
                case .name: naming
                case .done, .share: done
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { if step == .photos, items != nil { next } }
            .task { await load() }
            .fullScreenCover(item: $opened) { PhotoPager(list: $0.list, startID: $0.id, album: nil) }
        }
    }

    private var title: LocalizedStringKey {
        switch step {
        case .photos: "Album für deine Reise"
        case .name: "Name des Albums"
        case .done, .share: "Album angelegt"
        }
    }

    // MARK: Photos

    @ViewBuilder
    private var photos: some View {
        if let items {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(trip.title).font(.brand(19, .semibold, relativeTo: .title3)).accessibilityAddTraits(.isHeader)
                    Hint("Vom \(DateText.fullDay(trip.start)) bis \(DateText.fullDay(trip.end)). Wähle ab, was nicht hinein soll.")
                }
                .padding(.horizontal, 16)
                grid(items)
                if !others.isEmpty {
                    SectionTitle(text: "Aus denselben Tagen, ohne Ort").padding(.bottom, -8)
                    grid(others)
                }
            }
            .padding(.bottom, 8)
        } else { ProgressView().frame(maxWidth: .infinity, minHeight: 200) }
    }

    /// Always in reach, however many photos there are.
    private var next: some View {
        Button { name = name.isEmpty ? trip.title : name; goesToBackup = goesToBackup || !allHere; step = .name } label: {
            Text(selection.isEmpty ? "Nichts ausgewählt" : "Weiter mit \(selection.count) Fotos").monospacedDigit().frame(maxWidth: .infinity)
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(selection.isEmpty)
        .accessibilityIdentifier("trip-next")
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .frame(maxWidth: 640)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(Theme.background)
    }

    private func grid(_ items: [PhotoItem]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 150 : 104, maximum: 220), spacing: 8, alignment: .top)], spacing: 8) {
            ForEach(items) { item in
                ChoiceTile(item: item, isChosen: selection.contains(item.id)) { open(item) } choose: {
                    if selection.remove(item.id) == nil { selection.insert(item.id) }
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private func load() async {
        guard items == nil else { return }
        let locked = LockedAlbums.shared.photos
        let all = await library.list(.search(SearchQuery(dates: [trip.start..<trip.end.addingTimeInterval(1)], leavesOutArchive: true)))
        let placed = Set(trip.ids)
        let found = all.items(in: 0..<all.count).filter { !locked.contains($0.id) }
        others = found.filter { item in !placed.contains(item.id) && item.asset.map { $0.location == nil && !$0.mediaSubtypes.contains(.photoScreenshot) } == true }
        let known = found.filter { placed.contains($0.id) }
        selection = Set(known.map(\.id))
        items = known
    }

    private func open(_ item: PhotoItem) {
        Task { opened = Opened(list: await library.list(.items(ids: ((items ?? []) + others).map(\.id))), id: item.id) }
    }

    // MARK: Name

    private var naming: some View {
        VStack(alignment: .leading, spacing: 8) {
            if account.isUsable, allHere, albumID == nil { AlbumPlacePicker(isInBackup: $goesToBackup) }
            AlbumNameForm(button: "Album anlegen", cover: chosen.first, name: $name) { try await create($0) }
            if goesToBackup || !allHere { Hint("Das Album liegt in deiner Sicherung. Geteilt wird es erst, wenn du es danach selbst teilst.").padding(16) } else { Hint("Das Album liegt in der Mediathek dieses Geräts. Teilen über diese App kannst du nur Alben in der Sicherung.").padding(16) }
        }
    }

    private func create(_ title: String) async throws {
        let chosen = chosen
        guard goesToBackup || !allHere else {
            let known = Set(library.albums.map(\.id))
            try await Album.create(named: title, with: chosen, inBackup: false)
            finished()
            // The photo library tells about it a moment later.
            for _ in 0..<30 {
                if let album = library.albums.first(where: { !$0.isBackup && $0.title == title && !known.contains($0.id) }) {
                    made = album
                    return AccessibilityNotification.ScreenChanged().post()
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return panel.close()
        }
        // After a broken connection the second try must not leave an empty album behind.
        if let albumID { if title != albumName { try await account.renameAlbum(albumID, to: title) } } else { albumID = try await account.createAlbum(named: title) }
        albumName = title
        if let albumID { _ = try await account.add(chosen, toAlbum: albumID) }
        name = title
        finished()
        step = .done
    }

    // MARK: Afterwards

    private var done: some View {
        VStack(alignment: .leading, spacing: 8) {
            Hint("Du findest es unter „Alben“. Bisher siehst nur du es.").padding(.horizontal, 16)
            VStack(alignment: .leading, spacing: 4) {
                Text("Möchtest du es teilen?").font(.brand(17, .semibold)).accessibilityAddTraits(.isHeader)
                Hint("Wer das Album sieht, liest auch seinen Namen. Er kann verraten, wo du warst. Ändere ihn hier, wenn du das nicht willst.")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            AlbumNameForm(button: "Weiter zum Teilen", name: $name) { title in
                guard let albumID else { return }
                if title != albumName { try await account.renameAlbum(albumID, to: title) }
                albumName = title
                step = .share
            }
            TextButton(title: "Nicht teilen", id: "trip-close") { panel.close() }
        }
    }
}
