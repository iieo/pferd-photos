import PhotoClient
import SwiftUI

/// All photos of a person in the usual grid.
struct FacePersonPage: View {
    private struct Key: Hashable {
        let id: String
        let library: Int
        let people: Int
    }

    let person: FacePerson
    @Environment(PhotoLibrary.self) private var library
    @Environment(PanelControl.self) private var panel
    /// Whom this one was merged into, the page then goes on with that person.
    @State private var follows: String?
    @State private var list: PhotoList?
    @State private var columns = 3
    @State private var isSelecting = false
    /// The line shown while selecting is as tall, so that no photo moves under the finger.
    @State private var headerHeight: CGFloat = 52
    /// Photos that may show this person as well.
    @State private var more: [FaceCover] = []
    @State private var friends: [FriendRow] = []
    /// Whom the cards above the photos were looked up for.
    @State private var shownFor: String?
    @State private var showsFriends = false
    @State private var task: PersonTask?
    private var people: FacePeople { .shared }

    init(person: FacePerson) { self.person = person }

    private var id: String { follows ?? person.id }
    private var current: FacePerson { people.person(id) ?? person }
    private var name: String { current.name ?? String(localized: "Ohne Namen") }

    var body: some View {
        VStack(spacing: 0) {
            if !isSelecting {
                PanelTop(title: "\(name)") {
                    let canSelect = (list?.count ?? 0) > 0
                    IconButton(icon: "checkmark.circle", label: "Auswählen") { isSelecting = true }.opacity(canSelect ? 1 : 0).disabled(!canSelect).accessibilityHidden(!canSelect)
                    menu
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            }
            ReceiptBar()
            if let list {
                if list.count == 0 {
                    ScrollView { top; EmptyMessage(icon: "photo.on.rectangle", title: "Hier ist noch nichts", message: "Gerade ist kein Foto von dieser Person zu sehen.").padding(.top, 60) }
                } else {
                    GridScreen(list: list, columns: $columns, isSelecting: $isSelecting, top: AnyView(top), headerHeight: headerHeight)
                }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .swipesOutOfPanel()
        .holdsPanel(isSelecting)
        .accessibilityAction(.escape) { panel.close() }
        .task(id: Key(id: id, library: library.revision, people: people.revision)) { await load() }
        .fullPage(isPresented: $showsFriends) { FaceFriendsPage(person: current, friends: friends) }
        .personTasks($task, followed: { follows = $0 }, added: { more = [] }, hidden: { panel.close() })
    }

    private var menu: some View {
        Menu {
            PersonMenuItems(person: current, task: $task)
        } label: { Image(systemName: "ellipsis").font(.system(size: 20, weight: .medium)).frame(width: 44, height: 44).contentShape(.rect) }
            .accessibilityLabel("Mehr")
            .accessibilityIdentifier("person-more")
    }

    private var top: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(list?.count ?? current.photoCount) Fotos").font(.brand(15)).foregroundStyle(Theme.muted).padding(.horizontal, 16).padding(.bottom, 6)
            if !more.isEmpty { Button { task = PersonTask(person: current, action: .more) } label: { suggestion }.padding(.horizontal, 16).padding(.vertical, 6).accessibilityIdentifier("person-find") }
            if !friends.isEmpty {
                Button { showsFriends = true } label: { RowLabel(icon: "person.2", title: "Oft zusammen mit \(friends.prefix(2).compactMap(\.person.name).joined(separator: ", "))") }.accessibilityIdentifier("person-friends")
                Line()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(.plain)
        .padding(.bottom, 6)
    }

    /// Shows whom it is about. Without likely faces the way there is only in the menu.
    private var suggestion: some View {
        HStack(spacing: 12) {
            HStack(spacing: -12) {
                ForEach(more.prefix(3)) { FaceImage(cover: $0, side: 40).overlay { Circle().strokeBorder(Theme.pale, lineWidth: 2) } }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Ist das auch \(name)?").font(.brand(16, .semibold)).multilineTextAlignment(.leading)
                Text("\(Set(more.map(\.file)).count) Fotos").font(.brand(15)).foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted).accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Theme.pale, in: .rect(cornerRadius: 16))
        .contentShape(.rect)
    }

    private func load() async {
        let id = id, isFirst = shownFor != id, looksForMore = isFirst && current.name != nil
        let end = ContinuousClock.now + .milliseconds(300)
        if looksForMore { LikelyFaces.shared.look(for: id) }
        let new = await people.list(with: [id])
        guard !Task.isCancelled else { return }
        // What is found later appears when the page is opened again, it would push the photos down.
        let likely = looksForMore ? await LikelyFaces.shared.faces(of: id, until: end) : []
        guard !Task.isCancelled else { return }
        let together = people.named.compactMap { other in
            let count = other.id == id ? 0 : people.shared(id, other.id)
            return count > 0 ? FriendRow(person: other, count: count) : nil
        }.sorted { ($0.count, $1.id) > ($1.count, $0.id) }
        list = new
        if new.count == 0 { isSelecting = false }
        if isFirst { (shownFor, more, friends) = (id, likely, together) } else if task != nil || together.isEmpty == friends.isEmpty { friends = together }
    }
}

struct FriendRow: Identifiable {
    let person: FacePerson
    let count: Int
    var id: String { person.id }
}

private struct FaceFriendsPage: View {
    let person: FacePerson
    let friends: [FriendRow]
    @State private var opened: FriendRow?

    var body: some View {
        PanelPage(title: "Oft zusammen") {
            LazyVStack(spacing: 0) {
                ForEach(friends) { friend in
                    Button { opened = friend } label: { FaceRowLabel(cover: friend.person.cover, name: friend.person.name ?? "", detail: "\(friend.count) gemeinsame Fotos", leadsSomewhere: true) }.buttonStyle(.plain)
                    Line()
                }
            }
        }
        .fullPage(item: $opened) { friend in
            PeoplePhotosPage(people: [person, friend.person].map { PeopleNetwork.Person(id: $0.id, name: $0.name ?? "", photos: $0.photoCount) }, source: .faces)
        }
    }
}

private struct ChosenFace: View {
    let cover: FaceCover
    let isChosen: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            FaceSquare(cover: cover)
                .clipShape(.rect(cornerRadius: 12))
                .overlay { if isChosen { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.ink, lineWidth: 4) } }
                .overlay(alignment: .bottomTrailing) {
                    if isChosen { Image(systemName: "checkmark.circle.fill").font(.system(size: 22)).symbolRenderingMode(.palette).foregroundStyle(Theme.background, Theme.ink).padding(8) }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(faceLabel(cover))
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

struct FaceCoverPage: View {
    let person: FacePerson
    @State private var faces: [FaceCover]?
    @State private var problem: String?
    @State private var failure: String?
    @State private var isSaving = false
    @Environment(PanelControl.self) private var panel

    var body: some View {
        PanelPage(title: "Profilbild anpassen") {
            VStack(alignment: .leading, spacing: 12) {
                if let failure { LoadFailed(text: failure) { Task { await load() } } } else if let faces {
                    FaceGrid(faces: faces) { face in
                        ChosenFace(cover: face, isChosen: face == person.cover) { choose(face) }
                    }
                } else { ProgressView().frame(maxWidth: .infinity, minHeight: 200) }
            }
            .padding(.horizontal, 16)
        }
        .disabled(isSaving)
        .problemAlert($problem)
        .task { await load() }
    }

    private func load() async {
        failure = nil
        do { faces = try await FacePeople.shared.faces(of: person.id).filter { !$0.isBad }.map(FaceCover.init) } catch {
            if !Task.isCancelled { failure = ErrorText.text(error) }
        }
    }

    private func choose(_ face: FaceCover) {
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await FacePeople.shared.change(String(localized: "Neues Profilbild")) { try await $0.setPersonCover(personId: person.id, cover: face.ref) }
                panel.close()
            } catch { problem = ErrorText.text(error) }
        }
    }
}

/// Two entries that are the same person. Shows first what it leads to.
struct FaceMergePage: View {
    let person: FacePerson
    let merged: (String) -> Void
    @State private var search = ""
    /// The most similar first. The list waits for it, so that it does not change under the finger.
    @State private var order: [String]?
    @State private var other: FacePerson?
    @State private var keepsOther = false
    @Environment(PanelControl.self) private var panel
    private var people: FacePeople { .shared }

    private var found: [FacePerson] {
        let places = Dictionary(uniqueKeysWithValues: (order ?? []).enumerated().map { ($1, $0) })
        let text = search.trimmingCharacters(in: .whitespaces)
        return people.named.filter { $0.id != person.id && (text.isEmpty || ($0.name ?? "").localizedStandardContains(text)) }
            .enumerated().sorted { (places[$0.element.id] ?? .max, $0.offset) < (places[$1.element.id] ?? .max, $1.offset) }.map(\.element)
    }

    var body: some View {
        PanelPage(title: "Zusammenführen", page: other?.id, back: other == nil ? nil : { other = nil }) {
            if let other { preview(other) } else { list }
        }
        .task {
            guard let session = Account.shared.session, let table = try? await FaceTable.load(session) else { return order = [] }
            order = await Self.order(table, person.id)
        }
    }

    @concurrent
    private nonisolated static func order(_ table: FaceTable, _ person: String) async -> [String] { table.similar(to: person) }

    private var list: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            SearchField(text: $search, prompt: "Name", label: "Person suchen").padding(.horizontal, 16).padding(.bottom, 8)
            if order == nil { ProgressView().frame(maxWidth: .infinity, minHeight: 200) } else if found.isEmpty { Hint(search.isEmpty ? "Außer dieser Person hat noch niemand einen Namen." : "Niemand mit diesem Namen.").padding(16) }
            ForEach(order == nil ? [] : found) { other in
                Button { (self.other, keepsOther) = (other, person.name == nil) } label: { FaceRowLabel(cover: other.cover, name: other.name ?? "", detail: "\(other.photoCount) Fotos", leadsSomewhere: true) }.buttonStyle(.plain)
                Line()
            }
        }
    }

    private func preview(_ other: FacePerson) -> some View {
        let name = (keepsOther ? other.name : person.name) ?? ""
        let both = people.shared(person.id, other.id)
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                FaceImage(person, side: 96)
                Image(systemName: "plus").font(.system(size: 20, weight: .medium)).foregroundStyle(Theme.muted).accessibilityHidden(true)
                FaceImage(other, side: 96)
            }
            .frame(maxWidth: .infinity)
            Text("Beide heißen dann \(name). Zusammen \(people.together(person.id, other.id)) Fotos.").font(.brand(17, .medium))
            if let one = person.name, let two = other.name, one != two {
                Picker("Welcher Name bleibt?", selection: $keepsOther) {
                    Text(one).tag(false)
                    Text(two).tag(true)
                }
                .pickerStyleForChoices()
            }
            if both > 0 {
                Label("Auf \(both) Fotos sind beide zu sehen. Sind es wirklich dieselben?", systemImage: "exclamationmark.triangle").font(.brand(16)).fixedSize(horizontal: false, vertical: true)
            }
            WorkButton(title: "Zusammenführen", id: "faces-merge") {
                // Whose name stays, stays. The other one can be separated again.
                let (from, into) = keepsOther ? (person.id, other.id) : (other.id, person.id)
                try await people.change(String(localized: "Zusammengeführt zu \(name)")) { try await $0.mergePeople(fromId: from, intoId: into, name: nil) }
                merged(into)
                panel.close()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}
