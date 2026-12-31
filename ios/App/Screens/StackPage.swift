import SwiftUI

/// All shots behind one photo. Nothing here suggests to delete any of them.
struct StackPage: View {
    let stack: PhotoList.Stack
    let shownID: String
    @Environment(PhotoLibrary.self) private var library
    @Environment(PanelControl.self) private var panel
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var list: PhotoList?
    @State private var top = ""
    @State private var opened: Opened?
    @State private var isComparing = false

    private struct Opened: Identifiable { let id: String }

    var body: some View {
        PanelPage(title: stack.isFound ? "Ähnliche Fotos" : "Serie") {
            VStack(alignment: .leading, spacing: 14) {
                if let list {
                    if stack.isFound { Hint("In der Übersicht steht nur eines davon. Wähle, welches.").padding(.horizontal, 16) }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 150 : 104), spacing: 10)], spacing: 12) {
                        ForEach(0..<list.count, id: \.self) { tile(list.item(at: $0)) }
                    }
                    .padding(.horizontal, 16)
                    if photos.count > 1 {
                        Button { isComparing = true } label: { Text("Vergleichen").frame(maxWidth: .infinity) }
                            .buttonStyle(PrimaryButtonStyle())
                            .padding(.horizontal, 16)
                            .accessibilityIdentifier("compare-stack")
                    }
                    if stack.isFound {
                        TextButton(title: "Stapel auflösen", id: "dissolve-stack") {
                            let ids = list.items(in: 0..<list.count).map(\.id)
                            Task {
                                let undo = await PhotoIndex.shared.dissolve(ids)
                                panel.close { Receipts.shared.show(String(localized: "Stapel aufgelöst"), undo: undo) }
                            }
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
        .fullPage(isPresented: $isComparing) { ComparePage(items: photos, top: stack.isFound ? top : nil, choose: choose) }
        .fullScreenCover(item: $opened) { if let list { PhotoPager(list: list, startID: $0.id, album: nil) } }
    }

    /// The one that is shown comes first.
    private var photos: [PhotoItem] {
        let all = list.map { $0.items(in: 0..<$0.count).filter { !$0.isVideo } } ?? []
        return all.filter { $0.id == shownID } + all.filter { $0.id != shownID }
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
