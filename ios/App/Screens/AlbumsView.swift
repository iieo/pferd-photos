import Photos
import SwiftUI

struct AlbumsView: View {
    @Environment(PhotoLibrary.self) private var library
    @Binding var path: NavigationPath
    /// Whether the person is looking at it.
    let isActive: Bool
    let openMenu: () -> Void
    @State private var isCreating = false
    @State private var later = Later()
    @State private var hasLoaded = false
    @Environment(Account.self) private var account

    enum Place: Hashable { case duplicates, cleanup, inbox }

    private func row(_ source: PhotoSource, _ icon: String, _ title: LocalizedStringKey, _ count: Int) -> some View {
        NavigationLink(value: source) { RowLabel(icon: icon, title: title, value: count == 0 ? "" : count.formatted()) }
            .buttonStyle(.plain)
            .accessibilityValue(count == 0 ? Text("Leer") : Text(verbatim: ""))
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                ScreenHeader(title: String(localized: "Alben")) {
                    IconButton(icon: "plus", label: "Neues Album") { isCreating = true }
                    MenuButton(action: openMenu)
                }
                ReceiptBar()
                ScrollView {
                    VStack(spacing: 14) {
                        VStack(spacing: 0) {
                            row(.favorites, "heart", "Favoriten", library.favoritesCount)
                            Line()
                            NavigationLink(value: Place.duplicates) { RowLabel(icon: "square.on.square", title: "Doppelte") }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("duplicates")
                            Line()
                            NavigationLink(value: Place.cleanup) { RowLabel(icon: "sparkles", title: "Aufräumen") }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("cleanup")
                            if account.isSignedIn {
                                Line()
                                row(.archive, "archivebox", "Archiv", account.snapshot?.archived.count ?? 0)
                                Line()
                                row(.trash, "trash", "Papierkorb", account.snapshot?.trashed.count ?? 0)
                            }
                            if later.hasInbox {
                                Line()
                                NavigationLink(value: Place.inbox) { RowLabel(icon: "tray.and.arrow.down", title: "Eingang", value: account.inbox.count.formatted()) }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("inbox")
                            }
                            if later.hasPeople {
                                Line()
                                FaceAlbumRow()
                            }
                        }
                        if hasLoaded { grid } else { ProgressView().frame(maxWidth: .infinity, minHeight: 200) }
                    }
                    .padding(.bottom, 110)
                }
            }
            .background(Theme.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: PhotoSource.self) { PhotoListScreen(source: $0, title: Self.title(of: $0)) }
            .navigationDestination(for: Place.self) {
                switch $0 {
                case .duplicates: DuplicatesScreen()
                case .cleanup: CleanupScreen()
                case .inbox: InboxScreen()
                }
            }
            .navigationDestination(for: Album.self) { PhotoListScreen(source: $0.source, title: $0.title, album: $0) }
        }
        .card(isPresented: $isCreating) { NewAlbumCard() }
        .onChange(of: Later(hasInbox: !account.inbox.isEmpty, hasPeople: FaceIndex.isReady && !FacePeople.shared.named.isEmpty, isSeen: isActive && path.isEmpty), initial: true) { _, new in
            if !new.isSeen { later = new }
        }
        .onChange(of: isComplete, initial: true) { if isComplete { hasLoaded = true } }
        // What the backup has may never come, for example without its key.
        .task(id: library.timeline == nil) {
            guard library.timeline != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { hasLoaded = true }
        }
    }

    /// Rows that come and go. While somebody looks at the albums they would push them away.
    private struct Later: Equatable {
        var hasInbox = false
        var hasPeople = false
        var isSeen = false
    }

    /// The albums of the device and those of the backup.
    private var isComplete: Bool {
        guard library.timeline != nil else { return false }
        switch account.phase {
        case .signedOut, .failed: return true
        case .opening, .open, .ended: return account.snapshot.map { $0.albums.isEmpty || library.albums.contains(where: \.isBackup) } ?? false
        }
    }

    private static func title(of source: PhotoSource) -> String {
        switch source {
        case .archive: String(localized: "Archiv")
        case .trash: String(localized: "Papierkorb")
        default: String(localized: "Favoriten")
        }
    }

    @ViewBuilder
    private var grid: some View {
        let inBackup = library.albums.filter { $0.isBackup && $0.isOwn }
        let shared = library.albums.filter { !$0.isOwn }
        if inBackup.isEmpty && shared.isEmpty { tiles(library.albums) } else {
            let here = library.albums.filter { !$0.isBackup }
            if !here.isEmpty {
                SectionTitle(text: "Auf diesem Gerät").padding(.bottom, -14)
                tiles(here)
            }
            if !inBackup.isEmpty {
                SectionTitle(text: "In der Sicherung").padding(.bottom, -14)
                tiles(inBackup)
            }
            if !shared.isEmpty {
                SectionTitle(text: "Mit dir geteilt").padding(.bottom, -14)
                tiles(shared)
            }
        }
    }

    private func tiles(_ albums: [Album]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            if library.albums.isEmpty {
                Text("Noch keine Alben. Lege dein erstes an.")
                    .font(.brand(16)).foregroundStyle(Theme.muted).padding(.horizontal, 16)
            }
            AlbumGrid {
                ForEach(albums) { album in
                    NavigationLink(value: album) { AlbumTile(album: album) }.buttonStyle(.plain)
                }
                if library.albums.isEmpty {
                    Button { isCreating = true } label: { NewAlbumTile() }.buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AlbumGrid<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 150 : 104, maximum: 220), spacing: 10, alignment: .top)], spacing: 14) { content }
            .padding(.horizontal, 16)
    }
}

struct AlbumTile: View {
    let album: Album
    /// Everything that is being added is already inside.
    var isFull = false

    @ViewBuilder
    private var cover: some View {
        if album.isLocked { Theme.pale.overlay { Image(systemName: "lock").font(.system(size: 22, weight: .medium)).foregroundStyle(Theme.muted) } } else { Thumbnail(item: album.cover) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            cover
                .opacity(isFull ? 0.45 : 1)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(.rect(cornerRadius: 14))
                .overlay(alignment: .bottomTrailing) {
                    if isFull {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Theme.background)
                            .frame(width: 26, height: 26)
                            .background(Theme.ink, in: .circle)
                            .padding(8)
                    }
                }
                .padding(.bottom, 5)
            Text(album.title).font(.brand(15, .semibold)).lineLimit(2).multilineTextAlignment(.leading)
            HStack(spacing: 5) {
                isFull ? Text("Schon drin") : album.isLocked ? Text("Gesperrt") : album.count == 0 ? Text(verbatim: " ") : Text(album.count, format: .number)
                if album.isShared { Image(systemName: album.isOwnerChanged || album.hold == .unexpectedMembers || album.isOwn && !album.changedPeople.isEmpty ? "exclamationmark.triangle" : "person.2").font(.system(size: 11, weight: .medium)) }
            }
            .font(.brand(13, relativeTo: .footnote)).foregroundStyle(Theme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(album.title)
        .accessibilityValue(isFull ? Text("Schon drin") : album.isLocked ? Text("Gesperrt") : album.count == 0 ? Text("Leer") : album.isShared ? Text("\(album.count) Fotos, geteilt") : Text("\(album.count) Fotos"))
    }
}

struct NewAlbumTile: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Theme.pale
                .aspectRatio(1, contentMode: .fit)
                .overlay { Image(systemName: "plus").font(.system(size: 24, weight: .medium)) }
                .clipShape(.rect(cornerRadius: 14))
            Text("Neues Album").font(.brand(15, .semibold)).lineLimit(2).multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Neues Album")
    }
}
