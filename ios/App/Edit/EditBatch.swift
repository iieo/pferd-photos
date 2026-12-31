import Photos
import SwiftUI

/// Puts copied light and color on several photos. iOS asks once for all of them.
@Observable
final class EditBatch {
    struct Result: Identifiable {
        let id = UUID()
        var done = 0
        var left = 0
        var isShared = false
    }

    private(set) var progress: Double?
    var result: Result?
    /// Some are in shared albums, so the person decides first.
    var question: (() -> Void)?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Finished files wait on the disk until iOS has asked.
    private static let atOnce = 20

    static func canUse(_ items: [PhotoItem]) -> Bool { EditClipboard.shared.look != nil && items.contains { !$0.isVideo && $0.isOwn } }

    func ask(_ items: [PhotoItem], then done: @escaping () -> Void) {
        Task {
            for item in items where !item.isVideo {
                if await EditSave.sharedAlbums(item) > 0 { return question = { self.start(items, then: done) } }
            }
            start(items, then: done)
        }
    }

    private func start(_ items: [PhotoItem], then done: @escaping () -> Void) {
        guard let look = EditClipboard.shared.look, progress == nil else { return }
        progress = 0
        task = Task {
            defer { progress = nil }
            var result = Result()
            var ready: [(asset: PHAsset, output: PHContentEditingOutput)] = []
            var files: [EditSource] = []
            var isStopped = false

            func finish() async {
                defer {
                    files.forEach { $0.close() }
                    (ready, files) = ([], [])
                }
                guard !ready.isEmpty else { return }
                guard !Task.isCancelled, (try? await EditSave.commit(ready)) == true else {
                    isStopped = true
                    return
                }
                result.done += ready.count
                for change in ready { if case .stillShared = await EditSave.afterwards(change.asset) { result.isShared = true } }
            }

            for (index, item) in items.enumerated() where !isStopped {
                if Task.isCancelled { break }
                progress = Double(index) / Double(items.count)
                guard !item.isVideo, await EditSource.canEdit(item), let source = try? await EditSource.open(item) else { continue }
                files.append(source)
                var recipe = source.recipe
                recipe.look = look
                if look.auto != nil, let small = try? await EditSmall(source, at: recipe.film.keyTime) { recipe.look.auto?.values = await small.automatic() }
                switch source.item {
                case .device(let asset):
                    if let output = try? await EditSave.render(recipe, source) { ready.append((asset, output)) }
                    if ready.count >= Self.atOnce { await finish() }
                case .backup:
                    guard let outcome = try? await EditSave.save(recipe, source, onProgress: { _ in }) else { continue }
                    result.done += 1
                    if case .stillShared = outcome { result.isShared = true }
                }
            }
            await finish()
            result.left = items.count - result.done
            guard !Task.isCancelled || result.done > 0 else { return }
            self.result = result
            if result.done > 0 { done() }
        }
    }

    func cancel() { task?.cancel() }
}

private struct EditBatchModifier: ViewModifier {
    @Bindable var batch: EditBatch

    func body(content: Content) -> some View {
        content
            .alert("Auch in geteilten Alben ersetzen?", isPresented: Binding(get: { batch.question != nil }, set: { if !$0 { batch.question = nil } }), presenting: batch.question) { start in
                Button("Sichern und ersetzen", action: start)
                Button("Abbrechen", role: .cancel) {}
            } message: { _ in Text("Einige dieser Fotos sind in geteilten Alben. Likes und Kommentare am alten Foto gehen dabei verloren. Wer es schon geladen hat, kann die alte Fassung behalten.") }
            .alert("Einstellungen eingesetzt", isPresented: Binding(get: { batch.result != nil }, set: { if !$0 { batch.result = nil } }), presenting: batch.result) { _ in
                Button("OK", role: .cancel) {}
            } message: { result in
                if result.isShared {
                    Text("\(result.done) Fotos geändert, \(result.left) unverändert. In geteilten Alben ist noch die alte Fassung zu sehen, bis die neue gesichert ist.")
                } else {
                    Text("\(result.done) Fotos geändert, \(result.left) unverändert.")
                }
            }
            .overlay {
                if let progress = batch.progress {
                    VStack(spacing: 14) {
                        ProgressView(value: progress).frame(width: 180)
                        Text("Fotos werden bearbeitet").font(.brand(16, .medium))
                        Button { batch.cancel() } label: { Text("Abbrechen").font(.brand(16, .semibold)).frame(minWidth: 88, minHeight: 44).contentShape(.rect) }
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 22)
                    .padding(.bottom, 8)
                    .background(Theme.sheet, in: .rect(cornerRadius: 20))
                    .shadow(color: .black.opacity(0.2), radius: 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black.opacity(0.3))
                    .accessibilityAddTraits(.isModal)
                }
            }
    }
}

extension View {
    func editBatch(_ batch: EditBatch) -> some View { modifier(EditBatchModifier(batch: batch)) }
}
