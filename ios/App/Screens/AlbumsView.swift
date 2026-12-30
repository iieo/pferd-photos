import Photos
import SwiftUI

struct AlbumsView: View {
    @Environment(PhotoLibrary.self) private var library
    @Binding var path: NavigationPath
    let openMenu: () -> Void
    @State private var isCreating = false
    @Environment(Account.self) private var account

    private enum Place: Hashable { case duplicates, inbox }

    private func row(_ source: PhotoSource, _ icon: String, _ title: LocalizedStringKey, _ count: Int) -> some View {
        NavigationLink(value: source) { RowLabel(icon: icon, title: title, value: count.formatted()) }.buttonStyle(.plain)
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                ScreenHeader(title: String(localized: "Alben")) {
                    IconButton(icon: "plus", label: "Neues Album") { isCreating = true }
                    MenuButton(action: openMenu)
                }
                ScrollView {
                    VStack(spacing: 14) {
                        VStack(spacing: 0) {
                            if !account.inbox.isEmpty {
                                NavigationLink(value: Place.inbox) { RowLabel(icon: "tray.and.arrow.down", title: "Eingang", value: account.inbox.count.formatted()) }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("inbox")
                                Line()
                            }
                            row(.favorites, "heart", "Favoriten", library.favoritesCount)
                            Line()
                            NavigationLink(value: Place.duplicates) { RowLabel(icon: "square.on.square", title: "Doppelte") }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("duplicates")
                            if account.isSignedIn {
                                Line()
                                row(.archive, "archivebox", "Archiv", account.snapshot?.archived.count ?? 0)
                                Line()
                                row(.trash, "trash", "Papierkorb", account.snapshot?.trashed.count ?? 0)
                            }
                        }
                        grid
                    }
                    .padding(.bottom, 110)
                }
            }
            .background(Theme.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: PhotoSource.self) { PhotoListScreen(source: $0, title: Self.title(of: $0)) }
            .navigationDestination(for: Place.self) { if $0 == .inbox { InboxScreen() } else { DuplicatesScreen() } }
            .navigationDestination(for: Album.self) { PhotoListScreen(source: $0.source, title: $0.title, album: $0) }
        }
        .sheet(isPresented: $isCreating) { NewAlbumSheet() }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Thumbnail(item: album.cover)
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
                isFull ? Text("Schon drin") : Text(album.count, format: .number)
                if album.isShared { Image(systemName: album.isOwnerChanged || album.hold == .unexpectedMembers || album.isOwn && !album.changedPeople.isEmpty ? "exclamationmark.triangle" : "person.2").font(.system(size: 11, weight: .medium)) }
            }
            .font(.brand(13, relativeTo: .footnote)).foregroundStyle(Theme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(album.title)
        .accessibilityValue(isFull ? Text("Schon drin") : album.isShared ? Text("\(album.count) Fotos, geteilt") : Text("\(album.count) Fotos"))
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
