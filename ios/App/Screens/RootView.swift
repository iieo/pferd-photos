import SwiftUI

struct RootView: View {
    enum Tab: CaseIterable {
        case photos, albums, search

        var title: LocalizedStringKey {
            switch self {
            case .photos: "Fotos"
            case .albums: "Alben"
            case .search: "Suche"
            }
        }
    }

    @Environment(PhotoLibrary.self) private var library
    @State private var tab = Tab.photos
    @State private var albumsPath = NavigationPath()
    @State private var searchPath = NavigationPath()
    @State private var isSelecting = false
    @State private var showsMenu = false
    @AppStorage("gridColumns") private var columns = GridZoom.standard

    var body: some View {
        Group {
            switch library.access {
            case .unknown, .denied: WelcomeView()
            case .limited, .full: tabs
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .sidebar(isPresented: $showsMenu) { MenuView(columns: $columns) }
        .task { ShareExport.removeOldFiles(); BackupMedia.removeTemporaryFiles() }
    }

    private var tabs: some View {
        ZStack(alignment: .bottom) {
            // All three stay alive so that each one keeps its scroll position.
            page(.photos) { TimelineView(columns: $columns, isSelecting: $isSelecting, openMenu: openMenu) }
            page(.albums) { AlbumsView(path: $albumsPath, openMenu: openMenu) }
            page(.search) { SearchView(path: $searchPath, isActive: tab == .search, openMenu: openMenu) }
            if showsBar { bar }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    private func page(_ page: Tab, @ViewBuilder content: () -> some View) -> some View {
        content()
            .opacity(tab == page ? 1 : 0)
            .allowsHitTesting(tab == page)
            .accessibilityHidden(tab != page)
    }

    private var showsBar: Bool {
        switch tab {
        case .photos: !isSelecting
        case .albums: albumsPath.isEmpty
        case .search: searchPath.isEmpty
        }
    }

    private func openMenu() {
        var silent = Transaction()
        silent.disablesAnimations = true
        withTransaction(silent) { showsMenu = true }
    }

    private var bar: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases, id: \.self) { item in
                Button { tab = item } label: {
                    Text(item.title)
                        .font(.brand(15, tab == item ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(tab == item ? Theme.pale : .clear, in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tab-\(item)")
                .accessibilityAddTraits(tab == item ? .isSelected : [])
                .accessibilityShowsLargeContentViewer { Text(item.title) }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .padding(6)
        .frame(maxWidth: 460)
        .background(Theme.sheet, in: .capsule)
        .overlay { Capsule().strokeBorder(Theme.line) }
        .shadow(color: .black.opacity(0.14), radius: 10, y: 6)
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Bereiche")
        .accessibilityAddTraits(.isTabBar)
    }
}

struct MenuButton: View {
    let action: () -> Void
    @Environment(Account.self) private var account
    @Environment(\.isSidebarOpen) private var isOpen
    @State private var hasOpened = false
    @AccessibilityFocusState private var isFocused: Bool
    private var hasNotice: Bool { !account.notices.isEmpty || !account.tamperedAlbums.isEmpty || account.accessRequest != nil || account.leftOutCount > 0 || account.missing.files + account.missing.albums > 0 || account.news != SyncNews() }

    var body: some View {
        Button { hasOpened = true; action() } label: {
            Image(systemName: "person.fill")
                .font(.system(size: 16, weight: .medium))
                .frame(width: 36, height: 36)
                .background(Theme.pale, in: .circle)
                .overlay(alignment: .topTrailing) { if hasNotice { Circle().fill(Theme.danger).frame(width: 10, height: 10) } }
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Menü öffnen")
        .accessibilityValue(hasNotice ? String(localized: "Neuer Hinweis") : "")
        .accessibilityIdentifier("menu")
        .accessibilityFocused($isFocused)
        .onChange(of: isOpen) {
            guard !isOpen, hasOpened else { return }
            hasOpened = false
            // The screen behind can only be reached again after the panel is gone.
            Task { try? await Task.sleep(for: .milliseconds(400)); isFocused = true }
        }
    }
}

private struct WelcomeView: View {
    @Environment(PhotoLibrary.self) private var library
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(library.access == .denied ? "Kein Zugriff auf deine Fotos" : "Deine Fotos, sonst nichts")
                    .font(.brand(34, .bold, relativeTo: .largeTitle))
                    .tracking(-0.8)
                    .accessibilityAddTraits(.isHeader)
                Text(library.access == .denied
                    ? "Erlaube den Zugriff in den Einstellungen dieses Geräts unter „Fotos“. Dann erscheinen hier alle deine Bilder."
                    : "Die App zeigt die Fotos auf diesem Gerät. Hochgeladen wird nur, wenn du eine Sicherung einrichtest.")
                    .font(.brand(18))
                    .foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(24)
            .padding(.top, 60)
        }
        .frame(maxWidth: .infinity)
        .safeAreaInset(edge: .bottom) {
            Button(library.access == .denied ? "Einstellungen öffnen" : "Weiter") {
                if library.access == .denied {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                } else {
                    Task { await library.requestAccess() }
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(24)
        }
    }
}
