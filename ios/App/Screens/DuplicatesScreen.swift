import Photos
import SwiftUI

/// Exactly equal photos. One of each stays, the person decides for which.
struct DuplicatesScreen: View {
    @Environment(PhotoLibrary.self) private var library
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var result: Duplicates.Result?
    @State private var progress = 0.0
    @State private var skipped: Set<String> = []
    @State private var opened: Opened?
    @State private var isWorking = false
    @State private var actions = PhotoActions()

    private struct Opened: Identifiable {
        let list: PhotoList
        let id: String
    }

    private var chosen: [Duplicates.Group] { result?.groups.filter { !skipped.contains($0.id) } ?? [] }
    private var copies: Int { chosen.reduce(0) { $0 + $1.copies.count } }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Doppelte")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: library.revision) { await find() }
            .fullScreenCover(item: $opened) { PhotoPager(list: $0.list, startID: $0.id, album: nil) }
            .photoActions(actions)
    }

    @ViewBuilder
    private var content: some View {
        if let result {
            if result.groups.isEmpty {
                EmptyMessage(icon: "checkmark.circle", title: "Keine Doppelten", message: result.unchecked > 0 ? "\(result.unchecked) Fotos liegen nur in iCloud und ließen sich nicht vergleichen." : "Jede Datei gibt es auf diesem Gerät nur einmal.")
            } else {
                groups(result)
            }
        } else {
            VStack(spacing: 16) {
                ProgressView(value: progress).tint(Theme.ink).frame(maxWidth: 240)
                Text("Dateien werden verglichen").font(.brand(16)).foregroundStyle(Theme.muted)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func groups(_ result: Duplicates.Result) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Diese Dateien sind bis aufs letzte Byte gleich. Alben und Favorit gehen auf das Foto über, das bleibt. Gelöschte Kopien liegen 30 Tage in „Zuletzt gelöscht“.")
                    if result.unchecked > 0 { Text("\(result.unchecked) Fotos liegen nur in iCloud und ließen sich nicht vergleichen.") }
                }
                .font(.brand(16)).foregroundStyle(Theme.muted).padding(16)
                ForEach(result.groups) { group in
                    row(group)
                    Line()
                }
                if typeSize.isAccessibilitySize { mergeButton }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { if !typeSize.isAccessibilitySize { mergeButton } }
    }

    private var mergeButton: some View {
        Button { merge() } label: {
            Text(isWorking ? "Bitte warten" : "\(copies) Kopien löschen").frame(maxWidth: .infinity)
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(copies == 0 || isWorking)
        .accessibilityIdentifier("merge-duplicates")
        .padding(16)
        .background(Theme.background)
    }

    private func row(_ group: Duplicates.Group) -> some View {
        let isChosen = !skipped.contains(group.id)
        return HStack(spacing: 4) {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(group.all, id: \.localIdentifier) { asset in
                        let stays = asset.localIdentifier == group.kept.localIdentifier || !isChosen
                        Button { open(asset, of: group) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Thumbnail(item: .device(asset), pixels: 300).frame(width: 96, height: 96).clipShape(.rect(cornerRadius: 12)).opacity(stays ? 1 : 0.45)
                                Text(stays ? "Bleibt" : "Kopie").font(.brand(14, stays ? .semibold : .regular, relativeTo: .footnote)).foregroundStyle(stays ? Theme.ink : Theme.muted)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(DateText.accessibilityLabel(for: .device(asset)))
                        .accessibilityValue(stays ? "Bleibt" : "Kopie")
                    }
                }
                .padding(.leading, 16)
                .padding(.vertical, 12)
            }
            .scrollIndicators(.hidden)
            Button {
                if isChosen { skipped.insert(group.id) } else { skipped.remove(group.id) }
            } label: {
                Image(systemName: isChosen ? "checkmark.circle.fill" : "circle").font(.system(size: 22)).frame(width: 44, height: 44).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.trailing, 8)
            .accessibilityLabel("Kopien löschen")
            .accessibilityAddTraits(isChosen ? .isSelected : [])
        }
    }

    private func find() async {
        let found = await Duplicates.find { value in Task { @MainActor in progress = value } }
        if !Task.isCancelled { result = found }
    }

    private func open(_ asset: PHAsset, of group: Duplicates.Group) {
        Task { opened = Opened(list: await library.list(.items(ids: group.all.map(\.localIdentifier))), id: asset.localIdentifier) }
    }

    private func merge() {
        let groups = chosen
        isWorking = true
        actions.run {
            defer { isWorking = false }
            let count = try await Duplicates.merge(groups)
            if count > 0 { actions.show(String(localized: "\(count) Kopien gelöscht")) }
        }
    }
}
