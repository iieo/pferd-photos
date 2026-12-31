import PhotoClient
import SwiftUI

/// The top of a page that brings its own scrolling, such as a grid of photos.
struct PanelTop<Trailing: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var trailing: Trailing
    @Environment(PanelControl.self) private var panel

    var body: some View {
        HStack(spacing: 0) {
            PageHeader(title: title, back: { panel.close() })
            trailing
        }
        .padding(.trailing, 4)
    }
}

/// Something could not be loaded, which is not the same as nothing being there.
struct LoadFailed: View {
    let text: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            FormError(text: text)
            TextButton(title: "Erneut versuchen", id: "try-again", action: retry)
        }
        .frame(maxWidth: .infinity, minHeight: 200)
        .padding(.horizontal, 16)
    }
}

extension View {
    /// For a list, where a line of text would move everything below it.
    func problemAlert(_ problem: Binding<String?>) -> some View {
        alert("Das hat nicht geklappt", isPresented: Binding { problem.wrappedValue != nil } set: { if !$0 { problem.wrappedValue = nil } }) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: problem.wrappedValue ?? "") }
    }
}

struct QuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.brand(17, .semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(isEnabled ? Theme.ink : Theme.muted)
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(minHeight: 50)
            .background(Theme.pale, in: .capsule)
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

struct FaceGrid<Tile: View>: View {
    let faces: [FaceCover]
    @ViewBuilder let tile: (FaceCover) -> Tile
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 140 : 84, maximum: 180), spacing: 6)], spacing: 6) {
            ForEach(faces) { tile($0) }
        }
    }
}

/// A face that can be left out. A sign says so as well, not only less colour.
struct FaceTile: View {
    let cover: FaceCover
    let isLeftOut: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            FaceSquare(cover: cover)
                .opacity(isLeftOut ? 0.3 : 1)
                .overlay { if isLeftOut { Image(systemName: "slash.circle").font(.system(size: 30, weight: .semibold)).foregroundStyle(Theme.ink) } }
                .background(Theme.background)
                .clipShape(.rect(cornerRadius: 12))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(faceLabel(cover))
        .accessibilityValue(isLeftOut ? "ausgelassen" : "")
        .accessibilityIdentifier("face")
    }
}

func faceLabel(_ cover: FaceCover) -> Text {
    guard let date = FacePeople.shared.photo(ofFile: cover.file)?.date else { return Text("Gesicht") }
    return Text("Gesicht vom \(DateText.fullDay(date))")
}

struct FaceRowLabel: View {
    let cover: FaceCover?
    let name: String
    var detail: LocalizedStringKey?
    var isStrong = false
    var leadsSomewhere = false

    var body: some View {
        HStack(spacing: 14) {
            FaceImage(cover: cover, side: 52)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.brand(17, isStrong ? .bold : .medium)).multilineTextAlignment(.leading)
                if let detail { Text(detail).font(.brand(15)).foregroundStyle(Theme.muted).multilineTextAlignment(.leading) }
            }
            Spacer(minLength: 0)
            if leadsSomewhere { Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted).accessibilityHidden(true) }
        }
        .padding(.leading, 16)
        .padding(.trailing, leadsSomewhere ? 16 : 0)
        .padding(.vertical, 6)
        .frame(minHeight: 64)
        .contentShape(.rect)
    }
}

/// Shows the photo a face is from in the usual viewer.
struct OpensFacePhoto: ViewModifier {
    @Binding var cover: FaceCover?
    @State private var opened: Opened?

    private struct Opened: Identifiable {
        let list: PhotoList
        let id: String
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: cover) {
                guard let file = cover?.file else { return }
                cover = nil
                Task {
                    let list = await FacePeople.shared.list(ofFile: file)
                    if list.count > 0 { opened = Opened(list: list, id: list.item(at: 0).id) }
                }
            }
            .fullScreenCover(item: $opened) { PhotoPager(list: $0.list, startID: $0.id, album: nil) }
    }
}

/// Types a name or takes somebody who is already there.
struct FaceNamePage: View {
    let title: LocalizedStringKey
    var faces: [FaceCover] = []
    let photoCount: Int
    /// The one who gets the name, for a new name of a known person.
    var person: FacePerson?
    let choose: (FaceAction) async throws -> Void
    @State private var name = ""
    @State private var same: FacePerson?
    @State private var isSaving = false
    @State private var problem: String?
    @FocusState private var isTyping: Bool
    @Environment(PanelControl.self) private var panel

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var others: [FacePerson] { FacePeople.shared.named.filter { $0.id != person?.id } }
    private var found: [FacePerson] { trimmed.isEmpty ? Array(others.prefix(20)) : others.filter { ($0.name ?? "").localizedStandardContains(trimmed) } }
    private var exact: FacePerson? { others.first { $0.name?.localizedCaseInsensitiveCompare(trimmed) == .orderedSame } }

    var body: some View {
        PanelPage(title: title) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    if let face = faces.first ?? person?.cover { FaceImage(cover: face, side: 56) }
                    TextField("Name", text: $name, prompt: Text("Name").foregroundStyle(Theme.muted))
                        .font(.brand(17))
                        .focused($isTyping)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { if !trimmed.isEmpty { typed() } }
                        .padding(.horizontal, 18)
                        .frame(minHeight: 56)
                        .background(Theme.pale, in: .rect(cornerRadius: 16))
                        .accessibilityIdentifier("face-name-field")
                }
                .padding(.horizontal, 16)
                if let problem { FormError(text: problem).padding(.horizontal, 16) }
                if let same { twice(same) } else { list }
            }
            .padding(.top, 8)
        }
        .disabled(isSaving)
        .holdsPanel(isSaving)
        .onChange(of: name) { same = nil }
        .onAppear {
            name = person?.name ?? ""
            isTyping = true
        }
    }

    private func twice(_ other: FacePerson) -> some View {
        // Somebody from the list is not necessarily called what was typed.
        let isTyped = exact?.id == other.id
        return VStack(alignment: .leading, spacing: 12) {
            FaceRowLabel(cover: other.cover, name: other.name ?? "", detail: "\(other.photoCount) Fotos").accessibilityElement(children: .combine)
            VStack(alignment: .leading, spacing: 4) {
                Text(isTyped ? "Diesen Namen gibt es schon. Ist das dieselbe Person?" : "Ist das dieselbe Person?").font(.brand(17, .medium))
                if person != nil { Hint("Dann stehen die Fotos von beiden unter „\(other.name ?? "")“.") }
            }
            .padding(.horizontal, 16)
            Button { save(.existing(personId: other.id)) } label: { Text("Dieselbe Person").frame(maxWidth: .infinity) }.buttonStyle(PrimaryButtonStyle()).padding(.horizontal, 16).accessibilityIdentifier("face-same")
            if isTyped { Button { save(.new(name: trimmed)) } label: { Text("Andere Person").frame(maxWidth: .infinity) }.buttonStyle(QuietButtonStyle()).padding(.horizontal, 16).accessibilityIdentifier("face-other") } else {
                TextButton(title: "Abbrechen", id: "face-back") { same = nil }
            }
        }
    }

    private var list: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            // A new name comes first when nobody has it, it is what most people want then.
            if !trimmed.isEmpty, exact == nil, trimmed != person?.name {
                Button(action: typed) {
                    RowLabel(icon: "plus", title: person == nil ? "„\(trimmed)“ neu anlegen" : "In „\(trimmed)“ umbenennen", leadsSomewhere: false)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("face-new")
                Line()
            }
            if person == nil || !trimmed.isEmpty && trimmed != person?.name {
                ForEach(found) { other in
                    // For one face a tap is enough, for a whole person it joins two of them.
                    Button { if person == nil { save(.existing(personId: other.id)) } else { same = other } } label: { FaceRowLabel(cover: other.cover, name: other.name ?? "", detail: "\(other.photoCount) Fotos") }.buttonStyle(.plain)
                    Line()
                }
            }
        }
    }

    private func typed() {
        guard trimmed != person?.name else { return panel.close() }
        if let exact { same = exact } else { save(.new(name: trimmed)) }
    }

    private func save(_ action: FaceAction) {
        (isSaving, problem) = (true, nil)
        Task {
            defer { isSaving = false }
            do {
                try await choose(action)
                panel.close()
            } catch { problem = ErrorText.text(error) }
        }
    }
}
