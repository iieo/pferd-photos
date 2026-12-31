import SwiftUI

struct ShareView: View {
    @State var model: ShareModel
    @State private var search = ""

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .navigationTitle("Sichern")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if !isDone { ToolbarItem(placement: .topBarLeading) { Button("Abbrechen") { model.cancel() }.accessibilityIdentifier("share-cancel") } }
                }
        }
        .font(.brand(17))
        .tint(.primary)
    }

    private var isDone: Bool { if case .done = model.phase { true } else { false } }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .choosing: choosing
        case .copying(let count):
            VStack(spacing: 16) {
                ProgressView(value: Double(count), total: Double(max(1, model.photos + model.videos))).frame(maxWidth: 240)
                Text("Wird vorbereitet").foregroundStyle(.secondary)
            }
            .frame(maxHeight: .infinity)
            .accessibilityElement(children: .combine)
        case .done(let saved, let refused): done(saved, refused)
        case .failed(let problem): message("exclamationmark.circle", title: "Das hat nicht geklappt", text: text(problem), button: "Schließen") { model.cancel() }
        }
    }

    // MARK: Where to

    private var choosing: some View {
        List {
            Section {
                row(nil)
                if model.choices.areHidden { note("Weil die App-Sperre an ist, stehen deine Alben nur in der App.") }
            } header: { Text(summary).textCase(nil).font(.brand(15)) } footer: {
                if model.hasTooMany { note("Mehr als \(ShareBox.maximumFiles) Dateien gehen nicht auf einmal. Die übrigen kommen nicht mit.") }
            }
            if !albums.isEmpty || !search.isEmpty {
                Section { ForEach(albums, id: \.id) { row($0) } } header: { Text("Zusätzlich in ein Album").textCase(nil).font(.brand(15)) }
            }
        }
        .modifier(Searchable(text: $search, isNeeded: model.choices.albums.count > 8))
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                note("Wird übernommen, sobald du die App öffnest.").multilineTextAlignment(.center)
                mainButton("Sichern", id: "share-save") { model.save() }
            }
            .padding(16)
            .background(.background)
        }
    }

    private struct Searchable: ViewModifier {
        @Binding var text: String
        let isNeeded: Bool
        func body(content: Content) -> some View { if isNeeded { content.searchable(text: $text, prompt: "Alben durchsuchen") } else { content } }
    }

    private var albums: [ShareBox.Job.Album] {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? model.choices.albums : model.choices.albums.filter { $0.title.localizedStandardContains(text) }
    }

    private var summary: String {
        let photos = String(localized: "\(model.photos) Fotos"), videos = String(localized: "\(model.videos) Videos")
        return model.videos == 0 ? photos : model.photos == 0 ? videos : "\(photos), \(videos)"
    }

    private func row(_ album: ShareBox.Job.Album?) -> some View {
        let isChosen = model.album == album
        return Button { model.album = album } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    if let album { Text(verbatim: album.title) } else { Text("Nur unter „Fotos“") }
                    if let album, album.isBackup { note(album.isShared ? "In der Sicherung, andere sehen es" : "In der Sicherung") }
                }
                Spacer(minLength: 0)
                Image(systemName: "checkmark").font(.system(size: 16, weight: .semibold)).opacity(isChosen ? 1 : 0).accessibilityHidden(true)
            }
            .frame(minHeight: 32)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    // MARK: Afterwards

    private func done(_ saved: Int, _ refused: Int) -> some View {
        VStack(spacing: 12) {
            message("checkmark.circle", title: "Bereit zum Sichern", text: Text("\(saved) Dateien liegen geschützt auf diesem Gerät. Gesichert werden sie, sobald du die App öffnest."), more: refused > 0 ? Text("\(refused) Dateien ließen sich nicht lesen und kommen nicht mit.") : nil, button: "Fertig") { model.finish() }
        }
    }

    private func text(_ problem: ShareModel.Problem) -> Text {
        switch problem {
        case .full: Text("Auf diesem Gerät ist zu wenig Platz, oder es warten schon zu viele Dateien. Öffne zuerst die App, dann werden sie übernommen.")
        case .nothing: Text("Hier ist kein Foto und kein Video, das sich sichern lässt.")
        case .notAvailable: Text("Die Dateien ließen sich nicht ablegen. Versuche es noch einmal.")
        }
    }

    private func message(_ icon: String, title: LocalizedStringKey, text: Text, more: Text? = nil, button: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 12) {
                    Image(systemName: icon).font(.system(size: 40, weight: .regular)).accessibilityHidden(true)
                    Text(title).font(.brand(22, .semibold, relativeTo: .title2)).accessibilityAddTraits(.isHeader)
                    text.foregroundStyle(.secondary)
                    more?.foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .padding(24)
                .padding(.top, 40)
            }
            .scrollBounceBehavior(.basedOnSize)
            mainButton(button, id: "share-done", action: action).padding(16)
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View { Text(text).font(.brand(14, relativeTo: .footnote)).foregroundStyle(.secondary) }

    private func mainButton(_ title: LocalizedStringKey, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.brand(17, .semibold)).foregroundStyle(Color(uiColor: .systemBackground)).frame(maxWidth: .infinity, minHeight: 50).background(Color.primary, in: .capsule).contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}
