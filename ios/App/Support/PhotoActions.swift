import PhotoClient
import Photos
import SwiftUI

/// What can be done with one or several photos. Shared by the grid and the single photo view.
@Observable
final class PhotoActions {
    enum Sheet: Identifiable {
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

    var sheet: Sheet?
    var errorMessage: String?
    private(set) var notice: String?
    /// Set when only some files could be freed from their location, so sharing the rest is a choice.
    var incomplete: ShareExport.Result?
    /// Files that did not get into a shared album.
    var leftOut: Int?
    private(set) var isPreparing = false
    /// Photos to delete, while the person decides where.
    var deletion: Deletion?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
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
                    sheet = .share(result.urls)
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
        sheet = .album(items)
    }

    func added(to album: String, _ result: Account.AddResult) {
        if result.leftOut > 0 { leftOut = result.leftOut }
        show(result.added == .now ? String(localized: "Zu „\(album)“ hinzugefügt") : String(localized: "Kommt in „\(album)“, sobald das Album wieder Neues annimmt"))
        onAdded()
    }

    func show(_ text: String) {
        notice = text
        AccessibilityNotification.Announcement(text).post()
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { notice = nil }
        }
    }

    func toggleFavorite(_ items: [PhotoItem]) {
        let makeFavorite = items.contains { !$0.isFavorite }
        run {
            let files = items.compactMap(\.backup?.fileID)
            if !files.isEmpty { try await Account.shared.setFavorite(files, makeFavorite) }
            let assets = items.compactMap(\.asset)
            if !assets.isEmpty { try await LibraryEdits.setFavorite(makeFavorite, for: assets) }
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
            if Account.shared.isSignedIn { self.deletion = deletion } else { deleteHere(deletion) }
        }
    }

    func deleteHere(_ deletion: Deletion) {
        run {
            guard try await LibraryEdits.delete(deletion.assets) else { return }
            MemoryPictures.remove(deletion.items)
            deletion.done()
        }
    }

    func deleteEverywhere(_ deletion: Deletion) {
        let files = deletion.files
        run {
            // Cancelling the question of iOS cancels everything.
            if !deletion.assets.isEmpty { guard try await LibraryEdits.delete(deletion.assets) else { return } }
            try await Account.shared.trash(files)
            MemoryPictures.remove(deletion.items)
            deletion.done()
        }
    }

    // MARK: Backup

    func setArchived(_ items: [PhotoItem], _ isArchived: Bool, then done: @escaping () -> Void = {}) {
        let files = items.compactMap(Account.shared.fileID)
        run { [self] in
            try await Account.shared.setArchived(files, isArchived)
            if isArchived { MemoryPictures.remove(items) }
            show(isArchived ? String(localized: "Ins Archiv gelegt") : String(localized: "Wieder unter „Fotos“"))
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

    func run(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work() } catch ClientError.RecentLoginRequired {
                sheet = .confirm(then: work)
            } catch {
                errorMessage = ErrorText.text(error)
            }
        }
    }
}

private struct PhotoActionsModifier: ViewModifier {
    @Bindable var actions: PhotoActions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .alert(
                "Nicht alles kann geteilt werden",
                isPresented: Binding(get: { actions.incomplete != nil }, set: { if !$0 { actions.incomplete = nil } }),
                presenting: actions.incomplete
            ) { result in
                Button("Übrige teilen") { actions.sheet = .share(result.urls) }
                Button("Abbrechen", role: .cancel) { ShareExport.removeOldFiles() }
            } message: { result in
                Text("Bei \(result.heldBack) Dateien ließ sich der Aufnahmeort nicht sicher entfernen. Sie bleiben hier.")
            }
            .sheet(item: $actions.sheet, onDismiss: ShareExport.removeOldFiles) { sheet in
                switch sheet {
                case .share(let urls): ShareSheet(urls: urls).ignoresSafeArea().presentationDetents([.medium, .large])
                case .album(let items): AlbumPicker(items: items, onAdded: actions.added)
                case .confirm(let work): ConfirmSheet { actions.run(work) }
                }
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
            .confirmationDialog(
                "Wo soll gelöscht werden?",
                isPresented: Binding(get: { actions.deletion != nil }, set: { if !$0 { actions.deletion = nil } }),
                titleVisibility: .visible, presenting: actions.deletion
            ) { deletion in
                if deletion.isOnlyInBackup {
                    Button("In den Papierkorb legen", role: .destructive) { actions.deleteEverywhere(deletion) }
                } else if deletion.isOnlyHere {
                    Button("Auf diesem Gerät löschen", role: .destructive) { actions.deleteHere(deletion) }
                } else {
                    Button("Nur auf diesem Gerät löschen") { actions.deleteHere(deletion) }
                    Button("Hier und in der Sicherung löschen", role: .destructive) { actions.deleteEverywhere(deletion) }
                }
                Button("Abbrechen", role: .cancel) {}
            } message: { deletion in
                if deletion.isOnlyInBackup {
                    Text("Nur noch in deiner Sicherung. Dort bleibt es 30 Tage im Papierkorb und ist dann endgültig weg.")
                } else if deletion.isOnlyHere {
                    Text("Nicht in deiner Sicherung. Nach 30 Tagen in „Zuletzt gelöscht“ ist es endgültig weg.")
                } else if deletion.hasUnsaved {
                    Text("Nicht alles davon ist vollständig gesichert. Was in der Sicherung fehlt, ist nach 30 Tagen in „Zuletzt gelöscht“ endgültig weg.")
                } else {
                    Text("In der Sicherung kommt es für 30 Tage in den Papierkorb.")
                }
            }
            .overlay(alignment: .bottom) {
                if let notice = actions.notice {
                    Text(notice)
                        .font(.brand(15, .semibold))
                        .foregroundStyle(Theme.background)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(Theme.ink, in: .rect(cornerRadius: 22))
                        .padding(.horizontal, 24)
                        .padding(.bottom, 130)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: actions.notice)
            .overlay {
                if actions.isPreparing {
                    VStack(spacing: 14) {
                        ProgressView()
                        Text("Wird vorbereitet").font(.brand(16, .medium))
                        Button("Abbrechen") { actions.cancelExport() }.font(.brand(16, .semibold)).frame(minHeight: 44)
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
