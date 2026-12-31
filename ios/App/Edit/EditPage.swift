import SwiftUI

/// The editor. Black like a darkroom, with one tool and one slider at a time.
struct EditPage: View {
    let onDone: (EditSave.Outcome) -> Void
    @State private var model: EditModel
    @State private var asksToDiscard = false
    @State private var asksToRevert = false
    @State private var canRevert = false
    @State private var asksToSave = false
    @State private var isTooLarge = false
    /// Albums with other people that contain this photo.
    @State private var sharedAlbums = 0
    @State private var notice: String?
    @Environment(PanelControl.self) private var control
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    init(item: PhotoItem, onDone: @escaping (EditSave.Outcome) -> Void) {
        self.onDone = onDone
        _model = State(initialValue: EditModel(item))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            switch model.phase {
            case .opening(let progress): opening(progress)
            case .failed(let text): failed(text)
            case .ready:
                if height == .compact {
                    HStack(spacing: 0) {
                        stage
                        ScrollView { VStack(spacing: 8) { tools; controls }.padding(.vertical, 4) }.scrollBounceBehavior(.basedOnSize).frame(width: 340)
                    }
                } else {
                    stage
                    // The tools need about the same room, so the picture keeps its size when another one is chosen.
                    controls.frame(minHeight: 192, alignment: .bottom).frame(maxWidth: 640)
                    tools.frame(maxWidth: 640)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The keyboard of a question must not make the picture smaller.
        .ignoresSafeArea(.keyboard)
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .foregroundStyle(.white)
        .tint(.white)
        .holdsPanel(model.hasChanges || model.isSaving)
        .overlay { if model.isSaving { saving } }
        .overlay(alignment: .top) { noticeView }
        .animation(reducesMotion ? nil : .easeOut(duration: 0.2), value: notice)
        .task { if case .opening = model.phase { await model.open() } }
        .task { if case .backup(let photo) = model.item { canRevert = await EditSave.original(of: photo) != nil } else { canRevert = model.item.asset?.hasAdjustments == true } }
        .task { sharedAlbums = await EditSave.sharedAlbums(model.item) }
        .onDisappear { model.close() }
        .alert("Änderungen verwerfen?", isPresented: $asksToDiscard) {
            Button("Verwerfen", role: .destructive) { control.close() }
            Button("Weiter bearbeiten", role: .cancel) {}
        }
        .alert(sharedAlbums > 0 ? "Auch in geteilten Alben ersetzen?" : "Trotzdem sichern?", isPresented: $asksToSave) {
            Button(sharedAlbums > 0 ? "Sichern und ersetzen" : "Sichern") { model.save(then: finish) }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            let replaces = Text("Dein Foto ist in \(sharedAlbums) geteilten Alben. Likes und Kommentare am alten Foto gehen dabei verloren. Wer es schon geladen hat, kann die alte Fassung behalten.")
            let isFinal = Text("Mit dieser Zeichnung sind die Einstellungen zu groß für die Sicherung. Regler und Zeichnung dieser Fassung lassen sich später nicht mehr ändern. Das Original bleibt erhalten.")
            if sharedAlbums > 0, isTooLarge { Text("\(replaces)\n\n\(isFinal)") } else if isTooLarge { isFinal } else { replaces }
        }
        .alert("Zum Original zurück?", isPresented: $asksToRevert) {
            Button("Zum Original zurück", role: .destructive) { model.revert(then: finish) }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            let what = model.item.backup == nil ? Text("Alle Bearbeitungen werden entfernt, auch die aus anderen Apps.") : Text("Die bearbeitete Fassung bleibt 30 Tage im Papierkorb der Sicherung.")
            if sharedAlbums > 0 { Text("\(what) In geteilten Alben ist dann wieder das Original zu sehen. Likes und Kommentare am alten Foto gehen dabei verloren. Wer es schon geladen hat, kann die alte Fassung behalten.") } else { what }
        }
        .alert("Das hat nicht geklappt", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } }), presenting: model.errorMessage) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0) }
    }

    private func finish(_ outcome: EditSave.Outcome) { control.close { onDone(outcome) } }

    private func save() {
        isTooLarge = !EditSave.canReopen(model.recipe, model.item)
        if sharedAlbums > 0 || isTooLarge { asksToSave = true } else { model.save(then: finish) }
    }

    private func cancel() { if model.hasChanges { asksToDiscard = true } else { control.close() } }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 0) {
            Button(action: cancel) { Text("Abbrechen").font(.brand(17)).frame(minWidth: 44, minHeight: 44).contentShape(.rect) }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("edit-cancel")
            Spacer(minLength: 4)
            if model.phase == .ready {
                IconButton(icon: "arrow.uturn.backward", label: "Rückgängig") { model.undo() }.disabled(!model.history.canUndo).opacity(model.history.canUndo ? 1 : 0.35).keyboardShortcut("z").accessibilityIdentifier("edit-undo")
                IconButton(icon: "arrow.uturn.forward", label: "Wiederholen") { model.redo() }.disabled(!model.history.canRedo).opacity(model.history.canRedo ? 1 : 0.35).keyboardShortcut("z", modifiers: [.command, .shift]).accessibilityIdentifier("edit-redo")
                menu
                Spacer(minLength: 4)
                Button(action: save) { Text("Sichern").font(.brand(17, .semibold)).frame(minWidth: 44, minHeight: 44).contentShape(.rect) }
                    .disabled(!model.hasChanges)
                    .opacity(model.hasChanges ? 1 : 0.4)
                    .accessibilityIdentifier("edit-save")
            }
        }
        .buttonStyle(.plain)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 16)
        .frame(minHeight: 54)
        .disabled(model.isSaving)
    }

    private var menu: some View {
        Menu {
            Button("Einstellungen kopieren", systemImage: "doc.on.doc") {
                EditClipboard.shared.look = model.recipe.look
                show(String(localized: "Licht und Farbe kopiert. Wähle in der Übersicht andere Fotos aus, um sie dort einzusetzen."))
            }
            .disabled(model.recipe.look.isEmpty)
            if let look = EditClipboard.shared.look, !model.isVideo { Button("Einstellungen einsetzen", systemImage: "doc.on.clipboard") { model.useLook(look) } }
            Button("Alles zurücksetzen", systemImage: "arrow.counterclockwise") { model.resetAll() }.disabled(model.recipe.isEmpty)
            if canRevert { Button("Zum Original zurück", systemImage: "clock.arrow.circlepath", role: .destructive) { asksToRevert = true } }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 20, weight: .medium)).frame(width: 44, height: 44).contentShape(.rect)
        }
        .accessibilityLabel("Mehr")
        .accessibilityIdentifier("edit-more")
    }

    // MARK: Picture

    private var stage: some View {
        EditStage(model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .contentShape(.interaction, .rect)
            .accessibilityElement(children: .contain)
    }

    private func opening(_ progress: Double?) -> some View {
        VStack(spacing: 14) {
            if let progress, progress > 0, progress < 1 { ProgressView(value: progress).frame(maxWidth: 200) } else { ProgressView() }
            Text("Original wird geladen").font(.brand(16)).foregroundStyle(Theme.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func failed(_ text: String) -> some View {
        Text(text).font(.brand(17)).multilineTextAlignment(.center).padding(32).frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityIdentifier("edit-failed")
    }

    // MARK: Tools

    @ViewBuilder
    private var controls: some View {
        VStack(spacing: 8) {
            // They stay after the first change, or the picture would grow under the finger.
            if model.source?.isForeign == true {
                EditNote("In einer anderen App bearbeitet. Du machst mit dieser Fassung weiter, das Original bleibt.")
            }
            if model.source?.isFinished == true {
                EditNote("Die früheren Einstellungen lassen sich gerade nicht öffnen. Du machst mit dieser Fassung weiter, sie bleibt erhalten.")
            }
            if model.item.backup?.isLive == true { EditNote("Die neue Fassung ist ein Foto ohne Bewegung. Das Live Photo bleibt in deiner Sicherung.") }
            switch model.tool {
            case .look: LookControls(model: model)
            case .crop: CropControls(model: model)
            case .cover: CoverControls(model: model, show: show)
            case .draw: DrawControls(model: model)
            case .live: LiveControls(model: model)
            case .trim: TrimControls(model: model, show: show)
            }
        }
        .padding(.vertical, 8)
    }

    private var tools: some View {
        HStack(spacing: 0) {
            ForEach(model.tools) { tool in
                Button { model.tool = tool } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tool.icon).font(.system(size: 20, weight: .medium)).frame(height: 26)
                        Text(tool.title).font(.brand(12, .medium, relativeTo: .caption)).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(model.tool == tool ? .white : Theme.muted)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .overlay(alignment: .top) { if model.tool == tool { Capsule().frame(width: 20, height: 2) } }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.tool == tool ? .isSelected : [])
                .accessibilityIdentifier("edit-tool-\(tool.rawValue)")
                .accessibilityShowsLargeContentViewer { Label(tool.title, systemImage: tool.icon) }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Werkzeuge")
    }

    // MARK: Messages

    private func show(_ text: String) {
        notice = text
        AccessibilityNotification.Announcement(text).post()
        Task {
            try? await Task.sleep(for: .seconds(4))
            if notice == text { notice = nil }
        }
    }

    @ViewBuilder
    private var noticeView: some View {
        if let notice {
            Text(notice)
                .font(.brand(15, .semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.white, in: .rect(cornerRadius: 22))
                .padding(.horizontal, 24)
                .padding(.top, 62)
                .allowsHitTesting(false)
                .transition(.opacity)
                .accessibilityIdentifier("edit-notice")
        }
    }

    private var saving: some View {
        VStack(spacing: 14) {
            if let progress = model.saving { ProgressView(value: min(1, progress)).frame(width: 180) } else { ProgressView() }
            Text("Wird gesichert").font(.brand(16, .medium))
            Button { model.cancelSaving() } label: { Text("Abbrechen").font(.brand(16, .semibold)).frame(minWidth: 88, minHeight: 44).contentShape(.rect) }.buttonStyle(.plain)
        }
        .padding(.horizontal, 28)
        .padding(.top, 22)
        .padding(.bottom, 8)
        .background(Theme.sheet, in: .rect(cornerRadius: 20))
        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(Theme.line) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.5))
        .accessibilityAddTraits(.isModal)
    }
}

extension EditModel.Tool {
    var title: LocalizedStringKey {
        switch self {
        case .look: "Licht"
        case .crop: "Zuschneiden"
        case .cover: "Verdecken"
        case .draw: "Zeichnen"
        case .live: "Live"
        case .trim: "Kürzen"
        }
    }

    var icon: String {
        switch self {
        case .look: "slider.horizontal.3"
        case .crop: "crop.rotate"
        case .cover: "rectangle.fill"
        case .draw: "pencil.tip"
        case .live: "livephoto"
        case .trim: "timeline.selection"
        }
    }
}

/// Copied light and color, until the app is closed.
@Observable
final class EditClipboard {
    static let shared = EditClipboard()
    var look: EditLook?
}

struct EditNote: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }
    var body: some View {
        Text(text).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 24)
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

/// One of several notes in the room of the longest, so that the picture above keeps its size.
struct EditNotes: View {
    let shown: LocalizedStringKey?
    let all: [LocalizedStringKey]

    var body: some View {
        ZStack {
            ForEach(all.indices, id: \.self) { EditNote(all[$0]).hidden() }
            if let shown { EditNote(shown) }
        }
    }
}
