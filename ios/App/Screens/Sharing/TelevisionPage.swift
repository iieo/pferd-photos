import PhotoClient
import SwiftUI

/// Shows an album on a television, without an account on it.
struct TelevisionPage: View {
    let album: Album
    let done: () -> Void
    @Environment(Account.self) private var account
    @State private var code = ""
    @State private var television: Television?
    @State private var isScanning = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let errorMessage { FormError(text: errorMessage) }
            if let television {
                Hint("Diese Prüfzahl muss auch auf dem Fernseher stehen. Ist sie anders, zeige das Album nicht.")
                Text(verbatim: television.safetyCode)
                    .font(.brand(34, .bold, relativeTo: .largeTitle)).monospacedDigit().minimumScaleFactor(0.5)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 22)
                    .background(Theme.pale, in: .rect(cornerRadius: 16))
                    .accessibilityIdentifier("tv-number")
                Hint("Der Fernseher zeigt „\(album.title)“ höchstens 12 Stunden. Du kannst es hier jederzeit beenden.")
                SafeShareButton(title: "Die Zahl stimmt, Album zeigen", id: "tv-show") { leavesOut in
                    if leavesOut { try await account.removeUnsafe(from: album.id) }
                    try await TelevisionStore.shared.show(album.id, on: television)
                    done()
                }
                TextButton(title: "Die Zahl ist anders", id: "tv-different") {
                    self.television = nil
                    code = ""
                    errorMessage = String(localized: "Lade die Seite auf dem Fernseher neu und gib den neuen Code ein.")
                }
            } else {
                if !TelevisionStore.shared.running(for: album.id).isEmpty { Hint("Das Album läuft schon auf einem Fernseher. Verbindest du einen zweiten, endet es auf dem ersten.") }
                Hint("Öffne auf dem Fernseher im Browser diese Adresse:")
                Text(verbatim: account.serverURL + "/tv").font(.brand(19, .semibold, relativeTo: .title3)).textSelection(.enabled).accessibilityIdentifier("tv-address")
                if CodeScanner.isAvailable {
                    Button { isScanning = true } label: { Text("QR-Code scannen").frame(maxWidth: .infinity) }.buttonStyle(PrimaryButtonStyle())
                }
                FormField(label: "Code auf dem Fernseher", text: $code, kind: .plain, id: "tv-code")
                WorkButton(title: "Weiter", isEnabled: !code.trimmingCharacters(in: .whitespaces).isEmpty, id: "tv-find") { try await find(code) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .fullScreenCover(isPresented: $isScanning) {
            CodeScanner(title: "QR-Code auf dem Fernseher scannen") { text in
                Task { do { try await find(text) } catch { errorMessage = ErrorText.text(error) } }
            }
        }
    }

    private func find(_ text: String) async throws {
        errorMessage = nil
        do { television = try await account.signedIn().findTelevision(input: text.trimmingCharacters(in: .whitespacesAndNewlines)) } catch ClientError.NotFound { throw Unknown() } catch ClientError.InvalidInput { throw Unknown() }
    }

    private struct Unknown: LocalizedError {
        var errorDescription: String? { String(localized: "Diesen Code gibt es nicht. Er gilt 15 Minuten, danach lade die Seite auf dem Fernseher neu.") }
    }
}

struct RunningTelevisionPage: View {
    let running: TelevisionStore.Running
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Hint("Das Album läuft auf dem Fernseher, höchstens bis \(running.until.formatted(date: .omitted, time: .shortened)).")
            HStack { Text("Prüfzahl").foregroundStyle(Theme.muted); Spacer(); Text(verbatim: running.safetyCode).monospacedDigit() }.font(.brand(16)).accessibilityElement(children: .combine)
            WorkButton(title: "Auf dem Fernseher beenden", id: "tv-stop") {
                try await TelevisionStore.shared.stop(running)
                done()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}

extension Account {
    /// Takes the own files out of an album that could tell a place.
    func removeUnsafe(from album: String) async throws {
        let session = try signedIn()
        var unsafe: [String] = []
        for photo in try await BackupSnapshot.photos(session, .album(albumId: album)) where try await !session.file(id: photo.fileID).isLocationRemoved { unsafe.append(photo.fileID) }
        if !unsafe.isEmpty { try await session.removeFromAlbum(id: album, fileIds: unsafe) }
        await changed()
    }
}
