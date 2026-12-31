import SwiftUI

/// Photos of this day in earlier years, as one line above the newest photos.
struct TodayMemory: Equatable {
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
        // The photo the look back starts with.
        return TodayMemory(cover: list.item(at: (list.days.first?.range.upperBound ?? 1) - 1), count: list.count, years: years)
    }
}

struct MemoryRow: View {
    let memory: TodayMemory
    let open: () -> Void
    let hide: () -> Void

    var body: some View {
        SuggestionRow(cover: memory.cover, title: memory.title, detail: "\(memory.count) Fotos", hideLabel: "Heute ausblenden", id: "memory", open: open, hide: hide)
    }
}

/// What stands above the newest photos, never more than one thing. The photos wait for it only for a moment.
/// What is found later is for the next opening, so nothing moves under a finger.
struct TopLine {
    enum Entry { case trip(Trip), memory(TodayMemory, day: String) }

    static let patience = Duration.milliseconds(300)

    private(set) var shown: Entry?
    /// The photos can appear.
    private(set) var isReady = false
    private var takesNew = true
    private var trip: Trip?
    private var memory: (found: TodayMemory, day: String)?
    private var hasTrip = false
    private var hasMemory = false

    mutating func found(_ new: Trip?) {
        (trip, hasTrip) = (new, true)
        if case .trip(let old) = shown, new == nil || new?.id == old.id { shown = new.map(Entry.trip) }
        settle()
    }

    mutating func found(_ new: TodayMemory?, day: String) {
        (memory, hasMemory) = (new.map { ($0, day) }, true)
        if case .memory(_, let shownDay) = shown {
            // Yesterday's line stays until the next opening.
            if let new { shown = .memory(new, day: day) } else if shownDay == day { shown = nil }
        }
        settle()
    }

    /// A setting has changed, the page for that covers the photos.
    mutating func startOver() { takesNew = true }

    mutating func stopWaiting() { if takesNew { choose() } }

    /// Nobody sees the photos now, so what was found in the meantime can take its place.
    mutating func leave() { if isReady { choose() } }

    mutating func close() {
        switch shown {
        case .trip: trip = nil
        case .memory: memory = nil
        case nil: break
        }
        shown = nil
    }

    private mutating func settle() { if takesNew, hasTrip, hasMemory { choose() } }

    private mutating func choose() {
        (takesNew, isReady) = (false, true)
        // A trip is the rarer of both.
        shown = trip.map(Entry.trip) ?? memory.map { .memory($0.found, day: $0.day) }
    }
}

/// One quiet line above the newest photos, with a way to be rid of it.
struct SuggestionRow: View {
    let cover: PhotoItem?
    let title: String
    let detail: LocalizedStringKey
    let hideLabel: LocalizedStringKey
    let id: String
    let open: () -> Void
    let hide: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: open) {
                HStack(spacing: 12) {
                    Thumbnail(item: cover, pixels: 200).frame(width: 52, height: 52).clipShape(.rect(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title).font(.brand(16, .semibold)).multilineTextAlignment(.leading)
                        Text(detail).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(id)
            Button(action: hide) { Image(systemName: "xmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.muted).frame(width: 44, height: 44).contentShape(.rect) }
                .buttonStyle(.plain)
                .accessibilityLabel(hideLabel)
                .accessibilityIdentifier("hide-\(id)")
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

struct MemoryPage: View {
    @AppStorage(MemoryPictures.overviewKey) private var isInOverview = true
    @AppStorage(MemoryPictures.widgetKey) private var isInWidget = true
    @AppStorage("memoryHiddenOn") private var hiddenOn = ""
    @AppStorage(Trip.settingKey) private var suggestsTrips = true
    @Environment(PhotoLibrary.self) private var library

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Hint("Fotos von heute aus früheren Jahren.").padding(.horizontal, 16).padding(.bottom, 6)
            toggle("In der Übersicht", $isInOverview)
            Line()
            toggle("Im Widget", $isInWidget)
            Hint("Für das Widget legt die App verkleinerte Bilder der nächsten zwei Wochen ab. Schaltest du es aus, werden sie gelöscht.").padding(16)
            toggle("Reisealben vorschlagen", $suggestsTrips)
            Hint("Nach ein paar Tagen weit weg von deinen üblichen Orten schlägt die App ein Album vor. Das erkennt nur dieses Gerät.").padding(.horizontal, 16).padding(.top, 10)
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
