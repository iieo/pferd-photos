import PhotoClient
import SwiftUI

/// What people say about a photo in a shared album.
struct CommentsPage: View {
    let album: Album
    let file: String
    @Environment(Account.self) private var account
    /// `nil` until they are loaded.
    @State private var comments: [Comment]?
    @State private var loadProblem: String?
    @State private var likes: [Like] = []
    @State private var text = ""
    @State private var editing: Comment?
    @State private var deleting: Comment?
    @State private var isWorking = false
    @State private var errorMessage: String?
    @FocusState private var isWriting: Bool

    private var isLiked: Bool { likes.contains(where: \.isOwn) }
    private var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        PanelPage(title: "Kommentare") {
            if comments == nil, loadProblem == nil { ProgressView().frame(maxWidth: .infinity, minHeight: 200) } else { content }
        }
        .holdsPanel(!isEmpty && text != editing?.text)
        .task(id: account.lastSync) { await load() }
        .alert("Kommentar löschen?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { comment in
            Button("Löschen", role: .destructive) { run { try await account.deleteComment(comment.id, in: album.id) } }
            Button("Abbrechen", role: .cancel) {}
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { run { try await account.setLike(!isLiked, file, in: album.id) } } label: {
                HStack(spacing: 12) {
                    Image(systemName: isLiked ? "hand.thumbsup.fill" : "hand.thumbsup").font(.system(size: 20, weight: .medium)).accessibilityHidden(true)
                    Text(likes.isEmpty ? String(localized: "Gefällt mir") : names).font(.brand(16, .medium)).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
                .contentShape(.rect)
            }
            .accessibilityLabel("Gefällt mir")
            .accessibilityValue(likes.isEmpty ? "" : names)
            .accessibilityAddTraits(isLiked ? .isSelected : [])
            .accessibilityIdentifier("like")
            Line()
            if let comments {
                if comments.isEmpty { Hint("Noch keine Kommentare. Alle in diesem Album können sie lesen.").padding(16) }
                ForEach(comments, id: \.id) { comment in row(comment) }
            } else if let loadProblem { FormError(text: loadProblem).padding(16) }
            writer
            // Below, so that nothing above moves when they appear.
            if let problem = errorMessage ?? (comments == nil ? nil : loadProblem) { FormError(text: problem).padding([.horizontal, .bottom], 16) }
            if account.unsentAlbums.contains(album.id) { Text(Self.unsent).font(.brand(15)).foregroundStyle(Theme.muted).padding([.horizontal, .bottom], 16).accessibilityIdentifier("unsent") }
        }
        .buttonStyle(.plain)
    }

    static var unsent: String { String(localized: "Deine neuen Kommentare und „Gefällt mir“ sehen die anderen hier noch nicht. Entweder hast du in diesem Album sehr viel geschrieben, oder der Speicher der Person, der es gehört, ist voll. Die App versucht es weiter.") }

    private var names: String {
        likes.map { $0.isOwn ? String(localized: "Du") : account.name(of: $0.authorId, $0.authorEmail) }.formatted(.list(type: .and))
    }

    private func row(_ comment: Comment) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: comment.isOwn ? String(localized: "Du") : account.name(of: comment.authorId, comment.authorEmail)).font(.brand(14, .semibold, relativeTo: .footnote))
                Text(verbatim: comment.text).font(.brand(16)).textSelection(.enabled)
                let date = Date(milliseconds: comment.createdAt).formatted(date: .abbreviated, time: .shortened)
                Text(verbatim: comment.editedAt == nil ? date : String(localized: "\(date), bearbeitet")).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("comment")
            Spacer(minLength: 0)
            if comment.isOwn || album.isOwn {
                Menu {
                    if comment.isOwn {
                        Button("Bearbeiten", systemImage: "pencil") {
                            editing = comment
                            text = comment.text
                            isWriting = true
                        }
                    }
                    Button("Löschen", systemImage: "trash", role: .destructive) { deleting = comment }
                } label: { Image(systemName: "ellipsis").font(.system(size: 18, weight: .medium)).frame(width: 44, height: 44).contentShape(.rect) }
                    .accessibilityLabel("Mehr")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .padding(.vertical, 10)
    }

    private var writer: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Kommentar", text: $text, prompt: Text("Kommentar schreiben").foregroundStyle(Theme.muted), axis: .vertical)
                .lineLimit(1...6)
                .focused($isWriting)
                .font(.brand(17))
                .padding(14)
                .background(Theme.pale, in: .rect(cornerRadius: 12))
                .accessibilityIdentifier("comment-text")
            Button {
                let (new, old) = (text, editing)
                run {
                    if let old { try await account.editComment(old.id, new, in: album.id) } else { try await account.addComment(new, to: file, in: album.id) }
                    text = ""
                    editing = nil
                    isWriting = false
                }
            } label: { Text(isWorking ? "Bitte warten" : editing == nil ? "Senden" : "Ändern").frame(maxWidth: .infinity) }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(isEmpty || isWorking)
                .accessibilityIdentifier("send-comment")
            if editing != nil {
                TextButton(title: "Abbrechen", id: "cancel-edit") {
                    editing = nil
                    text = ""
                }
            }
        }
        .padding(16)
    }

    private func load() async {
        guard let session = account.session else { return loadProblem = ErrorText.text(ClientError.Unauthorized) }
        do { (comments, likes, loadProblem) = (try await session.comments(albumId: album.id, fileId: file), try await session.likes(albumId: album.id, fileId: file), nil) } catch {
            if !Task.isCancelled { loadProblem = ErrorText.text(error) }
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        Task {
            defer { isWorking = false }
            do { try await work() } catch {
                errorMessage = ErrorText.text(error)
                AccessibilityNotification.Announcement(ErrorText.text(error)).post()
            }
            await load()
        }
    }
}

extension Account {
    func setLike(_ isLiked: Bool, _ file: String, in album: String) async throws {
        try await signedIn().setLike(albumId: album, fileId: file, isLiked: isLiked)
        syncSoon()
    }

    func addComment(_ text: String, to file: String, in album: String) async throws {
        _ = try await signedIn().addComment(albumId: album, fileId: file, text: text, replyTo: nil)
        syncSoon()
    }

    func editComment(_ id: String, _ text: String, in album: String) async throws {
        try await signedIn().editComment(albumId: album, commentId: id, text: text)
        syncSoon()
    }

    func deleteComment(_ id: String, in album: String) async throws {
        try await signedIn().deleteComment(albumId: album, commentId: id)
        syncSoon()
    }
}
