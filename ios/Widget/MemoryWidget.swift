import SwiftUI
import WidgetKit

@main
struct MemoryWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "memories", provider: Provider()) { MemoryView(moment: $0) }
            .configurationDisplayName("Rückblicke")
            .description("Ein Foto von heute aus einem früheren Jahr.")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
            .contentMarginsDisabled()
    }
}

struct Moment: TimelineEntry {
    enum Content {
        /// While the system prepares the widget.
        case nothing
        case off
        /// The app was not opened since the widget was added, or not for a long time.
        case needsApp
        case noMemory
        case photo(UIImage, yearsAgo: Int)
    }

    let date: Date
    let content: Content
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Moment { Moment(date: .now, content: .nothing) }

    func getSnapshot(in context: Context, completion: @escaping (Moment) -> Void) {
        completion(Self.moment(on: .now, MemoryShelf.load()))
    }

    /// One moment per day, always at midnight. Pictures are only loaded for today, a widget has little memory.
    func getTimeline(in context: Context, completion: @escaping (Timeline<Moment>) -> Void) {
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: .now)) ?? .now + 86400
        completion(Timeline(entries: [Self.moment(on: .now, MemoryShelf.load())], policy: .after(tomorrow)))
    }

    private static func moment(on date: Date, _ shelf: MemoryShelf?) -> Moment {
        guard let shelf, let folder = MemoryShelf.folder else { return Moment(date: date, content: .needsApp) }
        if shelf.isOff { return Moment(date: date, content: .off) }
        guard date < shelf.end else { return Moment(date: date, content: .needsApp) }
        guard let entry = shelf.entries.first(where: { Calendar.current.isDate($0.day, inSameDayAs: date) }),
              let image = UIImage(contentsOfFile: folder.appending(path: URL(filePath: entry.picture).lastPathComponent).path) else { return Moment(date: date, content: .noMemory) }
        return Moment(date: date, content: .photo(image, yearsAgo: entry.yearsAgo))
    }
}

private struct MemoryView: View {
    let moment: Moment

    var body: some View {
        Group {
            switch moment.content {
            case .nothing:
                Color.clear.accessibilityLabel("Rückblicke")
            case .off: note("Rückblicke sind ausgeschaltet")
            case .noMemory: note("Heute kein Rückblick")
            case .needsApp: note("Öffne die App für neue Rückblicke")
            case .photo(let image, let years):
                Text("Vor \(years) Jahren")
                    .font(.brand(16, .semibold, relativeTo: .subheadline))
                    .foregroundStyle(.white)
                    .padding(14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .background(LinearGradient(colors: [.clear, .clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
                    .background { Image(uiImage: image).resizable().scaledToFill().accessibilityHidden(true) }
                    .clipped()
                    // Not visible on a locked phone.
                    .privacySensitive()
            }
        }
        .containerBackground(Color(uiColor: .systemBackground), for: .widget)
        .widgetURL(MemoryShelf.link)
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.brand(15, relativeTo: .subheadline)).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
    }
}
