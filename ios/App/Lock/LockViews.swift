import SwiftUI

/// The page in the menu.
struct LockPage: View {
    @Environment(PhotoLibrary.self) private var library
    @State private var errorMessage: String?
    @State private var isWorking = false
    private var lock: AppLock { .shared }
    private var locks: LockedAlbums { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Toggle(isOn: Binding(get: { lock.isOn }, set: { isOn in run { try await lock.set(isOn) } })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("App sperren").font(.brand(16, .medium))
                    Text("Öffnen mit Face ID, Touch ID oder dem Code des Geräts").font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                }
            }
            .toggleStyle(InkToggleStyle())
            .disabled(isWorking)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .accessibilityIdentifier("lock-app")
            if let errorMessage { FormError(text: errorMessage).padding(.horizontal, 16).padding(.vertical, 6) }
            if lock.isOn {
                Text("Nach dem Verlassen sperren").font(.brand(15, .medium)).padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 8).accessibilityHidden(true)
                Picker("Nach dem Verlassen sperren", selection: Binding(get: { lock.minutes }, set: { minutes in run { try lock.setMinutes(minutes) } })) {
                    ForEach(AppLock.delays, id: \.self) { $0 == 0 ? Text("Sofort").tag($0) : Text("\($0) Min.").tag($0) }
                }
                .pickerStyleForChoices()
                .padding(.horizontal, 16)
                .accessibilityIdentifier("lock-delay")
            }
            Hint("Solange die Sperre an ist, zeigt das Widget keine Fotos. Die Sicherung läuft weiter.").padding(16)
            SectionTitle(text: "Gesperrte Alben")
            if locks.entries.isEmpty {
                Hint("Öffne ein Album und wähle unter „Mehr“ den Punkt „Album sperren“.").padding(.horizontal, 16)
            } else {
                ForEach(locks.entries.sorted { $0.value.title.localizedStandardCompare($1.value.title) == .orderedAscending }, id: \.key) { id, entry in
                    row(id, entry)
                    Line()
                }
            }
            Hint("Die Sperre schützt vor Blicken auf dieses Gerät. Vor dem Betreiber des Servers schützt deine Fotos die Verschlüsselung, mit oder ohne Sperre. Was in der Mediathek dieses Geräts liegt, bleibt in Apples Fotos-App sichtbar.").padding(16)
        }
    }

    private func row(_ id: String, _ entry: LockFile.Entry) -> some View {
        let album = library.albums.first { $0.id == id }
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(album?.title ?? entry.title).font(.brand(16, .medium))
                if album == nil { Text("Gerade nicht erreichbar. Seine Fotos bleiben verborgen, bis du die Sperre aufhebst.").font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted) }
            }
            Spacer(minLength: 0)
            Button {
                run { if try await DeviceKey.confirm(String(localized: "Damit nur du die Sperre ausschalten kannst.")) { try await locks.unlock(id, in: library) } }
            } label: { Text("Aufheben").font(.brand(15, .semibold)).underline().frame(minWidth: 44, minHeight: 44).contentShape(.rect) }
            .buttonStyle(.plain)
            .disabled(isWorking)
            .accessibilityLabel("Sperre von „\(album?.title ?? entry.title)“ aufheben")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func run(_ work: @escaping () async throws -> Void) {
        guard !isWorking else { return }
        (isWorking, errorMessage) = (true, nil)
        Task {
            defer { isWorking = false }
            do { try await work() } catch {
                errorMessage = ErrorText.text(error)
                AccessibilityNotification.Announcement(ErrorText.text(error)).post()
            }
        }
    }
}

/// Stands in for the photos until the key was shown.
struct LockedAlbumGate: View {
    let album: Album
    let onOpen: (OpenAlbum) -> Void
    @State private var errorMessage: String?
    @State private var isAsking = false
    @State private var hasAsked = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "lock").font(.system(size: 30, weight: .medium)).accessibilityHidden(true)
                Text("Album gesperrt").font(.brand(20, .semibold, relativeTo: .title3)).accessibilityAddTraits(.isHeader)
                if let errorMessage { Text(errorMessage).font(.brand(16)).foregroundStyle(Theme.muted).multilineTextAlignment(.center) }
                Button("Öffnen") { Task { await ask() } }.buttonStyle(PrimaryButtonStyle()).disabled(isAsking).accessibilityIdentifier("open-album")
            }
            .padding(24)
            .frame(maxWidth: 420)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: .infinity)
        .task {
            guard !hasAsked else { return }
            hasAsked = true
            guard LockedAlbums.shared.mayAsk(for: album.id) else { return }
            await ask()
        }
    }

    private func ask() async {
        guard !isAsking else { return }
        (isAsking, errorMessage) = (true, nil)
        defer { isAsking = false }
        do {
            if try await DeviceKey.confirm(String(localized: "Damit nur du dieses Album siehst.")) { onOpen(OpenAlbum(album.id)) }
        } catch {
            errorMessage = ErrorText.text(error)
            AccessibilityNotification.Announcement(ErrorText.text(error)).post()
        }
    }
}
