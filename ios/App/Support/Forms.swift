import SwiftUI

/// A labelled field in the look of the panels.
struct FormField: View {
    enum Kind { case email, person, password, newPassword, code, address, words, plain }

    let label: LocalizedStringKey
    @Binding var text: String
    var kind = Kind.plain
    var note: LocalizedStringKey?
    let id: String
    @State private var isVisible = false
    @State private var atFirst: String?
    @FocusState private var isFocused: Bool

    private var isSecret: Bool { kind == .password || kind == .newPassword }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.brand(15, .medium)).accessibilityHidden(true)
            HStack(spacing: 4) {
                field
                    .focused($isFocused)
                    .font(.brand(17))
                    .textContentType(content)
                    .keyboardType(kind == .email || kind == .person ? .emailAddress : kind == .code ? .numberPad : kind == .address ? .URL : .default)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel(label)
                    .accessibilityHint(note.map { Text($0) } ?? Text(verbatim: ""))
                    .accessibilityIdentifier(id)
                if isSecret {
                    Button { isVisible.toggle() } label: {
                        Image(systemName: isVisible ? "eye.slash" : "eye").font(.system(size: 17)).foregroundStyle(Theme.muted).frame(width: 44, height: 44).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isVisible ? "Passwort verbergen" : "Passwort anzeigen")
                    .accessibilityIdentifier("\(id)-show")
                }
            }
            .padding(.leading, 18)
            .padding(.trailing, isSecret ? 6 : 18)
            .padding(.vertical, kind == .words ? 14 : 0)
            .frame(minHeight: 54)
            .background(Theme.pale, in: .rect(cornerRadius: 16))
            .contentShape(.rect(cornerRadius: 16))
            .onTapGesture { isFocused = true }
            if let note { Text(note).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted).accessibilityHidden(true) }
        }
        .onAppear { if atFirst == nil { atFirst = text } }
        .holdsPanel(!text.isEmpty && text != atFirst ?? text)
    }

    @ViewBuilder
    private var field: some View {
        if isSecret && !isVisible {
            SecureField(label, text: $text, prompt: Text(verbatim: ""))
        } else if kind == .words {
            TextField(label, text: $text, prompt: Text(verbatim: ""), axis: .vertical).lineLimit(4...8).privacySensitive()
        } else {
            TextField(label, text: $text, prompt: Text(verbatim: ""))
        }
    }

    private var content: UITextContentType? {
        switch kind {
        case .email: .username
        // Somebody else, so not the saved sign-in.
        case .person: .emailAddress
        case .password: .password
        case .newPassword: .newPassword
        case .code: .oneTimeCode
        case .address: .URL
        case .words, .plain: nil
        }
    }
}

/// A main button that shows that it works and what went wrong.
struct WorkButton: View {
    let title: LocalizedStringKey
    var isEnabled = true
    let id: String
    var startsAtOnce = false
    let work: () async throws -> Void
    @State private var isWorking = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let errorMessage { FormError(text: errorMessage) }
            Button(action: start) {
                ZStack {
                    Text(title).opacity(isWorking ? 0 : 1)
                    if isWorking { ProgressView().tint(Theme.muted) }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(!isEnabled || isWorking)
            .accessibilityLabel(isWorking ? "Bitte warten" : title)
            .accessibilityIdentifier(id)
        }
        .onAppear { if startsAtOnce { start() } }
        .holdsPanel(isWorking)
    }

    private func start() {
        isWorking = true
        errorMessage = nil
        Task {
            defer { isWorking = false }
            do { try await work() } catch is CancellationError {
            } catch {
                let text = ErrorText.text(error)
                errorMessage = text
                Account.shared.checkSignIn(after: error)
                AccessibilityNotification.Announcement(text).post()
            }
        }
    }
}

struct FormError: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.circle").font(.brand(15)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("form-error")
    }
}

struct Hint: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }
    var body: some View { Text(text).font(.brand(16)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true) }
}

struct TextButton: View {
    let title: LocalizedStringKey
    var role: ButtonRole?
    let id: String
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            Text(title).font(.brand(16, .semibold)).multilineTextAlignment(.center).foregroundStyle(role == .destructive ? Theme.danger : Theme.ink).frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

/// Rows that belong together on one calm surface, with a line between them. Without rows there is nothing at all.
struct RowGroup<Content: View>: View {
    var title: LocalizedStringKey?
    var note: LocalizedStringKey?
    @ViewBuilder var content: Content

    var body: some View {
        Group(subviews: content) { rows in
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if let title { GroupTitle(text: title) }
                    VStack(spacing: 0) {
                        ForEach(rows) { row in
                            row
                            if row.id != rows.last?.id { Line().padding(.horizontal, 16) }
                        }
                    }
                    .background(Theme.pale, in: .rect(cornerRadius: 16))
                    if let note { GroupNote(note) }
                }
                .padding(.horizontal, 16)
            }
        }
    }
}

struct GroupTitle: View {
    let text: LocalizedStringKey
    var body: some View { Text(text).font(.brand(15, .semibold)).foregroundStyle(Theme.muted).padding(.horizontal, 16).accessibilityAddTraits(.isHeader) }
}

struct GroupNote: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }
    var body: some View { Text(text).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16) }
}

/// Like `RowLabel`, with a switch at the end.
struct ToggleRow: View {
    private let icon: String?
    private let title: Text
    private let detail: LocalizedStringKey?
    @Binding private var isOn: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    init(icon: String? = nil, title: LocalizedStringKey, detail: LocalizedStringKey? = nil, isOn: Binding<Bool>) { self.init(icon: icon, title: Text(title), detail: detail, isOn: isOn) }

    /// For names, which are not translated.
    init(icon: String? = nil, title: Text, detail: LocalizedStringKey? = nil, isOn: Binding<Bool>) {
        (self.icon, self.title, self.detail) = (icon, title, detail)
        _isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 14) {
                if let icon, !typeSize.isAccessibilitySize { Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(width: 24).accessibilityHidden(true) }
                VStack(alignment: .leading, spacing: 2) {
                    title.font(.brand(16, .medium))
                    if let detail { Text(detail).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted) }
                }
            }
        }
        .toggleStyle(InkToggleStyle())
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(minHeight: 50)
    }
}
