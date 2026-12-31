import PhotoClient
import Photos
import SwiftUI

/// What can be done with one or several photos. Shared by the grid and the single photo view.
@Observable
final class PhotoActions {
    enum Panel: Identifiable {
        case share([URL])
        case album([PhotoItem])
        /// Something that needs the password again.
        case confirm(then: () async throws -> Void)

        var id: String {
            switch self {
            case .share: "share"
            case .album: "album"
            case .confirm: "confirm"
            }
        }
    }

    var panel: Panel?
    var errorMessage: String?
    /// Set when only some files could be freed from their location, so sharing the rest is a choice.
    var incomplete: ShareExport.Result?
    /// Files that did not get into a shared album.
    var leftOut: Int?
    /// Makes unlocked photos out of locked ones, as soon as the person agrees.
    var unlockedCopy: UnlockedCopy?
    private(set) var isPreparing = false
    /// Photos to delete, while the person decides where.
    var deletion: Deletion?
    @ObservationIgnored private var onAdded: () -> Void = {}
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var isLooking = false

    func share(_ items: [PhotoItem]) {
        guard !items.isEmpty else { return }
        isPreparing = true
        exportTask = Task {
            defer { isPreparing = false }
            do {
                let result = try await ShareExport.files(for: items)
                if Task.isCancelled { return ShareExport.removeOldFiles() }
                if result.urls.isEmpty {
                    errorMessage = result.heldBack == 1
                        ? LibraryError.locationNotRemovable.localizedDescription
                        : String(localized: "Der Aufnahmeort ließ sich nicht sicher entfernen. Deshalb werden die Dateien nicht geteilt.")
                } else if result.heldBack > 0 {
                    incomplete = result
                } else {
                    panel = .share(result.urls)
                }
            } catch is CancellationError {
            } catch {
                errorMessage = ErrorText.text(error)
            }
        }
    }

    func cancelExport() { exportTask?.cancel() }

    func chooseAlbum(for items: [PhotoItem], then done: @escaping () -> Void = {}) {
        onAdded = done
        panel = .album(items)
    }

    func added(to album: String, _ result: Account.AddResult, undo: Receipts.Undo?) {
        if result.leftOut > 0 { leftOut = result.leftOut }
        show(result.added == .now ? String(localized: "Zu „\(album)“ hinzugefügt") : String(localized: "Kommt in „\(album)“, sobald das Album wieder Neues annimmt"), undo: undo)
        onAdded()
    }

    func show(_ text: String, undo: Receipts.Undo? = nil) { Receipts.shared.show(text, undo: undo) }

    func toggleFavorite(_ items: [PhotoItem]) {
        let makeFavorite = items.contains { !$0.isFavorite }
        run { [self] in
            let undo = try await Undoing.setFavorite(items, makeFavorite)
            // For one photo the heart itself shows it and takes it back.
            if items.count > 1 { show(makeFavorite ? String(localized: "\(items.count) Fotos zu den Favoriten") : String(localized: "\(items.count) Fotos aus den Favoriten"), undo: undo) }
        }
    }

    // MARK: Deleting

    struct Deletion {
        let items: [PhotoItem]
        let done: () -> Void

        /// A burst goes as a whole, like in the Photos app.
        let assets: [PHAsset]
        let files: [String]
        /// Something that is only on this device would be gone after 30 days.
        let hasUnsaved: Bool
        var isOnlyInBackup: Bool { assets.isEmpty }
        var isOnlyHere: Bool { files.isEmpty }

        init(_ items: [PhotoItem], _ account: Account, done: @escaping () -> Void) async {
            (self.items, self.done) = (items, done)
            assets = items.compactMap(\.asset).flatMap { $0.representsBurst ? Bursts.shots(of: $0) : [$0] }
            files = Array(Set(items.compactMap(account.fileID) + account.files(of: assets)))
            hasUnsaved = if files.isEmpty { true } else { await !account.hasEverything(of: assets) }
        }
    }

    /// Without an account iOS asks, that is enough. With one the person has to know what happens to the backup.
    func delete(_ items: [PhotoItem], then done: @escaping () -> Void = {}) {
        guard !isLooking else { return }
        isLooking = true
        exportTask = Task {
            // Only a large selection takes long enough to be worth a sign.
            let sign = Task {
                try await Task.sleep(for: .milliseconds(400))
                isPreparing = true
            }
            let deletion = await Deletion(items, .shared, done: done)
            sign.cancel()
            (isPreparing, isLooking) = (false, false)
            guard !Task.isCancelled else { return }
            if deletion.isOnlyInBackup || Account.shared.isSignedIn { self.deletion = deletion } else { deleteHere(deletion) }
        }
    }

    func trash(_ deletion: Deletion) {
        run { [self] in
            let undo = try await Undoing.trash(deletion.files)
            MemoryPictures.remove(deletion.items)
            show(String(localized: "In den Papierkorb gelegt"), undo: undo)
            deletion.done()
        }
    }

    /// Only the person can bring something back in the Photos app, no other app may.
    private func showWhereItIs() { show(String(localized: "Gelöscht. In Apples Fotos-App findest du es noch 30 Tage unter „Zuletzt gelöscht“.")) }

    func deleteHere(_ deletion: Deletion) {
        run { [self] in
            guard try await LibraryEdits.delete(deletion.assets) else { return }
            MemoryPictures.remove(deletion.items)
            if deletion.isOnlyHere || deletion.hasUnsaved { showWhereItIs() } else { show(String(localized: "Von diesem Gerät gelöscht. In der Sicherung bleibt alles.")) }
            deletion.done()
        }
    }

    func deleteEverywhere(_ deletion: Deletion) {
        let files = deletion.files
        run { [self] in
            // Cancelling the question of iOS cancels everything.
            guard try await LibraryEdits.delete(deletion.assets) else { return }
            showWhereItIs()
            try await Account.shared.trash(files)
            MemoryPictures.remove(deletion.items)
            deletion.done()
        }
    }

    // MARK: Backup

    func setArchived(_ items: [PhotoItem], _ isArchived: Bool, then done: @escaping () -> Void = {}) {
        let files = items.compactMap(Account.shared.fileID)
        run { [self] in
            let undo = try await Undoing.setArchived(files, isArchived)
            if isArchived { MemoryPictures.remove(items) }
            show(isArchived ? String(localized: "Ins Archiv gelegt") : String(localized: "Wieder unter „Fotos“"), undo: undo)
            done()
        }
    }

    func restore(_ items: [PhotoItem], then done: @escaping () -> Void = {}) {
        let files = items.compactMap(Account.shared.fileID)
        run { [self] in
            let kept = try await Account.shared.restore(files)
            show(kept == 0 ? String(localized: "Wiederhergestellt") : String(localized: "\(kept) davon sind schon wieder gesichert und bleiben im Papierkorb."))
            done()
        }
    }

    func deleteForever(_ items: [PhotoItem], then done: @escaping () -> Void = {}) {
        let files = items.compactMap(Account.shared.fileID)
        run {
            try await Account.shared.deleteForever(files)
            done()
        }
    }

    /// The own copy with everything that belongs to it, also the place.
    func saveToLibrary(_ items: [PhotoItem], then done: @escaping () -> Void = {}) {
        let photos = items.compactMap(\.backup)
        guard !photos.isEmpty else { return }
        let locked = items.count { $0.backup != nil && $0.isLocked }
        if locked > 0 { unlockedCopy = UnlockedCopy(count: locked) { [self] in save(photos, then: done) } } else { save(photos, then: done) }
    }

    private func save(_ photos: [BackupPhoto], then done: @escaping () -> Void) {
        isPreparing = true
        exportTask = Task {
            defer { isPreparing = false }
            do {
                for photo in photos { try await LibraryExport.save(photo) }
                show(String(localized: "In Fotos gesichert"))
                done()
            } catch is CancellationError {
            } catch {
                errorMessage = ErrorText.text(error)
            }
        }
    }

    func saveAgain(_ asset: PHAsset) {
        run { [self] in
            try await Account.shared.restoreBackup(of: asset)
            show(String(localized: "Wird wieder gesichert"))
        }
    }

    func removeFromAlbum(_ items: [PhotoItem], _ album: Album, then done: @escaping () -> Void = {}) {
        run { [self] in
            let undo = try await Undoing.remove(items, from: album)
            show(String(localized: "Aus „\(album.title)“ entfernt"), undo: undo)
            done()
        }
    }

    func run(_ work: @escaping () async throws -> Void) {
        Receipts.shared.clear()
        Task {
            do { try await work() } catch ClientError.RecentLoginRequired {
                panel = .confirm(then: work)
            } catch {
                errorMessage = ErrorText.text(error)
            }
        }
    }
}

/// What was agreed to is a new photo, and the lock belongs to the album of the old one.
struct UnlockedCopy {
    let count: Int
    let save: () -> Void
}

extension PhotoItem {
    var isLocked: Bool { LockedAlbums.shared.photos.contains(id) }
}

extension View {
    func asksForUnlockedCopy(_ copy: Binding<UnlockedCopy?>) -> some View {
        alert("Ohne Sperre sichern?", isPresented: Binding(get: { copy.wrappedValue != nil }, set: { if !$0 { copy.wrappedValue = nil } }), presenting: copy.wrappedValue) { copy in
            Button("Sichern", action: copy.save)
            Button("Abbrechen", role: .cancel) {}
        } message: { copy in
            copy.count == 1 ? Text("Das neue Foto ist nicht gesperrt. Es liegt danach in der Mediathek dieses Geräts und ist auch in Apples Fotos-App zu sehen.") : Text("Die neuen Fotos sind nicht gesperrt. Sie liegen danach in der Mediathek dieses Geräts und sind auch in Apples Fotos-App zu sehen.")
        }
    }
}

private struct PhotoActionsModifier: ViewModifier {
    @Bindable var actions: PhotoActions

    func body(content: Content) -> some View {
        content
            .alert(
                "Nicht alles kann geteilt werden",
                isPresented: Binding(get: { actions.incomplete != nil }, set: { if !$0 { actions.incomplete = nil } }),
                presenting: actions.incomplete
            ) { result in
                Button("Übrige teilen") { actions.panel = .share(result.urls) }
                Button("Abbrechen", role: .cancel) { ShareExport.removeOldFiles() }
            } message: { result in
                Text("Bei \(result.heldBack) Dateien ließ sich der Aufnahmeort nicht sicher entfernen. Sie bleiben hier.")
            }
            .sheet(item: $actions.panel.only { $0.id == "share" }, onDismiss: ShareExport.removeOldFiles) { panel in
                if case .share(let urls) = panel { ShareSheet(urls: urls).ignoresSafeArea().presentationDetents([.medium, .large]) }
            }
            .fullPage(item: $actions.panel.only { $0.id == "album" }) { panel in
                if case .album(let items) = panel { AlbumPicker(items: items, onAdded: actions.added) }
            }
            .card(item: $actions.panel.only { $0.id == "confirm" }) { panel in
                if case .confirm(let work) = panel { ConfirmCard { actions.run(work) } }
            }
            .alert(
                "Das hat nicht geklappt",
                isPresented: Binding(get: { actions.errorMessage != nil }, set: { if !$0 { actions.errorMessage = nil } }),
                presenting: actions.errorMessage
            ) { _ in Button("OK", role: .cancel) {} } message: { Text($0) }
            .alert(
                "Nicht alles wird geteilt",
                isPresented: Binding(get: { actions.leftOut != nil }, set: { if !$0 { actions.leftOut = nil } }),
                presenting: actions.leftOut
            ) { _ in Button("OK", role: .cancel) {} } message: { Text("Bei \($0) Dateien ließ sich der Aufnahmeort nicht sicher entfernen. Sie kommen nicht in das geteilte Album und bleiben in deiner Sicherung.") }
            .alert(
                "In den Papierkorb legen?",
                isPresented: Binding(get: { actions.deletion?.isOnlyInBackup == true }, set: { if !$0 { actions.deletion = nil } }),
                presenting: actions.deletion
            ) { deletion in
                Button("In den Papierkorb legen", role: .destructive) { actions.trash(deletion) }
                Button("Abbrechen", role: .cancel) {}
            } message: { _ in Text("Im Papierkorb bleibt es 30 Tage und lässt sich wiederherstellen. Danach ist es endgültig gelöscht.") }
            .alert(
                "Wo soll gelöscht werden?",
                isPresented: Binding(get: { actions.deletion?.isOnlyInBackup == false }, set: { if !$0 { actions.deletion = nil } }),
                presenting: actions.deletion
            ) { deletion in
                if deletion.isOnlyHere {
                    Button("Auf diesem Gerät löschen", role: .destructive) { actions.deleteHere(deletion) }
                } else {
                    Button("Nur auf diesem Gerät löschen") { actions.deleteHere(deletion) }
                    Button("Hier und in der Sicherung löschen", role: .destructive) { actions.deleteEverywhere(deletion) }
                }
                Button("Abbrechen", role: .cancel) {}
            } message: { deletion in
                if deletion.isOnlyHere {
                    Text("Nicht in deiner Sicherung. Nach 30 Tagen in „Zuletzt gelöscht“ ist es endgültig weg.")
                } else if deletion.hasUnsaved {
                    Text("Nicht alles davon ist vollständig gesichert. Was in der Sicherung fehlt, ist nach 30 Tagen in „Zuletzt gelöscht“ endgültig weg.")
                } else {
                    Text("In der Sicherung kommt es für 30 Tage in den Papierkorb.")
                }
            }
            .asksForUnlockedCopy($actions.unlockedCopy)
            .overlay {
                if actions.isPreparing {
                    VStack(spacing: 14) {
                        ProgressView()
                        Text("Wird vorbereitet").font(.brand(16, .medium))
                        Button { actions.cancelExport() } label: { Text("Abbrechen").font(.brand(16, .semibold)).frame(minWidth: 120, minHeight: 44).contentShape(.rect) }
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 22)
                    .padding(.bottom, 8)
                    .background(Theme.sheet, in: .rect(cornerRadius: 20))
                    .shadow(color: .black.opacity(0.2), radius: 20)
                    .accessibilityAddTraits(.isModal)
                }
            }
    }
}

extension View {
    func photoActions(_ actions: PhotoActions) -> some View { modifier(PhotoActionsModifier(actions: actions)) }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct ActionBar: View {
    struct Item: Identifiable {
        let icon: String
        let label: LocalizedStringKey
        let id: String
        var isOn = false
        /// Keeps its place, so that no other button moves there.
        var isDisabled = false
        let action: () -> Void
    }

    let items: [Item]
    var isDisabled = false

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(items) { item in
                Button(action: item.action) {
                    VStack(spacing: 4) {
                        Image(systemName: item.icon).font(.system(size: 20, weight: .medium)).frame(height: 26)
                        Text(item.label).font(.brand(12, .medium, relativeTo: .caption)).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(item.isDisabled)
                .opacity(item.isDisabled ? 0.4 : 1)
                .accessibilityIdentifier(item.id)
                .accessibilityAddTraits(item.isOn ? .isSelected : [])
                .accessibilityShowsLargeContentViewer { Label(item.label, systemImage: item.icon) }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 8)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.4 : 1)
    }
}
