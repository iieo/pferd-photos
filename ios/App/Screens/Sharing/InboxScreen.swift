import AVKit
import PhotoClient
import SwiftUI

/// Photos that guests have sent through a link. Nothing of it is in the library before somebody has said yes.
struct InboxScreen: View {
    @Environment(Account.self) private var account
    @State private var opened: InboxFile?
    @State private var progress: (done: Int, of: Int)?
    @State private var message: String?
    @State private var errorMessage: String?

    private struct Group: Identifiable {
        let id: String
        let files: [InboxFile]
    }

    private var groups: [Group] {
        Dictionary(grouping: account.inbox, by: \.albumId).map { Group(id: $0, files: $1.sorted { $0.receivedAt > $1.receivedAt }) }.sorted { ($0.files.first?.receivedAt ?? 0) > ($1.files.first?.receivedAt ?? 0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if account.inbox.isEmpty {
                EmptyMessage(icon: "tray", title: "Nichts im Eingang", message: "Fotos von Gästen erscheinen hier, bis du sie übernimmst oder ablehnst.")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Hint("Tippe auf ein Foto, um es zu übernehmen oder abzulehnen.").padding(16)
                        ForEach(groups) { group in
                            Text(verbatim: title(group.id)).font(.brand(19, .semibold, relativeTo: .title3)).accessibilityAddTraits(.isHeader).padding(.horizontal, 16).frame(minHeight: 44)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 2)], spacing: 2) {
                                ForEach(group.files, id: \.id) { file in
                                    Button { opened = file } label: { GuestPicture(file: file, pixels: 480).aspectRatio(1, contentMode: .fill).clipped().contentShape(.rect) }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(file.isUnreadable ? Text("Beschädigte Datei") : file.kind == .video ? Text("Video von einem Gast") : Text("Foto von einem Gast"))
                                        .accessibilityIdentifier("guest-file")
                                }
                            }
                        }
                    }
                    .padding(.bottom, 20)
                }
                .safeAreaInset(edge: .bottom) {
                    VStack(spacing: 10) {
                        if let progress { Text("\(progress.done) von \(progress.of) übernommen").font(.brand(15)).monospacedDigit().foregroundStyle(Theme.muted) }
                        Button(action: acceptAll) { Text("Alle übernehmen").frame(maxWidth: .infinity) }.buttonStyle(PrimaryButtonStyle()).disabled(progress != nil || account.inbox.allSatisfy(\.isUnreadable)).accessibilityIdentifier("accept-all")
                    }
                    .padding(16)
                    .background(Theme.background)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("Eingang")
        .navigationBarTitleDisplayMode(.inline)
        .task { await account.askServer() }
        .fullScreenCover(item: $opened) { file in GuestViewer(file: file) { message = $0 } }
        .alert("Nicht alles wird geteilt", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("OK", role: .cancel) {} } message: { Text(message ?? "") }
        .alert("Das hat nicht geklappt", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) { Button("OK", role: .cancel) {} } message: { Text(errorMessage ?? "") }
    }

    private func title(_ album: String) -> String { account.snapshot?.albums.first { $0.id == album }?.title ?? String(localized: "Album") }

    private func acceptAll() {
        let files = account.inbox.filter { !$0.isUnreadable }
        progress = (0, files.count)
        Task {
            defer { progress = nil }
            var leftOut = 0
            for (index, file) in files.enumerated() {
                do { if try await !account.accept(file) { leftOut += 1 } } catch {
                    errorMessage = ErrorText.text(error)
                    break
                }
                progress = (index + 1, files.count)
            }
            if leftOut > 0 { message = Self.leftOut(leftOut) }
        }
    }

    static func leftOut(_ count: Int) -> String { String(localized: "\(count) Dateien könnten noch einen Ort verraten. Sie sind jetzt in deiner Sicherung, aber nicht im Album.") }
}

extension InboxFile: @retroactive Identifiable {}

extension Account {
    /// Returns `false` when the photo is only in the library, because it could still tell a place.
    func accept(_ file: InboxFile) async throws -> Bool {
        let session = try signedIn()
        let id = try await session.acceptInboxFile(id: file.id)
        dropFromInbox(file)
        let isClean = try await session.file(id: id).isLocationRemoved
        await changed()
        return isClean
    }

    func reject(_ file: InboxFile) async throws {
        try await signedIn().rejectInboxFile(id: file.id)
        dropFromInbox(file)
    }
}

private struct GuestPicture: View {
    let file: InboxFile
    let pixels: CGFloat
    var fills = true
    @State private var image: UIImage?
    @State private var hasFailed = false

    var body: some View {
        (fills || hasFailed ? Theme.pale : Color.clear)
            .overlay {
                if let image { Image(uiImage: image).resizable().aspectRatio(contentMode: fills ? .fill : .fit).accessibilityIgnoresInvertColors() } else if hasFailed {
                    Image(systemName: "photo").foregroundStyle(Theme.muted)
                }
            }
            .overlay(alignment: .bottomTrailing) { if fills, file.kind == .video { Image(systemName: "play.fill").font(.system(size: 13)).foregroundStyle(.white).padding(7).background(.black.opacity(0.6), in: .circle).padding(6) } }
            .task(id: file.id) {
                guard !file.isUnreadable else { return hasFailed = true }
                image = await BackupMedia.guestImage(file.id, pixels: pixels)
                hasFailed = image == nil
            }
    }
}

private struct GuestViewer: View {
    let file: InboxFile
    let leftOut: (String) -> Void
    @Environment(Account.self) private var account
    @Environment(\.dismiss) private var dismiss
    @State private var video: BackupVideo?
    @State private var asksToReject = false
    @State private var isWorking = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                IconButton(icon: "chevron.left", label: "Zurück") { dismiss() }
                Spacer()
                (file.isUnreadable ? Text("Beschädigte Datei") : Text(DateText.fullDay(Date(milliseconds: file.takenAt)))).font(.brand(16, .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Color.clear.frame(width: 44, height: 44)
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 54)
            if let video { VideoPlayer(player: video.player) } else {
                GuestPicture(file: file, pixels: 2048, fills: false).background(Theme.background).accessibilityElement().accessibilityLabel(file.kind == .video ? Text("Video von einem Gast") : Text("Foto von einem Gast")).accessibilityAddTraits(.isImage)
            }
            VStack(spacing: 6) {
                if let errorMessage { FormError(text: errorMessage) }
                if file.isUnreadable { Hint("Diese Datei lässt sich nicht öffnen. Sie kann kaputt sein, oder jemand wollte nur deinen Speicher füllen.") } else { Button { run { if try await !account.accept(file) { leftOut(InboxScreen.leftOut(1)) } } } label: { Text(isWorking ? "Bitte warten" : "Übernehmen").frame(maxWidth: .infinity) }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("accept-file") }
                TextButton(title: file.isUnreadable ? "Löschen" : "Ablehnen", role: .destructive, id: "reject-file") { asksToReject = true }
            }
            .disabled(isWorking)
            .padding(16)
        }
        .background(Theme.background.ignoresSafeArea())
        .foregroundStyle(Theme.ink)
        .task {
            guard file.kind == .video, !file.isUnreadable, let session = await account.openSession() else { return }
            for kind in [MediaKind.smallVideo, .original] {
                guard let reader = try? await session.openInboxMedia(id: file.id, kind: kind) else { continue }
                video = BackupVideo(reader) { try await session.openInboxMedia(id: file.id, kind: kind) }
                return
            }
        }
        .confirmationDialog(file.isUnreadable ? "Datei löschen?" : "Ablehnen?", isPresented: $asksToReject, titleVisibility: .visible) {
            Button(file.isUnreadable ? "Löschen" : "Ablehnen", role: .destructive) { run { try await account.reject(file) } }
            Button("Abbrechen", role: .cancel) {}
        } message: { Text("Die Datei wird vom Server gelöscht.") }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                try await work()
                dismiss()
            } catch { errorMessage = ErrorText.text(error) }
        }
    }
}
