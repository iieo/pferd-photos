import PhotoClient
import SwiftUI

/// Everybody with a name, as pictures or as a map of who is seen with whom.
struct FacePeoplePage: View {
    enum Look: Hashable { case all, together }
    private enum Opened: Hashable, Identifiable {
        case person(FacePerson), namingOne(FacePerson), naming, hidden
        var id: Self { self }
    }

    @State var look = Look.all
    @State private var search = ""
    @State private var opened: Opened?
    @State private var task: PersonTask?
    /// Made when it is first looked at and then kept, with its zoom and choice.
    @State private var hasMap = false
    @Environment(\.dynamicTypeSize) private var typeSize
    private var people: FacePeople { .shared }

    private var found: [FacePerson] {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? people.shown : people.named.filter { ($0.name ?? "").localizedStandardContains(text) }
    }

    var body: some View {
        VStack(spacing: 0) {
            PanelTop(title: "Personen") {}
            ReceiptBar()
            Picker("Ansicht", selection: $look) {
                Text("Alle").tag(Look.all)
                Text("Wer mit wem").tag(Look.together)
            }
            .pickerStyleForChoices()
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .accessibilityIdentifier("people-look")
            ZStack {
                all.opacity(look == .all ? 1 : 0).disabled(look != .all).accessibilityHidden(look != .all)
                if hasMap || look == .together { PeopleMapView().opacity(look == .together ? 1 : 0).disabled(look != .together).accessibilityHidden(look != .together) }
            }
        }
        .swipesOutOfPanel()
        .onChange(of: look, initial: true) { if look == .together { hasMap = true } }
        .fullPage(item: $opened) { opened in
            switch opened {
            case .person(let person): FacePersonPage(person: person)
            case .namingOne(let person): FaceNamingPage(first: person.id)
            case .naming: FaceNamingPage()
            case .hidden: FaceHiddenPage()
            }
        }
        .personTasks($task)
        .task { if people.isLoaded { await people.refresh() } else { await people.ready() } }
    }

    private var all: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if people.named.count >= 12 { SearchField(text: $search, prompt: "Name", label: "Person suchen").padding(.horizontal, 16) }
                if !people.open.isEmpty { row("person.crop.circle.badge.questionmark", "Personen benennen", people.open.count, "people-naming") { opened = .naming } }
                if !people.isLoaded, people.shown.isEmpty {
                    if let problem = people.problem { LoadFailed(text: problem) { Task { await people.ready() } } } else { ProgressView().frame(maxWidth: .infinity, minHeight: 200) }
                } else if people.shown.isEmpty {
                    EmptyMessage(icon: "person.crop.circle.badge.questionmark", title: "Noch niemand hat einen Namen", message: "Sobald jemand auf mehreren Fotos ist, kannst du hier einen Namen geben.").padding(.top, 40)
                } else if found.isEmpty { Hint("Niemand mit diesem Namen.").padding(16) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 150 : 104, maximum: 200), spacing: 10, alignment: .top)], spacing: 14) {
                    ForEach(found) { person in
                        Button { opened = person.name == nil ? .namingOne(person) : .person(person) } label: { FacePersonTile(person: person) }.buttonStyle(.plain)
                            .personMenu(person, $task)
                            .accessibilityIdentifier(person.name == nil ? "person-unnamed" : "person")
                    }
                }
                .padding(.horizontal, 16)
                if !people.hidden.isEmpty, search.isEmpty { row("eye.slash", "Ausgeblendete", people.hidden.count, "people-hidden") { opened = .hidden } }
            }
            .padding(.vertical, 8)
        }
        .scrollDismissesKeyboard(.immediately)
    }

    private func row(_ icon: String, _ title: LocalizedStringKey, _ count: Int, _ id: String, open: @escaping () -> Void) -> some View {
        Button(action: open) { RowLabel(icon: icon, title: title, value: count.formatted()) }.buttonStyle(.plain).accessibilityIdentifier(id)
    }
}

struct FacePersonTile: View {
    let person: FacePerson

    var body: some View {
        VStack(spacing: 1) {
            FaceSquare(cover: person.cover).clipShape(.circle)
            if let name = person.name { Text(name).font(.brand(16, .medium)).lineLimit(2).multilineTextAlignment(.center).padding(.top, 5) }
            Text("\(person.photoCount) Fotos").font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted).padding(.top, person.name == nil ? 5 : 0)
        }
        .frame(maxWidth: .infinity)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(person.name ?? String(localized: "Ohne Namen")), \(person.photoCount) Fotos"))
        .accessibilityHint(person.name == nil ? Text("Namen geben") : Text(verbatim: ""))
    }
}

/// Everybody the person does not want to see, with the way back.
private struct FaceHiddenPage: View {
    @State private var naming: FacePerson?
    @State private var problem: String?
    private var people: FacePeople { .shared }

    var body: some View {
        PanelPage(title: "Ausgeblendete") {
            LazyVStack(alignment: .leading, spacing: 0) {
                ReceiptBar()
                if people.hidden.isEmpty { EmptyMessage(icon: "eye", title: "Niemand ist ausgeblendet", message: "Wen du nicht kennst, legst du beim Benennen hier ab.").padding(.top, 60) }
                ForEach(people.hidden) { person in
                    HStack(spacing: 0) {
                        FaceRowLabel(cover: person.cover, name: person.name ?? String(localized: "Ohne Namen"), detail: "\(person.photoCount) Fotos").accessibilityElement(children: .combine)
                        Button { show(person) } label: { Text(person.name == nil ? "Doch benennen" : "Wieder zeigen").font(.brand(15, .semibold)).underline().frame(minHeight: 44).contentShape(.rect) }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 16)
                    }
                    Line()
                }
            }
        }
        .problemAlert($problem)
        .fullPage(item: $naming) { FaceNamingPage(first: $0.id) }
    }

    private func show(_ person: FacePerson) {
        problem = nil
        Task {
            do {
                try await people.setHidden(person, false)
                if person.name == nil { naming = person }
            } catch { problem = ErrorText.text(error) }
        }
    }
}
