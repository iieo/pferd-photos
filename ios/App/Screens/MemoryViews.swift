import SwiftUI

/// Photos of this day in earlier years, as one line above the newest photos.
struct TodayMemory: Equatable {
    let source: PhotoSource
    let cover: PhotoItem
    let count: Int
    let years: [Int]

    var title: String { years.count == 1 ? String(localized: "Vor \(years[0]) Jahren") : String(localized: "An diesem Tag") }

    static func load(_ library: PhotoLibrary) async -> TodayMemory? {
        let ranges = Memories.ranges(today: .now, years: library.years(until: .now), calendar: .current)
        guard library.timeline != nil, !ranges.isEmpty else { return nil }
        let source = PhotoSource.search(SearchQuery(dates: ranges.map(\.range), leavesOutArchive: true))
        let list = await library.list(source)
        guard list.count > 0 else { return nil }
        let years = ranges.filter { range in list.days.contains { $0.start.map(range.range.contains) == true } }.map(\.yearsAgo)
        return TodayMemory(source: source, cover: list.item(at: 0), count: list.count, years: years)
    }
}

struct MemoryRow: View {
    let memory: TodayMemory
    let open: () -> Void
    let hide: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: open) {
                HStack(spacing: 12) {
                    Thumbnail(item: memory.cover, pixels: 200).frame(width: 52, height: 52).clipShape(.rect(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(memory.title).font(.brand(16, .semibold))
                        Text("\(memory.count) Fotos").font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("memory")
            Button(action: hide) { Image(systemName: "xmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.muted).frame(width: 44, height: 44).contentShape(.rect) }
                .buttonStyle(.plain)
                .accessibilityLabel("Heute ausblenden")
                .accessibilityIdentifier("hide-memory")
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .padding(.leading, 10)
        .padding(.vertical, 10)
        .padding(.trailing, 4)
        .background(Theme.pale, in: .rect(cornerRadius: 18))
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .foregroundStyle(Theme.ink)
    }
}

/// All photos of this day in earlier years, from the overview or from the widget.
struct MemoryScreen: View {
    let source: PhotoSource
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            PhotoListScreen(source: source, title: title, close: { dismiss() })
        }
        .tint(Theme.ink)
        .foregroundStyle(Theme.ink)
    }
}

struct MemoryPage: View {
    @AppStorage(MemoryPictures.overviewKey) private var isInOverview = true
    @AppStorage(MemoryPictures.widgetKey) private var isInWidget = true
    @AppStorage("memoryHiddenOn") private var hiddenOn = ""
    @Environment(PhotoLibrary.self) private var library

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Hint("Fotos von heute aus früheren Jahren.").padding(.horizontal, 16).padding(.bottom, 6)
            toggle("In der Übersicht", $isInOverview)
            Line()
            toggle("Im Widget", $isInWidget)
            Hint("Für das Widget legt die App verkleinerte Bilder der nächsten zwei Wochen ab. Schaltest du es aus, werden sie gelöscht.").padding(16)
        }
        .onChange(of: isInOverview) { hiddenOn = "" }
        .onChange(of: isInWidget) {
            if isInWidget { Task { await MemoryPictures.refresh(library) } } else { MemoryPictures.empty() }
        }
    }

    private func toggle(_ title: LocalizedStringKey, _ value: Binding<Bool>) -> some View {
        Toggle(isOn: value) { Text(title).font(.brand(16, .medium)) }
            .toggleStyle(InkToggleStyle())
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(minHeight: 50)
    }
}
