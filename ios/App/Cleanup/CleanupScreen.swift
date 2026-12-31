import SwiftUI

/// Three kinds of photos that take room, each on a page of its own.
struct CleanupScreen: View {
    @Environment(PhotoLibrary.self) private var library
    @Environment(PhotoIndex.self) private var index
    @State private var finder = CleanupFinder()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Hint("Hier steht, was Platz braucht und was du vielleicht nicht mehr brauchst. Gelöscht wird nur, was du auswählst. Favoriten sind nie dabei.").padding(16)
                ForEach(Cleanup.Kind.allCases, id: \.self) { kind in
                    NavigationLink(value: kind) { DetailRow(icon: kind.icon, title: Text(kind.title), detail: detail(kind)) }
                        .accessibilityIdentifier("cleanup-\(kind.rawValue)")
                    Line()
                }
                Hint("Der Platz wird frei, wenn die Fotos nach 30 Tagen aus „Zuletzt gelöscht“ verschwinden oder du sie dort vorher löschst. Liegt ein Original nur in iCloud, wird der Platz dort frei.").padding(16)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .pageTop("Aufräumen")
        .background(Theme.background.ignoresSafeArea())
        .navigationDestination(for: Cleanup.Kind.self) { CleanupList(kind: $0, finder: finder) }
        .task(id: "\(library.revision) \(index.isFinished) \(index.status == .done)") { await finder.find(in: library) }
    }

    private func detail(_ kind: Cleanup.Kind) -> Text {
        if kind == .blurred, !index.isOn { return Text("„Inhalte erkennen“ ist aus") }
        guard let found = finder.found[kind] else { return Text("Wird gesucht") }
        if found.items.isEmpty { return found.isMeasured ? Text("Nichts gefunden") : Text("Wird gesucht") }
        let sum = found.sum(found.items.map(\.id))
        let size = sum.bytes.formatted(.byteCount(style: .file))
        let count = kind == .videos ? Text("\(found.items.count) Videos") : Text("\(found.items.count) Fotos")
        return sum.bytes == 0 ? count : sum.isComplete && found.isMeasured ? Text("\(count), \(size)") : Text("\(count), mindestens \(size)")
    }
}

extension Cleanup.Kind {
    var title: LocalizedStringKey {
        switch self {
        case .videos: "Große Videos"
        case .blurred: "Unscharfe Bilder"
        case .screenshots: "Alte Bildschirmfotos"
        }
    }

    var icon: String {
        switch self {
        case .videos: "video"
        case .blurred: "camera.metering.none"
        case .screenshots: "iphone"
        }
    }
}

struct CleanupList: View {
    let kind: Cleanup.Kind
    let finder: CleanupFinder
    @Environment(PhotoLibrary.self) private var library
    @Environment(PhotoIndex.self) private var index
    @Environment(\.dynamicTypeSize) private var typeSize
    /// In the order of the screen.
    @State private var items: [PhotoItem] = []
    @State private var selection: Set<String> = []
    @State private var opened: Opened?
    @State private var actions = PhotoActions()

    private struct Opened: Identifiable {
        let list: PhotoList
        let id: String
    }

    private var found: CleanupFinder.Found { finder.found[kind] ?? .init() }
    private var chosen: [PhotoItem] { items.filter { selection.contains($0.id) } }

    private struct Shown: Equatable { let items: [PhotoItem]; let isMeasured: Bool }

    var body: some View {
        content
            .pageTop(kind.title, buttons: { chooseAll.opacity(items.isEmpty ? 0 : 1).disabled(items.isEmpty).accessibilityHidden(items.isEmpty) })
            .background(Theme.background.ignoresSafeArea())
            .fullScreenCover(item: $opened) { PhotoPager(list: $0.list, startID: $0.id, album: nil) }
            .photoActions(actions)
            .onChange(of: Shown(items: found.items, isMeasured: found.isMeasured), initial: true) { arrange() }
    }

    private var chooseAll: some View {
        let hasAll = !items.isEmpty && chosen.count == items.count
        return Button { selection = hasAll ? [] : Set(items.map(\.id)) } label: {
            // Always as wide as the longer one, or the title would move.
            ZStack(alignment: .trailing) {
                Text("Nichts").opacity(hasAll ? 1 : 0).accessibilityHidden(!hasAll)
                Text("Alle").opacity(hasAll ? 0 : 1).accessibilityHidden(hasAll)
            }
            .font(.brand(16, .semibold))
            .lineLimit(1)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .accessibilityLabel(hasAll ? "Nichts auswählen" : "Alle auswählen")
        .accessibilityIdentifier("cleanup-all")
    }

    /// The right order comes when all sizes are known, but never while somebody chooses.
    private func arrange() {
        let new = found.items
        // What is gone or has become a favorite meanwhile must not stay chosen unseen.
        selection.formIntersection(new.map(\.id))
        guard !items.isEmpty, !selection.isEmpty || !found.isMeasured else { return items = new }
        let byID = Dictionary(new.map { ($0.id, $0) }) { first, _ in first }
        items = Cleanup.settled(new.map(\.id), after: items.map(\.id)).compactMap { byID[$0] }
    }

    @ViewBuilder
    private var content: some View {
        if kind == .blurred, !index.isOn {
            VStack(alignment: .leading, spacing: 0) {
                Hint("Unscharfe Bilder findet die App beim Durchsehen deiner Fotos. Das macht sie nur auf diesem Gerät und nur, wenn du es einschaltest.").padding(16)
                IndexToggle()
                Spacer()
            }
        } else if items.isEmpty {
            if found.isMeasured {
                ScrollView {
                    VStack(spacing: 24) {
                        EmptyMessage(icon: "checkmark.circle", title: "Nichts gefunden", message: empty)
                        if kind == .blurred { IndexProgress() }
                    }
                    .padding(.vertical, 80)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(spacing: 16) {
                    ProgressView()
                    Text("Wird gesucht").font(.brand(16)).foregroundStyle(Theme.muted)
                }
                .accessibilityElement(children: .combine)
            }
        } else { grid }
    }

    private var empty: LocalizedStringKey {
        switch kind {
        case .videos: found.unknown > 0 ? "Bei \(found.unknown) Videos nennt iOS die Größe nicht, weil sie nur in iCloud liegen." : "Kein Video ist größer als 50 MB."
        case .blurred: "Bisher ist kein Bild deutlich unscharf."
        case .screenshots: "Kein Bildschirmfoto ist älter als 30 Tage."
        }
    }

    private var hint: LocalizedStringKey {
        switch kind {
        case .videos: "Alle ab 50 MB, die größten zuerst."
        case .blurred: "Bilder, auf denen nichts scharf ist. Hochformat mit weichem Hintergrund gehört nicht dazu. Sieh sie dir vor dem Löschen an."
        case .screenshots: "Älter als 30 Tage. Schau nach, ob ein Beleg oder eine Fahrkarte dabei ist."
        }
    }

    private var grid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Hint(hint).padding(.horizontal, 16).padding(.top, 12)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 150 : 104, maximum: 220), spacing: 8, alignment: .top)], spacing: 12) {
                    ForEach(items) { item in
                        ChoiceTile(item: item, note: found.bytes[item.id]?.formatted(.byteCount(style: .file)) ?? " ", isChosen: selection.contains(item.id)) { open(item) } choose: {
                            if selection.remove(item.id) == nil { selection.insert(item.id) }
                        }
                    }
                }
                .padding(.horizontal, 16)
                // Below the photos, because both come and go.
                if kind == .videos, found.unknown > 0 { Hint("Bei \(found.unknown) Videos nennt iOS die Größe nicht, weil sie nur in iCloud liegen.").padding(.horizontal, 16) }
                if kind == .blurred { IndexProgress() }
                if typeSize.isAccessibilitySize { deleteButton }
            }
            .padding(.bottom, 16)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { if !typeSize.isAccessibilitySize { deleteButton } }
    }

    private var deleteButton: some View {
        let sum = found.sum(selection)
        let size = sum.bytes.formatted(.byteCount(style: .file))
        return Button { actions.delete(chosen) { selection = [] } } label: {
            Group {
                if selection.isEmpty { Text("Nichts ausgewählt") } else if sum.bytes == 0 { Text("\(selection.count) löschen") } else { sum.isComplete ? Text("\(selection.count) löschen, \(size)") : Text("\(selection.count) löschen, mindestens \(size)") }
            }
            .monospacedDigit()
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(selection.isEmpty)
        .accessibilityIdentifier("cleanup-delete")
        .padding(16)
        .background(Theme.background)
    }

    private func open(_ item: PhotoItem) {
        Task { opened = Opened(list: await library.list(.items(ids: items.map(\.id))), id: item.id) }
    }
}
