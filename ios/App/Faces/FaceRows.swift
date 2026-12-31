import PhotoClient
import SwiftUI

/// People below the search field: faces with a name, groups without one, or the question whether to look for them.
struct FaceSearchSection: View {
    private enum Opened: Hashable, Identifiable {
        case people, together, settings, namingAll
        case person(FacePerson), naming(FacePerson)
        var id: Self { self }
    }

    @AppStorage("hidesFaceQuestion") private var hidesQuestion = false
    @State private var opened: Opened?
    @State private var task: PersonTask?
    private var people: FacePeople { .shared }
    private var index: FaceIndex { .shared }

    /// The screen waits for this before it shows itself, so that the section does not push anything down later.
    static func prepare() async {
        guard FaceComparer.isAvailable, await Account.shared.openSession() != nil, FaceIndex.isReady else { return }
        await FacePeople.shared.ready()
        await FaceIndex.shared.check()
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if FaceIndex.isReady {
            VStack(spacing: 0) {
                if !people.shown.isEmpty || !people.hidden.isEmpty { faces } else {
                    switch index.status {
                    case .unknown, .done: EmptyView()
                    case .off: if !hidesQuestion { question }
                    case .working, .sorting, .paused:
                        SectionTitle(text: "Personen")
                        FaceProgressView()
                    }
                }
            }
            .buttonStyle(.plain)
            .task { await index.check() }
            .personTasks($task)
            .fullPage(item: $opened) { page in
                switch page {
                case .people: FacePeoplePage()
                case .together: FacePeoplePage(look: .together)
                case .namingAll: FaceNamingPage()
                case .naming(let person): FaceNamingPage(first: person.id)
                case .person(let person): FacePersonPage(person: person)
                case .settings: FaceConsentPage()
                }
            }
        }
    }

    private var faces: some View {
        VStack(spacing: 0) {
            HStack {
                SectionTitle(text: "Personen")
                Button { opened = .people } label: { Text("Alle").font(.brand(16, .semibold)).frame(minWidth: 44, minHeight: 44).contentShape(.rect) }
                    .accessibilityLabel("Alle Personen")
                    .accessibilityIdentifier("all-people")
                    .padding(.trailing, 16)
            }
            // Somebody hidden is found under „Alle“ even when nobody else is there.
            if !people.shown.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(people.shown.prefix(30)) { person in
                            Button { opened = person.name == nil ? .naming(person) : .person(person) } label: {
                                VStack(spacing: 5) {
                                    FaceImage(person, side: 68)
                                    if let name = person.name { Text(name).font(.brand(14, relativeTo: .footnote)).lineLimit(1) }
                                }
                                .frame(width: 76)
                                .contentShape(.rect)
                            }
                            .personMenu(person, $task)
                            .accessibilityLabel(Text("\(person.name ?? String(localized: "Ohne Namen")), \(person.photoCount) Fotos"))
                            .accessibilityHint(person.name == nil ? Text("Namen geben") : Text(verbatim: ""))
                            .accessibilityIdentifier(person.name == nil ? "face-unnamed" : "face-person")
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .scrollIndicators(.hidden)
            }
            if !people.open.isEmpty {
                Button { opened = .namingAll } label: { RowLabel(icon: "person.crop.circle.badge.questionmark", title: "Personen benennen", value: people.open.count.formatted()) }
                    .padding(.top, 6)
                    .accessibilityIdentifier("name-people")
            }
            Button { opened = .together } label: { RowLabel(icon: "point.3.connected.trianglepath.dotted", title: "Wer mit wem") }
                .accessibilityIdentifier("people-map")
                .task(id: PreparedFor(revision: people.revision, typeSize: typeSize)) {
                    // The page itself comes first, and names often change several at a time.
                    try? await Task.sleep(for: .milliseconds(500))
                    if !Task.isCancelled { await PeopleMapCache.shared.prepare(.faces, typeSize) }
                }
        }
    }

    private var question: some View {
        HStack(spacing: 0) {
            Button { opened = .settings } label: { RowLabel(icon: "person.crop.badge.magnifyingglass", title: "Personen finden") }.accessibilityIdentifier("find-people")
            IconButton(icon: "xmark", label: "Vorschlag schließen") { hidesQuestion = true }.padding(.trailing, 4)
        }
    }
}

/// Opens in the search, in the menu the same is one of its pages.
private struct FaceConsentPage: View {
    @Environment(PanelControl.self) private var panel

    var body: some View { PanelPage(title: "Gesichter") { FaceSettingsPage(setUpBackup: {}) { panel.close() } } }
}

/// People whose name fits what was typed.
struct FaceSearchResults: View {
    let text: String
    @State private var opened: FacePerson?

    static func find(_ text: String) -> [FacePerson] {
        let text = text.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || !FaceComparer.isAvailable ? [] : FacePeople.shared.named.filter { ($0.name ?? "").localizedStandardContains(text) }
    }

    var body: some View {
        let found = Self.find(text)
        if !found.isEmpty {
            VStack(spacing: 0) {
                SectionTitle(text: "Personen")
                ForEach(found.prefix(8)) { person in
                    Button { opened = person } label: { FaceRowLabel(cover: person.cover, name: person.name ?? "", detail: "\(person.photoCount) Fotos", leadsSomewhere: true) }.buttonStyle(.plain)
                }
            }
            .fullPage(item: $opened) { FacePersonPage(person: $0) }
        }
    }
}

/// Opens the people from the albums.
struct FaceAlbumRow: View {
    @State private var isOpen = false

    var body: some View {
        if FaceIndex.isReady, !FacePeople.shared.named.isEmpty {
            Button { isOpen = true } label: { RowLabel(icon: "person.crop.square", title: "Personen", value: FacePeople.shared.named.count.formatted()) }
                .buttonStyle(.plain)
                .accessibilityIdentifier("album-people")
                .fullPage(isPresented: $isOpen) { FacePeoplePage() }
            Line()
        }
    }
}

/// Who is on this photo. One without a name leads to the question who it is, for the others a wrong name can be put right.
struct FacePhotoRow: View {
    private struct Entry: Identifiable, Hashable {
        let person: FacePerson
        let cover: FaceCover
        var id: String { cover.id }
    }

    let item: PhotoItem
    /// Called when it is known who is on the photo, also when nobody is.
    var onLoaded: () -> Void = {}
    /// Together with the photo it was loaded for, so that the faces of the photo before never stay.
    @State private var loaded: (item: String, entries: [Entry])?
    private enum Opened: Identifiable, Hashable {
        case person(Entry), naming(Entry), other(Entry)
        var id: Self { self }
    }

    @State private var opened: Opened?
    @State private var problem: String?
    @Environment(Account.self) private var account

    private var entries: [Entry] { loaded.flatMap { $0.item == item.id ? $0.entries : nil } ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !entries.isEmpty {
                Line()
                Text("Auf diesem Foto").font(.brand(16, .medium)).padding(.horizontal, 16).padding(.top, 10)
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(entries) { entry in
                            Group {
                                if let name = entry.person.name {
                                    Menu {
                                        Button("Fotos von \(name) ansehen", systemImage: "photo.on.rectangle") { opened = .person(entry) }
                                        Button("Das ist jemand anderes", systemImage: "person.2") { opened = .other(entry) }
                                        Button("Das ist nicht \(name)", systemImage: "person.slash") { remove(entry) }
                                    } label: { face(entry) }
                                } else { Button { opened = .naming(entry) } label: { face(entry) } }
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("face-on-photo")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .scrollIndicators(.hidden)
                if let problem { FormError(text: problem).padding(.horizontal, 16).padding(.bottom, 8) }
            }
        }
        .onChange(of: item.id) { problem = nil }
        .task(id: "\(item.id) \(FacePeople.shared.revision)") { await load() }
        .environment(\.showsLockedFaces, true)
        .fullPage(item: $opened) { page in
            switch page {
            case .person(let entry): FacePersonPage(person: entry.person)
            case .naming(let entry): FaceNamingPage(first: entry.person.id)
            case .other(let entry): FaceNamePage(title: "Wer ist das?", faces: [entry.cover], photoCount: 1) { try await assign(entry, $0) }.environment(\.showsLockedFaces, true)
            }
        }
    }

    private func face(_ entry: Entry) -> some View {
        VStack(spacing: 4) {
            FaceImage(cover: entry.cover, side: 56)
            Text(entry.person.name ?? String(localized: "Wer ist das?")).font(.brand(14, relativeTo: .footnote)).lineLimit(1)
        }
        .foregroundStyle(Theme.ink)
        .frame(minWidth: 72)
        .contentShape(.rect)
    }

    /// Only this face, the other photos stay with whom they are.
    private func assign(_ entry: Entry, _ action: FaceAction) async throws {
        problem = nil
        try await FacePeople.shared.change(nil) { session in
            let person: String
            switch action {
            case .existing(let id): person = id
            case .new(let name): person = try await session.createPerson(name: name)
            case .ignore: throw CancellationError()
            }
            return try await session.changeFaces(edits: [FaceEdit(face: entry.cover.ref, change: .assign(personId: person))])
        }
    }

    private func remove(_ entry: Entry) {
        problem = nil
        Task {
            do {
                try await FacePeople.shared.change(String(localized: "Nicht \(entry.person.name ?? "")")) { try await $0.removeFromPerson(personId: entry.person.id, faces: [entry.cover.ref]) }
            } catch { problem = ErrorText.text(error) }
        }
    }

    private func load() async {
        let item = item.id
        var faces: [Face] = []
        if FaceIndex.isReady, let file = account.fileID(self.item) {
            await FacePeople.shared.ready()
            faces = (try? await account.openSession()?.facesInFile(fileId: file)) ?? []
        }
        guard !Task.isCancelled else { return }
        let entries = faces.compactMap { face -> Entry? in
            guard let person = FacePeople.shared.person(face.personId), !person.isHidden else { return nil }
            return Entry(person: person, cover: FaceCover(face))
        }
        // Whoever has a name comes first, then from left to right.
        .sorted { one, other in
            let (isNamed, isOtherNamed) = (one.person.name != nil, other.person.name != nil)
            return isNamed == isOtherNamed ? one.cover.area.minX < other.cover.area.minX : isNamed
        }
        loaded = (item, entries)
        onLoaded()
    }
}

private struct PreparedFor: Hashable {
    let revision: Int
    let typeSize: DynamicTypeSize
}
