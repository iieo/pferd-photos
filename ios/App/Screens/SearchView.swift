import Photos
import SwiftUI

struct SearchView: View {
    enum Destination: Hashable {
        case photos(PhotoSource, title: String)
        case album(Album)
        case map
    }

    struct Memory: Identifiable {
        let id: Int
        let title: String
        let source: PhotoSource
        let cover: PhotoItem?
    }

    @Environment(PhotoLibrary.self) private var library
    @Environment(PhotoIndex.self) private var index
    @Binding var path: NavigationPath
    let isActive: Bool
    let openMenu: () -> Void
    @State private var text = ""
    @State private var memories: [Memory] = []
    @State private var hits: PhotoList?
    @FocusState private var isTyping: Bool

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                ScreenHeader(title: String(localized: "Suche")) { MenuButton(action: openMenu) }
                SearchField(text: $text, prompt: "Motiv, Text, Ort oder Datum", label: "Fotos durchsuchen").focused($isTyping).padding(.horizontal, 16).padding(.bottom, 10)
                IndexProgress()
                ScrollView {
                    VStack(spacing: 8) {
                        if text.trimmingCharacters(in: .whitespaces).isEmpty { start } else { results }
                    }
                    .padding(.bottom, 110)
                }
                .scrollDismissesKeyboard(.immediately)
            }
            .background(Theme.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Destination.self) { destination in
                switch destination {
                case .photos(let source, let title): PhotoListScreen(source: source, title: title)
                case .album(let album): PhotoListScreen(source: album.source, title: album.title, album: album)
                case .map: MapScreen()
                }
            }
        }
        .onChange(of: isActive) { if !isActive { isTyping = false } }
        .task(id: library.revision) { memories = await loadMemories() }
        .task(id: SearchKey(text: text, revision: library.revision, index: index.revision)) { await search() }
    }

    private struct SearchKey: Hashable {
        let text: String
        let revision: Int
        let index: Int
    }

    // MARK: Start

    @ViewBuilder
    private var start: some View {
        if !memories.isEmpty {
            SectionTitle(text: "Heute vor …")
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(memories) { memory in
                        NavigationLink(value: Destination.photos(memory.source, title: memory.title)) { MemoryCard(memory: memory) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
        }
        SectionTitle(text: "Entdecken").padding(.top, 6)
        VStack(spacing: 0) {
            NavigationLink(value: Destination.map) { RowLabel(icon: "map", title: "Karte") }
            Line()
            kindRow("video", "Videos", .videos)
            Line()
            kindRow("livephoto", "Live Photos", .live)
            Line()
            kindRow("camera.viewfinder", "Bildschirmfotos", .screenshots)
            Line()
            kindRow("pano", "Panoramen", .panoramas)
        }
        .buttonStyle(.plain)
    }

    private func kindRow(_ icon: String, _ title: LocalizedStringResource, _ kind: SearchQuery.Kind) -> some View {
        NavigationLink(value: Destination.photos(.search(SearchQuery(kinds: [kind])), title: String(localized: title))) {
            RowLabel(icon: icon, title: LocalizedStringKey(title.key))
        }
    }

    // MARK: Results

    @ViewBuilder
    private var results: some View {
        let albums = library.albums.filter { $0.title.localizedStandardContains(text.trimmingCharacters(in: .whitespaces)) }
        if !albums.isEmpty {
            SectionTitle(text: "Alben")
            VStack(spacing: 0) {
                ForEach(albums) { album in
                    NavigationLink(value: Destination.album(album)) {
                        HStack(spacing: 12) {
                            Thumbnail(item: album.cover, pixels: 160).frame(width: 52, height: 52).clipShape(.rect(cornerRadius: 10))
                            Text(album.title).font(.brand(17, .medium))
                            Spacer()
                            Text(album.count, format: .number).font(.brand(15)).foregroundStyle(Theme.muted)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        if let hits, hits.count > 0, let query {
            HStack {
                SectionTitle(text: "\(hits.count) Fotos")
                NavigationLink("Alle", value: Destination.photos(.search(query), title: text))
                    .font(.brand(16, .semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.trailing, 16)
            }
            NavigationLink(value: Destination.photos(.search(query), title: text)) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 4), spacing: 2) {
                    ForEach(0..<min(hits.count, 24), id: \.self) { index in
                        Thumbnail(item: hits.item(at: index), pixels: 300).aspectRatio(1, contentMode: .fit)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        } else if albums.isEmpty, hits != nil {
            EmptyMessage(icon: "magnifyingglass", title: "Nichts gefunden", message: index.isOn ? "Versuche es mit einem Motiv wie „Hund“, einem Ort, einem Wort im Bild oder „Juni 2024“." : "Die Suche nach Motiven und Text ist aus. Du kannst sie im Menü einschalten.")
                .padding(.top, 40)
        }
    }

    private var years: ClosedRange<Int> { library.years(until: .now) }

    private var query: SearchQuery? { SearchQuery.parse(text, years: years) }

    private func search() async {
        guard !text.isEmpty else { hits = nil; return }
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        let found = if let query { await library.list(.search(query)) } else { PhotoList.empty }
        if !Task.isCancelled { hits = found }
    }

    private func loadMemories() async -> [Memory] {
        guard library.timeline != nil else { return [] }
        var memories: [Memory] = []
        for (yearsAgo, range) in Memories.ranges(today: .now, years: years, calendar: .current) {
            let source = PhotoSource.search(SearchQuery(dates: [range]))
            let list = await library.list(source)
            guard list.count > 0 else { continue }
            memories.append(Memory(id: yearsAgo, title: String(localized: "Vor \(yearsAgo) Jahren"), source: source, cover: list.item(at: 0)))
        }
        return memories
    }
}

private struct MemoryCard: View {
    let memory: SearchView.Memory
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Thumbnail(item: memory.cover)
            .frame(width: typeSize.isAccessibilitySize ? 240 : 140, height: 150)
            .overlay(alignment: .bottomLeading) {
                Text(memory.title)
                    .font(.brand(15, .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.leading)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 20)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
            }
            .clipShape(.rect(cornerRadius: 14))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(memory.title)
    }
}
