import SwiftUI

/// Everything the map shows, as a list. The way for VoiceOver, switches and very large text.
struct PeopleTogetherPage: View {
    private struct Shown: Identifiable, Hashable {
        let people: [String]
        var id: [String] { people }
    }

    private static let step = 30
    let network: PeopleNetwork
    let circles: [[String]]
    let source: PeopleMapSource
    @State private var search = ""
    @State private var limit = step
    @State private var opened: Shown?

    private var found: [PeopleNetwork.Pair] {
        let search = search.trimmingCharacters(in: .whitespaces)
        guard !search.isEmpty else { return network.pairs }
        return network.pairs.filter { [$0.one, $0.other].contains { network.person($0)?.name.localizedStandardContains(search) == true } }
    }

    var body: some View {
        PanelPage(title: "Am häufigsten zusammen") {
            LazyVStack(alignment: .leading, spacing: 0) {
                SearchField(text: $search, prompt: "Name", label: "Person suchen").padding(.horizontal, 16).padding(.vertical, 8)
                let found = found
                if found.isEmpty {
                    Hint(search.isEmpty ? "Noch keine gemeinsamen Fotos." : "Niemand mit diesem Namen ist mit anderen auf einem Foto.").padding(16)
                }
                ForEach(found.prefix(limit)) { pair in
                    row(pair)
                    Line()
                }
                if found.count > limit { TextButton(title: "Mehr anzeigen", id: "people-more") { limit += Self.step } }
                if search.isEmpty, !circles.isEmpty {
                    SectionTitle(text: "Kreise").padding(.top, 12)
                    Hint("Wer oft zusammen auf Fotos ist, bildet einen Kreis. Auf der Karte haben sie Ringe in derselben Farbe.").padding(.horizontal, 16).padding(.bottom, 4)
                    ForEach(circles.indices, id: \.self) { number in
                        circle(number)
                        Line()
                    }
                }
            }
        }
        .onChange(of: search) { limit = Self.step }
        .fullPage(item: $opened) { shown in PeoplePhotosPage(people: shown.people.compactMap(network.person), source: source) }
    }

    private func row(_ pair: PeopleNetwork.Pair) -> some View {
        let names = [pair.one, pair.other].compactMap { network.person($0)?.name }
        return Button { opened = Shown(people: [pair.one, pair.other]) } label: {
            HStack(spacing: 12) {
                HStack(spacing: -10) { ForEach([pair.one, pair.other], id: \.self) { PeopleFace(id: $0, side: 40, source: source) } }
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(names.first ?? "") und \(names.last ?? "")").font(.brand(16, .medium)).multilineTextAlignment(.leading)
                    Text("\(pair.photos) gemeinsame Fotos").font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted).accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("people-pair")
    }

    private func circle(_ number: Int) -> some View {
        let names = network.people.filter { circles[number].contains($0.id) }.map(\.name)
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "circle").font(.system(size: 16, weight: .bold)).foregroundStyle(Color(uiColor: PeopleMapColors.ring(number))).accessibilityHidden(true)
            Text(names.formatted(.list(type: .and))).font(.brand(16))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }
}

struct PeopleSearchPage: View {
    let network: PeopleNetwork
    let source: PeopleMapSource
    let choose: (String) -> Void
    @State private var search = ""
    @Environment(PanelControl.self) private var panel

    private var found: [PeopleNetwork.Person] {
        let search = search.trimmingCharacters(in: .whitespaces)
        return search.isEmpty ? network.people : network.people.filter { $0.name.localizedStandardContains(search) }
    }

    var body: some View {
        PanelPage(title: "Person suchen") {
            LazyVStack(alignment: .leading, spacing: 0) {
                SearchField(text: $search, prompt: "Name", label: "Person suchen").padding(.horizontal, 16).padding(.vertical, 8)
                if found.isEmpty { Hint("Niemand mit diesem Namen.").padding(16) }
                ForEach(found) { person in
                    Button { panel.close { choose(person.id) } } label: {
                        HStack(spacing: 12) {
                            PeopleFace(id: person.id, side: 40, source: source)
                            Text(verbatim: person.name).font(.brand(16, .medium)).multilineTextAlignment(.leading)
                            Spacer(minLength: 8)
                            Text("\(person.photos) Fotos").font(.brand(15)).foregroundStyle(Theme.muted)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("people-found")
                    Line()
                }
            }
        }
    }
}

struct PeopleMapOptionsPage: View {
    @Binding var closeness: PeopleMapOptions.Closeness
    @Binding var fewestShared: Int
    @Binding var hidesLonely: Bool
    let rearrange: () -> Void
    @Environment(PanelControl.self) private var panel

    var body: some View {
        PanelPage(title: "Karte anpassen") {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Nähe bedeutet").font(.brand(16, .medium)).accessibilityHidden(true)
                    Picker("Nähe bedeutet", selection: $closeness) {
                        Text("Selten getrennt").tag(PeopleMapOptions.Closeness.rarelyApart)
                        Text("Viele Fotos").tag(PeopleMapOptions.Closeness.manyPhotos)
                    }
                    .pickerStyleForChoices()
                    if closeness == .rarelyApart { Hint("Nah beieinander steht, wer meistens zusammen auf Fotos ist, auch bei wenigen Fotos.") } else { Hint("Nah beieinander steht, wer die meisten gemeinsamen Fotos hat.") }
                }
                .padding(16)
                Line()
                ViewThatFits(in: .horizontal) {
                    HStack { lineTitle; Spacer(minLength: 8); linePicker }
                    VStack(alignment: .leading, spacing: 0) { lineTitle; linePicker.padding(.leading, -12) }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                Line()
                Toggle(isOn: $hidesLonely) { Text("Ohne Verbindung ausblenden").font(.brand(16, .medium)) }
                    .toggleStyle(InkToggleStyle())
                    .padding(16)
                Line()
                TextButton(title: "Neu anordnen", id: "people-map-rearrange") { rearrange(); panel.close() }.padding(16)
            }
        }
    }

    private var lineTitle: some View { Text("Linie ab").font(.brand(16, .medium)).fixedSize().accessibilityHidden(true) }

    private var linePicker: some View {
        Picker("Linie ab", selection: $fewestShared) {
            ForEach(PeopleMapOptions.lineChoices, id: \.self) { Text("\($0) gemeinsame Fotos").tag($0) }
        }
        .pickerStyle(.menu)
        .frame(minHeight: 44)
    }
}

/// The photos that show everybody of these people, in the usual grid.
struct PeoplePhotosPage: View {
    private struct Key: Hashable {
        let library: Int
        let people: Int
    }

    let people: [PeopleNetwork.Person]
    let source: PeopleMapSource
    @Environment(PhotoLibrary.self) private var library
    @Environment(PanelControl.self) private var panel
    @State private var ids: [String]?

    var body: some View {
        Group {
            if let ids { PhotoListScreen(source: .items(ids: ids), title: title) } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).pageTop("\(title)") }
        }
        .background(Theme.background.ignoresSafeArea())
        .swipesOutOfPanel()
        .accessibilityAction(.escape) { panel.close() }
        .task(id: Key(library: library.revision, people: source.revision())) {
            let new = await source.photos(people.map(\.id)).map(\.id)
            if !Task.isCancelled { ids = new }
        }
    }

    private var title: String { people.count == 2 ? String(localized: "\(people[0].name) und \(people[1].name)") : people.first?.name ?? "" }
}

#if DEBUG
#Preview {
    let people = ["Anna", "Ben", "Clara", "David", "Emma"].enumerated().map { PeopleNetwork.Person(id: "\($0)", name: $1, photos: 40 + $0 * 60) }
    let pairs = [("0", "1", 30), ("1", "2", 20), ("0", "2", 12), ("3", "4", 25), ("2", "3", 3)].map { PeopleNetwork.Pair(one: $0, other: $1, photos: $2) }
    PeopleMapView(source: PeopleMapSource(
        revision: { 0 }, network: { PeopleNetwork(people: people, pairs: pairs) },
        image: { _, _ in nil }, photos: { _ in [] }, personPage: { _ in AnyView(EmptyView()) }))
}
#endif
