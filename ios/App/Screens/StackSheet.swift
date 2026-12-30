import SwiftUI

/// All shots behind one photo. Nothing here suggests to delete any of them.
struct StackSheet: View {
    let stack: PhotoList.Stack
    let shownID: String
    @Environment(PhotoLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var list: PhotoList?
    @State private var top = ""
    @State private var opened: Opened?

    private struct Opened: Identifiable { let id: String }

    var body: some View {
        SheetPage(title: stack.isFound ? "Ähnliche Fotos" : "Serie", isLong: true) {
            VStack(alignment: .leading, spacing: 14) {
                if let list {
                    if stack.isFound { Hint("In der Übersicht steht nur eines davon. Wähle, welches.").padding(.horizontal, 16) }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 150 : 104), spacing: 10)], spacing: 12) {
                        ForEach(0..<list.count, id: \.self) { tile(list.item(at: $0)) }
                    }
                    .padding(.horizontal, 16)
                    if stack.isFound {
                        TextButton(title: "Stapel auflösen", id: "dissolve-stack") {
                            let ids = list.items(in: 0..<list.count).map(\.id)
                            Task { await PhotoIndex.shared.dissolve(ids); dismiss() }
                        }
                        .padding(.horizontal, 16)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                }
            }
            .padding(.top, 4)
        }
        .task(id: library.revision) { list = await library.list(stack.source) }
        .onAppear { top = shownID }
        .fullScreenCover(item: $opened) { if let list { PhotoPager(list: list, startID: $0.id, album: nil) } }
    }

    private func tile(_ item: PhotoItem) -> some View {
        VStack(spacing: 0) {
            Button { opened = Opened(id: item.id) } label: {
                Thumbnail(item: item).aspectRatio(1, contentMode: .fit).clipShape(.rect(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(DateText.accessibilityLabel(for: item))
            if stack.isFound {
                Button { choose(item) } label: {
                    Image(systemName: item.id == top ? "checkmark.circle.fill" : "circle").font(.system(size: 22)).frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("In der Übersicht zeigen")
                .accessibilityAddTraits(item.id == top ? .isSelected : [])
            }
        }
    }

    private func choose(_ item: PhotoItem) {
        guard let list else { return }
        top = item.id
        let ids = list.items(in: 0..<list.count).map(\.id)
        Task { await PhotoIndex.shared.choose(item.id, of: ids) }
    }
}
