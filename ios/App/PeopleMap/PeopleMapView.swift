import SwiftUI

/// Where the map gets its people from.
struct PeopleMapSource {
    /// Changes when something about the people has changed.
    let revision: @MainActor () -> Int
    let network: @MainActor () async throws -> PeopleNetwork
    let image: @MainActor (String, Int) async -> UIImage?
    /// Photos that show all of these people, newest first.
    let photos: @MainActor ([String]) async -> [PhotoItem]
    let personPage: @MainActor (String) -> AnyView
}

/// Who is with whom. People who share many photos stand close together, rings show circles of friends.
struct PeopleMapView: View {
    struct Focus: Hashable {
        let id: String
        let turn: Int
    }

    private enum Page: Identifiable, Hashable {
        case list, search, options, person(String), photos([String])
        var id: Self { self }
    }

    private struct LayoutKey: Hashable {
        let network: PeopleNetwork
        let options: PeopleMapOptions
        /// Larger names need more room.
        let typeSize: DynamicTypeSize
    }

    private struct LoadKey: Hashable {
        let revision: Int
        let attempt: Int
    }

    let source: PeopleMapSource
    @AppStorage("peopleMapCloseness") private var closeness = PeopleMapOptions.Closeness.rarelyApart
    @AppStorage("peopleMapFewestShared") private var fewestShared = PeopleMapOptions().fewestShared
    @AppStorage("peopleMapHidesLonely") private var hidesLonely = true
    @AppStorage("peopleMapArrangement") private var arrangement = 0
    @State private var network: PeopleNetwork?
    @State private var problem: String?
    @State private var attempt = 0
    @State private var layout: PeopleLayout?
    @State private var choice: PeopleMapChoice?
    @State private var focus: Focus?
    @State private var kept: String?
    @State private var page: Page?
    @State private var barHeight: CGFloat = 0
    /// Keeps the zoom while the map is not there.
    @State private var keeper = PeopleMapKeeper()
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    init(source: PeopleMapSource, choice: PeopleMapChoice? = nil) {
        self.source = source
        _choice = State(initialValue: choice)
    }

    private var options: PeopleMapOptions { PeopleMapOptions(closeness: closeness, fewestShared: fewestShared, hidesLonely: hidesLonely, arrangement: arrangement, kept: kept) }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            .task(id: LoadKey(revision: source.revision(), attempt: attempt)) {
                problem = nil
                let new: PeopleNetwork
                do { new = try await source.network() } catch {
                    if !Task.isCancelled { problem = ErrorText.text(error) }
                    return
                }
                guard !Task.isCancelled else { return }
                network = new
                if let choice, !choice.people.allSatisfy({ new.person($0) != nil }) { self.choice = nil }
            }
            .task(id: network.map { LayoutKey(network: $0, options: options, typeSize: typeSize) }) {
                guard let network, let new = try? await PeopleLayout.make(network, options, PeopleLabels(UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize)))) else { return }
                layout = new
                if let kept { focus = Focus(id: kept, turn: (focus?.turn ?? 0) + 1) }
            }
            .fullPage(item: $page) { page in
                switch page {
                case .list: if let network { PeopleTogetherPage(network: network, circles: layout?.circles ?? [], source: source) }
                case .search: if let network { PeopleSearchPage(network: network, source: source) { find($0) } }
                case .options: PeopleMapOptionsPage(closeness: $closeness, fewestShared: $fewestShared, hidesLonely: $hidesLonely) { arrangement += 1 }
                case .person(let id): source.personPage(id)
                case .photos(let ids): PeoplePhotosPage(people: ids.compactMap { network?.person($0) }, source: source)
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if let network {
            if network.people.isEmpty {
                EmptyMessage(icon: "person.crop.circle.badge.questionmark", title: "Noch niemand hat einen Namen", message: "Gib Gesichtern unter „Alle“ einen Namen. Dann siehst du hier, wer oft zusammen auf Fotos ist.")
            } else if network.people.count == 1 {
                EmptyMessage(icon: "person", title: "Bisher nur \(network.people[0].name)", message: "Sobald noch jemand einen Namen hat, siehst du hier, wer oft zusammen auf Fotos ist.")
            } else if network.pairs.isEmpty {
                EmptyMessage(icon: "person.2", title: "Noch keine gemeinsamen Fotos", message: "Bisher ist auf jedem Foto nur eine Person mit Namen zu sehen.")
            } else {
                map(network)
            }
        } else if let problem {
            LoadFailed(text: problem) { attempt += 1 }
        } else {
            ProgressView().accessibilityLabel("Karte wird vorbereitet")
        }
    }

    private func map(_ network: PeopleNetwork) -> some View {
        VStack(spacing: 0) {
            // Not only hidden while the pictures of everybody cover it: VoiceOver would still find it.
            if isEnabled { toolbar } else { toolbar.hidden() }
            Line()
            ZStack(alignment: .top) {
                if !isEnabled {
                    Color.clear
                } else if let layout {
                    PeopleMapCanvas(keeper: keeper, layout: layout, choice: choice, topInset: choice == nil ? 0 : barHeight, focus: focus, image: source.image) { tapped in
                        choose(PeopleMapView.next(after: choice, tapped: tapped, in: network))
                    }
                    .ignoresSafeArea(edges: .bottom)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel("Karte wird vorbereitet")
                }
                if let choice, isEnabled {
                    chosen(choice, network)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
                        .transition(.opacity)
                }
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            Button { page = .list } label: {
                HStack(spacing: 6) {
                    Text("Am häufigsten zusammen").font(.brand(16, .medium)).multilineTextAlignment(.leading)
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.muted).accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            .accessibilityIdentifier("people-map-list")
            Spacer(minLength: 8)
            IconButton(icon: "magnifyingglass", label: "Person suchen") { page = .search }.accessibilityIdentifier("people-map-search")
            IconButton(icon: "slider.horizontal.3", label: "Karte anpassen") { page = .options }.accessibilityIdentifier("people-map-options")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
    }

    // MARK: Choice

    /// A second tap on somebody else asks for the two together, the next one starts again.
    static func next(after choice: PeopleMapChoice?, tapped: PeopleMapChoice?, in network: PeopleNetwork) -> PeopleMapChoice? {
        guard case .person(let id) = tapped, case .person(let first) = choice else { return tapped == choice ? nil : tapped }
        return id == first ? nil : .pair(first, id)
    }

    private func choose(_ new: PeopleMapChoice?) {
        guard new != choice else { return }
        withAnimation(reducesMotion ? nil : .easeOut(duration: 0.2)) { choice = new }
    }

    private func find(_ id: String) {
        choose(.person(id))
        if layout?.nodes.contains(where: { $0.id == id }) == true { focus = Focus(id: id, turn: (focus?.turn ?? 0) + 1) } else { kept = id }
    }

    /// Who else belongs to the circle, because the color of a ring alone tells nothing to many people.
    private func friends(of id: String, _ network: PeopleNetwork) -> [String] {
        let circle = layout?.circles.first { $0.contains(id) } ?? []
        return network.people.filter { $0.id != id && circle.contains($0.id) }.map(\.name)
    }

    private func chosen(_ choice: PeopleMapChoice, _ network: PeopleNetwork) -> some View {
        let people = choice.people.compactMap(network.person)
        let shared = people.count == 2 ? network.pair(people[0].id, people[1].id)?.photos ?? 0 : people.first?.photos ?? 0
        let row = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 12))
        return VStack(spacing: 0) {
            HStack(alignment: typeSize.isAccessibilitySize ? .top : .center, spacing: 0) {
                row {
                    HStack(spacing: -10) { ForEach(people) { PeopleFace(id: $0.id, side: people.count == 1 ? 44 : 36, source: source) } }
                    VStack(alignment: .leading, spacing: 2) {
                        (people.count == 2 ? Text("\(people[0].name) und \(people[1].name)") : Text(verbatim: people.first?.name ?? "")).font(.brand(17, .semibold)).lineLimit(2)
                        Group {
                            if people.count == 1 { Text("\(shared) Fotos") } else if shared > 0 { Text("\(shared) gemeinsame Fotos") } else { Text("Keine gemeinsamen Fotos") }
                            circleText(people, network)
                        }
                        .font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    if shared > 0 {
                        Button { page = people.count == 1 ? .person(people[0].id) : .photos(people.map(\.id)) } label: {
                            Text(people.count == 1 ? "Fotos ansehen" : "Ansehen").font(.brand(15, .semibold)).fixedSize().padding(.horizontal, 14).frame(minHeight: 44).background(Theme.pale, in: .capsule).contentShape(.capsule)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Fotos ansehen")
                        .accessibilityIdentifier("people-map-photos")
                    }
                }
                IconButton(icon: "xmark", label: "Auswahl aufheben") { choose(nil) }
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            .padding(.leading, 16)
            .padding(.trailing, 4)
            .padding(.vertical, 8)
            Line()
        }
        .background(Theme.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("people-map-choice")
    }

    @ViewBuilder
    private func circleText(_ people: [PeopleNetwork.Person], _ network: PeopleNetwork) -> some View {
        if people.count == 1 {
            let friends = friends(of: people[0].id, network)
            if !friends.isEmpty { Text("Im Kreis mit \(friends.formatted(.list(type: .and)))").lineLimit(2) }
        } else if people.count == 2, layout?.circles.contains(where: { $0.contains(people[0].id) && $0.contains(people[1].id) }) == true {
            Text("Im selben Kreis")
        }
    }
}

struct PeopleFace: View {
    let id: String
    let side: CGFloat
    let source: PeopleMapSource
    @State private var image: UIImage?

    var body: some View {
        Theme.pale
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill().accessibilityIgnoresInvertColors() } }
            .frame(width: side, height: side)
            .clipShape(.circle)
            .overlay { Circle().strokeBorder(Theme.background, lineWidth: 1.5) }
            .accessibilityHidden(true)
            .task(id: id) { image = await source.image(id, 160) }
    }
}
