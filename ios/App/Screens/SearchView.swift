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
        let cover: PhotoItem?
    }

    /// What was found for the text that was typed last. Everything below the field comes from here, so that it changes at once.
    private struct Found {
        var text = ""
        /// Of people the text was understood as.
        var names: [String] = []
        let photos: PhotoList
        let query: SearchQuery
        /// Words that no photo fits, then the photos are those for the rest.
        var missing: String?
    }

    @Environment(PhotoLibrary.self) private var library
    @Environment(PhotoIndex.self) private var index
    @Binding var path: NavigationPath
    let isActive: Bool
    let openMenu: () -> Void
    @State private var text = ""
    /// `nil` until the photos of earlier years were looked for.
    @State private var memories: [Memory]?
    @State private var story: StoryStart?
    @State private var vocabulary = SearchVocabulary()
    /// Increases with every new vocabulary.
    @State private var edition = 0
    /// Revision of the library when the vocabulary was made.
    @State private var learned = -1
    /// Only with those that have photos.
    @State private var kinds: [SearchQuery.Kind: Int]?
    /// Starts with the numbers from last time, so that the page does not move when the new ones arrive.
    @State private var topics = SearchTopic.lastCounts
    /// For what `topics` were counted.
    @State private var counted: TopicKey?
    /// The first count can take a while, the page appears without it then.
    @State private var hasWaited = false
    @State private var request: SearchRequest?
    @State private var found: Found?
    @FocusState private var isTyping: Bool

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                ScreenHeader(title: String(localized: "Suche")) { MenuButton(action: openMenu) }
                ReceiptBar()
                SearchField(text: $text, prompt: "Motiv, Text, Ort oder Datum", label: "Fotos durchsuchen").focused($isTyping).padding(.horizontal, 16).padding(.bottom, 10)
                if !isTextEmpty { SearchParts(parts: request?.parts ?? []) { use($0.rest) } }
                ScrollView {
                    VStack(spacing: 8) {
                        if isTextEmpty {
                            if let memories, let kinds, hasWaited || topics != nil || !index.isOn { start(memories, kinds) }
                        } else { results }
                        if !isTextEmpty || memories != nil && kinds != nil && (hasWaited || topics != nil || !index.isOn) { IndexProgress().padding(.top, 16) }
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
        .fullScreenCover(item: $story) { StoryPage(start: $0) }
        .onChange(of: isActive) { if !isActive { isTyping = false } }
        .task(id: library.revision) {
            async let people: Void = FaceSearchSection.prepare()
            let new = await loadMemories()
            await people
            if let new, !Task.isCancelled { memories = new }
        }
        .task(id: KindKey(library: library.revision, isLookedThrough: isLookedThrough)) {
            guard library.timeline != nil else { return }
            let new = await library.counts(of: SearchQuery.Kind.media)
            if !Task.isCancelled { kinds = new.filter { $0.value > 0 } }
        }
        .task(id: isActive) {
            guard isActive, !hasWaited else { return }
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { hasWaited = true }
        }
        .task(id: TopicKey(library: library.revision, index: index.revision, isOn: index.isOn, isActive: isActive)) { await countTopics() }
        .task(id: Sources(library: library.revision, index: index.revision, people: FacePeople.shared.revision)) { await learn() }
        .task(id: SearchKey(text: text, library: library.revision, edition: edition)) { await search() }
    }

    private struct Sources: Hashable {
        let library: Int
        let index: Int
        let people: Int
    }

    private struct KindKey: Hashable {
        let library: Int
        /// The names of files in the backup say more about them.
        let isLookedThrough: Bool
    }

    private struct TopicKey: Hashable {
        let library: Int
        let index: Int
        let isOn: Bool
        let isActive: Bool
    }

    private struct SearchKey: Hashable {
        let text: String
        let library: Int
        let edition: Int
    }

    private var isLookedThrough: Bool { index.total > 0 && index.done >= index.total }

    private var isTextEmpty: Bool { text.trimmingCharacters(in: .whitespaces).isEmpty }

    private func use(_ text: String) {
        self.text = text
        isTyping = false
    }

    // MARK: Start

    @ViewBuilder
    private func start(_ memories: [Memory], _ kinds: [SearchQuery.Kind: Int]) -> some View {
        if !memories.isEmpty {
            SectionTitle(text: "Heute vor …")
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(memories) { memory in
                        Button { story = StoryStart(yearsAgo: memory.id) } label: { MemoryCard(memory: memory) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
        }
        FaceSearchSection()
        SectionTitle(text: "Entdecken").padding(.top, 6)
        NavigationLink(value: Destination.map) { RowLabel(icon: "map", title: "Karte") }.buttonStyle(.plain)
        important
        let shown = SearchQuery.Kind.media.filter { kinds[$0] != nil }
        if !shown.isEmpty {
            SectionTitle(text: "Medienarten").padding(.top, 6)
            rows(shown) { row($0.icon, $0.label, kinds[$0], SearchQuery(kinds: [$0], leavesOutArchive: true)) }
        }
    }

    @ViewBuilder
    private var important: some View {
        let shown = SearchTopic.allCases.filter { topics?[$0] != nil }
        if !index.isOn {
            SectionTitle(text: "Wichtiges").padding(.top, 6)
            note("Dokumente, Belege, Ausweise und Ähnliches findet die App von selbst, wenn sie Inhalte erkennen darf. Das passiert nur auf diesem Gerät.")
            Button { index.setOn(true) } label: { RowLabel(icon: "text.viewfinder", title: "Inhalte erkennen einschalten", leadsSomewhere: false) }
                .buttonStyle(.plain)
                .accessibilityIdentifier("turn-on-topics")
        } else if !shown.isEmpty {
            SectionTitle(text: "Wichtiges").padding(.top, 6)
            rows(shown) { row($0.icon, $0.label, topics?[$0], SearchQuery(topic: $0, leavesOutArchive: true)) }
            if isLookedThrough, !index.isFinished, !PhotoIndex.isCharging { note("Beim Laden liest die App auch den Text in den übrigen Bildern. Dann kommt vielleicht noch etwas dazu.") }
        } else if topics != nil, index.done < index.total {
            SectionTitle(text: "Wichtiges").padding(.top, 6)
            note("Dokumente, Belege, Ausweise und Ähnliches erscheinen hier, sobald die App sie gefunden hat.")
        }
    }

    private func rows<Item: Hashable>(_ items: [Item], @ViewBuilder row: @escaping (Item) -> some View) -> some View {
        VStack(spacing: 0) {
            ForEach(items, id: \.self) { item in
                if item != items.first { Line() }
                row(item)
            }
        }
        .buttonStyle(.plain)
    }

    private func row(_ icon: String, _ title: String, _ count: Int?, _ query: SearchQuery) -> some View {
        let value = count?.formatted() ?? ""
        return NavigationLink(value: Destination.photos(.search(query), title: title)) { RowLabel(icon: icon, title: LocalizedStringKey(title), value: value) }
            .accessibilityLabel(title)
            .accessibilityValue(value)
    }

    // MARK: Results

    @ViewBuilder
    private var results: some View {
        if let found { results(found) } else { ProgressView().tint(Theme.ink).padding(.top, 40).accessibilityLabel("Wird gesucht") }
    }

    @ViewBuilder
    private func results(_ found: Found) -> some View {
        let albums = library.albums.filter { $0.title.localizedStandardContains(found.text.trimmingCharacters(in: .whitespaces)) }
        if !albums.isEmpty {
            SectionTitle(text: "Alben")
            VStack(spacing: 0) {
                ForEach(albums) { album in
                    NavigationLink(value: Destination.album(album)) {
                        HStack(spacing: 12) {
                            Thumbnail(item: album.cover, pixels: 160).frame(width: 52, height: 52).clipShape(.rect(cornerRadius: 10))
                            Text(album.title).font(.brand(17, .medium))
                            Spacer()
                            (album.isLocked ? Text("Gesperrt") : Text(album.count, format: .number)).font(.brand(15)).foregroundStyle(Theme.muted)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        ForEach(found.names, id: \.self) { FaceSearchResults(text: $0) }
        let isNamed = !albums.isEmpty || found.names.contains { !FaceSearchResults.find($0).isEmpty }
        // Whoever looks for an album or a person does not want pictures that hardly fit.
        if found.photos.count > 0, !(isNamed && found.photos.match == .closest) {
            if let missing = found.missing { note("Zu „\(missing)“ passt keines deiner Fotos. Das hier passt zum Rest.") }
            HStack {
                SectionTitle(text: found.photos.match == nil ? "\(found.photos.count) Fotos" : "Beste Treffer")
                NavigationLink(value: all(found)) { Text("Alle").font(.brand(16, .semibold)).frame(minWidth: 44, minHeight: 44).contentShape(.rect) }
                    .padding(.trailing, 16)
            }
            preview(found)
        } else if !isNamed {
            nothing
        }
    }

    private func all(_ found: Found) -> Destination { .photos(.search(found.query), title: found.text) }

    private func preview(_ found: Found) -> some View {
        NavigationLink(value: all(found)) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 4), spacing: 2) {
                ForEach(0..<min(found.photos.count, 24), id: \.self) { index in
                    Thumbnail(item: found.photos.item(at: index), pixels: 300).aspectRatio(1, contentMode: .fit)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityHidden(true)
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.brand(15)).foregroundStyle(Theme.muted).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.top, 8)
    }

    /// Says why, and what can be done about it.
    @ViewBuilder
    private var nothing: some View {
        if !index.isOn {
            EmptyMessage(icon: "magnifyingglass", title: "Nichts gefunden", message: "Motive, Orte und Text im Bild werden nicht durchsucht, weil „Inhalte erkennen“ aus ist.").padding(.top, 40)
            Button("Einschalten") { index.setOn(true) }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("turn-on-content-search")
        } else {
            EmptyMessage(icon: "magnifyingglass", title: "Nichts gefunden", message: advice).padding(.top, 40)
        }
    }

    private var advice: LocalizedStringKey {
        if index.done < index.total { return "Bisher sind \(index.done) von \(index.total) Fotos durchgesehen. Vielleicht ist es später dabei." }
        if (request?.parts.count ?? 0) > 1 || request?.query.hasWords == true && request?.query.hasFilters == true { return "Tippe oben etwas weg, dann findest du mehr." }
        return "Versuche es mit weniger oder anderen Wörtern."
    }

    private var years: ClosedRange<Int> { library.years(until: .now) }

    private var reader: SearchReader { SearchReader(people: vocabulary.people, places: vocabulary.places, years: years) }

    @concurrent
    private nonisolated static func read(_ text: String, _ reader: SearchReader) async -> SearchRequest? { reader.read(text) }

    private func search() async {
        guard !isTextEmpty else { (request, found) = (nil, nil); return }
        // Only the last of many letters is looked for.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        let request = await Self.read(text, reader)
        guard !Task.isCancelled else { return }
        self.request = request
        var result = if let query = request?.query { await look(for: query) } else { Found(photos: .empty, query: SearchQuery()) }
        guard !Task.isCancelled else { return }
        let names = request?.parts.filter { $0.kind == .person }.map(\.label) ?? []
        (result.text, result.names) = (text, names.isEmpty ? [text] : names)
        let isNew = found?.photos.count != result.photos.count
        found = result
        if isNew { AccessibilityNotification.Announcement(result.photos.match != nil ? String(localized: "Beste Treffer") : String(localized: "\(result.photos.count) Fotos")).post() }
    }

    private func look(for query: SearchQuery) async -> Found {
        let photos = await library.list(.search(query))
        guard photos.count == 0, query.hasFilters, !query.meaning.isEmpty, !Task.isCancelled else { return Found(photos: photos, query: query) }
        let rest = await library.list(.search(query.filtersOnly))
        return Found(photos: rest, query: query.filtersOnly, missing: rest.count > 0 ? query.meaning : nil)
    }

    /// Learns the names in the own photos.
    private func learn() async {
        // While the photos are looked through there is something new all the time.
        if learned == library.revision { try? await Task.sleep(for: .seconds(1)) }
        guard library.timeline != nil, !Task.isCancelled else { return }
        learned = library.revision
        await LockedAlbums.shared.ready()
        let vocabulary = await SearchVocabulary.load()
        guard !Task.isCancelled else { return }
        self.vocabulary = vocabulary
        edition += 1
    }

    /// Only while the page is open. What is known already is not looked at again.
    private func countTopics() async {
        let key = TopicKey(library: library.revision, index: index.revision, isOn: index.isOn, isActive: isActive)
        guard isActive, key != counted, library.timeline != nil else { return }
        guard index.isOn else { (topics, counted, SearchTopic.lastCounts) = (nil, key, nil); return }
        // While the photos are looked through there is something new all the time.
        if counted != nil { try? await Task.sleep(for: .seconds(1)) }
        var new: [SearchTopic: Int] = [:]
        for topic in SearchTopic.allCases {
            guard !Task.isCancelled else { return }
            let count = await library.list(.search(SearchQuery(topic: topic, leavesOutArchive: true))).count
            if count > 0 { new[topic] = count }
        }
        guard !Task.isCancelled else { return }
        (topics, counted, SearchTopic.lastCounts) = (new, key, new)
    }

    private func loadMemories() async -> [Memory]? {
        guard library.timeline != nil else { return nil }
        var memories: [Memory] = []
        for (yearsAgo, range) in Memories.ranges(today: .now, years: years, calendar: .current) {
            let source = PhotoSource.search(SearchQuery(dates: [range], leavesOutArchive: true))
            let list = await library.list(source)
            guard list.count > 0 else { continue }
            memories.append(Memory(id: yearsAgo, title: String(localized: "Vor \(yearsAgo) Jahren"), cover: list.item(at: list.count - 1)))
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
