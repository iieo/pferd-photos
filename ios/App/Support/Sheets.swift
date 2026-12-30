import Photos
import SwiftUI

/// The frame of every sheet: a heading, a close button and content on one plain background, only as tall as needed.
struct SheetPage<Content: View>: View {
    let title: LocalizedStringKey
    /// Long lists start at half height and can be pulled up.
    var isLong = false
    /// Changes with the content, so that every page starts at its top.
    var page: AnyHashable = 0
    var back: (() -> Void)?
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss
    @State private var headerHeight: CGFloat = 64
    @State private var contentHeight: CGFloat = 300

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: title, back: back) { dismiss() }
                .padding(.top, 10)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 16)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(page)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents(detents)
        .presentationDragIndicator(.hidden)
        .presentationBackground(Theme.sheet)
        .foregroundStyle(Theme.ink)
        .tint(Theme.ink)
    }

    private var detents: Set<PresentationDetent> {
        let height = headerHeight + contentHeight
        return isLong && height > 480 ? [.medium, .large] : [.height(height)]
    }
}

struct PageHeader: View {
    let title: LocalizedStringKey
    let back: (() -> Void)?
    let close: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            if let back { IconButton(icon: "chevron.left", label: "Zurück", action: back).padding(.leading, -12) }
            Text(title)
                .font(.brand(24, .bold, relativeTo: .title2))
                .tracking(-0.4)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            IconButton(icon: "xmark", label: "Schließen", action: close)
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
    }
}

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
        // Where the keyboard would cover most of the sheet, the person decides when it appears.
        .onAppear { isFocused = height == .regular && !typeSize.isAccessibilitySize }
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

struct NewAlbumSheet: View {
    @Environment(Account.self) private var account
    @State private var isInBackup = false
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        SheetPage(title: "Neues Album") {
            VStack(spacing: 8) {
                if account.isSignedIn { AlbumPlacePicker(isInBackup: $isInBackup) }
                AlbumNameForm(button: "Anlegen", name: $name) { title in
                    try await Album.create(named: title, inBackup: isInBackup)
                    dismiss()
                }
            }
        }
    }
}

struct RenameAlbumSheet: View {
    let album: Album
    @Environment(\.dismiss) private var dismiss
    @State private var name: String

    init(album: Album) {
        self.album = album
        _name = State(initialValue: album.title)
    }

    var body: some View {
        SheetPage(title: "Album umbenennen") {
            AlbumNameForm(button: "Sichern", cover: album.cover, name: $name, allowed: { $0 != album.title }) { title in
                try await album.rename(to: title)
                dismiss()
            }
        }
    }
}
