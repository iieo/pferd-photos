import Photos
import SwiftUI

/// Names an album, new or existing, and shows a failure right below the field.
struct AlbumNameForm: View {
    let button: LocalizedStringKey
    var cover: PhotoItem?
    @Binding var name: String
    var allowed: (String) -> Bool = { _ in true }
    let save: (String) async throws -> Void
    @Environment(PhotoLibrary.self) private var library
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var height
    @FocusState private var isFocused: Bool
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var atFirst: String?

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !trimmed.isEmpty && !isSaving && allowed(trimmed) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if let cover {
                    Thumbnail(item: cover, pixels: 200).frame(width: 56, height: 56).clipShape(.rect(cornerRadius: 14))
                }
                TextField("Name des Albums", text: $name, prompt: Text("Name des Albums").foregroundStyle(Theme.muted))
                    .font(.brand(17))
                    .focused($isFocused)
                    .submitLabel(.done)
                    .onSubmit(start)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 56)
                    .background(Theme.pale, in: .rect(cornerRadius: 16))
                    .accessibilityIdentifier("album-name")
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle").font(.brand(15)).foregroundStyle(Theme.danger)
            } else if allowed(trimmed), library.albums.contains(where: { $0.title.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }) {
                Text("Ein Album mit diesem Namen gibt es schon.").font(.brand(15)).foregroundStyle(Theme.muted)
            }
            Button(action: start) { Text(button).frame(maxWidth: .infinity) }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!canSave)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .holdsPanel(isSaving || !trimmed.isEmpty && name != atFirst ?? name)
        // Where the keyboard would cover most of it, the person decides when it appears.
        .onAppear {
            atFirst = name
            isFocused = height == .regular && !typeSize.isAccessibilitySize
        }
    }

    private func start() {
        guard canSave else { return }
        isSaving = true
        errorMessage = nil
        Task {
            defer { isSaving = false }
            do { try await save(trimmed) } catch {
                errorMessage = ErrorText.text(error)
                AccessibilityNotification.Announcement(ErrorText.text(error)).post()
            }
        }
    }
}

struct AlbumPlacePicker: View {
    @Binding var isInBackup: Bool

    var body: some View {
        Picker("Wo liegt das Album?", selection: $isInBackup) {
            Text("Auf diesem Gerät").tag(false)
            Text("In der Sicherung").tag(true)
        }
        .pickerStyleForChoices()
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}

struct NewAlbumCard: View {
    @Environment(Account.self) private var account
    @State private var isInBackup = false
    @Environment(PanelControl.self) private var panel
    @State private var name = ""

    var body: some View {
        CardPage(title: "Neues Album") {
            VStack(spacing: 8) {
                if account.isSignedIn { AlbumPlacePicker(isInBackup: $isInBackup) }
                AlbumNameForm(button: "Anlegen", name: $name) { title in
                    try await Album.create(named: title, inBackup: isInBackup)
                    panel.close()
                }
            }
        }
    }
}

struct RenameAlbumCard: View {
    let album: Album
    @Environment(PanelControl.self) private var panel
    @State private var name: String

    init(album: Album) {
        self.album = album
        _name = State(initialValue: album.title)
    }

    var body: some View {
        CardPage(title: "Name bearbeiten") {
            AlbumNameForm(button: "Sichern", cover: album.cover, name: $name, allowed: { $0 != album.title }) { title in
                let undo = try await Undoing.rename(album, to: title)
                panel.close { Receipts.shared.show(String(localized: "Heißt jetzt „\(title)“"), undo: undo) }
            }
        }
    }
}
