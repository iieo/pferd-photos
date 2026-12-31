import SwiftUI

/// One slider with its value above. A double tap or a tap on the value sets it back.
struct EditSlider: View {
    let title: LocalizedStringKey
    let value: Double
    let range: ClosedRange<Double>
    var home = 0.0
    var step = 0.01
    let text: (Double) -> String
    let id: String
    let set: (_ value: Double, _ isFinal: Bool) -> Void
    @State private var moving: Double?

    private var shown: Double { moving ?? value }

    var body: some View {
        VStack(spacing: 0) {
            Button { set(home, true) } label: {
                HStack(spacing: 6) {
                    Text(title).foregroundStyle(Theme.muted)
                    Text(text(shown)).fontWeight(.semibold).monospacedDigit()
                }
                .font(.brand(15))
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(value == home)
            .accessibilityLabel("Zurücksetzen")
            .accessibilityHidden(value == home)
            Slider(value: Binding { shown } set: { new in
                // Stays at the middle for a moment, so that it can be found again.
                let near = abs(new - home) < (range.upperBound - range.lowerBound) * 0.012 ? home : new
                moving = near
                set(near, false)
            }, in: range, step: step) { isEditing in
                if isEditing { return }
                if let moving { set(moving, true) }
                moving = nil
            }
            .simultaneousGesture(TapGesture(count: 2).onEnded { moving = nil; set(home, true) })
            .accessibilityLabel(title)
            .accessibilityValue(text(shown))
            .accessibilityAction(named: "Zurücksetzen") { set(home, true) }
            .accessibilityIdentifier(id)
        }
        .padding(.horizontal, 24)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    static func percent(_ value: Double) -> String { Int((value * 100).rounded()).formatted(.number.sign(strategy: .always(includingZero: false))) }
    static func plain(_ value: Double) -> String { Int((value * 100).rounded()).formatted() }
    static func degrees(_ value: Double) -> String { String(localized: "\(value.formatted(.number.precision(.fractionLength(1))))°") }
}

/// A round button with a word below, for the row of choices of a tool.
struct EditChoice: View {
    let title: LocalizedStringKey
    let icon: String
    var isOn = false
    var isChanged = false
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(isOn ? .black : .white)
                    .frame(width: 46, height: 46)
                    .background(isOn ? Color.white : Theme.pale, in: .circle)
                    .overlay(alignment: .topTrailing) { if isChanged { Circle().fill(.white).stroke(.black, lineWidth: 2).frame(width: 11, height: 11) } }
                Text(title).font(.brand(12, .medium, relativeTo: .caption)).lineLimit(1).foregroundStyle(isOn ? .white : Theme.muted)
            }
            .frame(minWidth: 70)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityValue(isChanged ? Text("geändert") : Text(verbatim: ""))
        .accessibilityIdentifier(id)
        .accessibilityShowsLargeContentViewer { Label(title, systemImage: icon) }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

struct EditRow<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView(.horizontal) { HStack(alignment: .top, spacing: 4) { content }.padding(.horizontal, 16) }
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(.center, for: .alignment)
    }
}

// MARK: Light and color

struct LookControls: View {
    let model: EditModel
    /// `nil` is the automatic.
    @State private var control: EditControl?

    private var controls: [EditControl] { model.isVideo ? [.exposure] : EditControl.allCases }

    var body: some View {
        VStack(spacing: 8) {
            if let control {
                EditSlider(
                    title: control.title, value: model.recipe.look[control], range: control.range,
                    text: control.range.lowerBound < 0 ? EditSlider.percent : EditSlider.plain, id: "edit-slider"
                ) { value, isFinal in model.change(isFinal: isFinal) { $0.look[control] = value } }
                    .id(control)
            } else {
                EditSlider(title: "Automatisch", value: model.recipe.look.auto?.strength ?? 0, range: 0...1, text: EditSlider.plain, id: "edit-slider") { model.setAutomatic($0, isFinal: $1) }
            }
            EditRow {
                EditChoice(title: "Automatisch", icon: "wand.and.stars", isOn: control == nil, isChanged: model.recipe.look.auto != nil, id: "edit-auto") {
                    // The first tap already shows what it does.
                    if control == nil { model.setAutomatic(model.recipe.look.auto == nil ? 1 : 0) } else { control = nil }
                }
                ForEach(controls) { choice in
                    EditChoice(title: choice.title, icon: choice.icon, isOn: control == choice, isChanged: model.recipe.look[choice] != 0, id: "edit-\(choice.rawValue)") { control = choice }
                }
            }
        }
    }
}

// MARK: Crop

struct CropControls: View {
    let model: EditModel
    enum Way: CaseIterable { case angle, vertical, horizontal }
    @State private var way = Way.angle

    private var frame: EditFrame { model.recipe.frame }

    var body: some View {
        VStack(spacing: 8) {
            if !model.isVideo {
                switch way {
                case .angle: EditSlider(title: "Gerade richten", value: frame.angle, range: -45...45, step: 0.1, text: EditSlider.degrees, id: "edit-slider") { model.setAngle($0, isFinal: $1) }.id(way)
                case .vertical: EditSlider(title: "Senkrecht", value: frame.vertical, range: -1...1, text: EditSlider.percent, id: "edit-slider") { value, isFinal in model.change(isFinal: isFinal) { $0.frame.vertical = value } }.id(way)
                case .horizontal: EditSlider(title: "Waagrecht", value: frame.horizontal, range: -1...1, text: EditSlider.percent, id: "edit-slider") { value, isFinal in model.change(isFinal: isFinal) { $0.frame.horizontal = value } }.id(way)
                }
            }
            EditRow {
                EditChoice(title: "Drehen", icon: "rotate.left", id: "edit-turn") { model.turn() }
                if !model.isVideo { EditChoice(title: "Spiegeln", icon: "arrow.trianglehead.left.and.right.righttriangle.left.righttriangle.right", isChanged: frame.isFlipped, id: "edit-flip") { model.flip() } }
                aspects
                if !model.isVideo {
                    EditChoice(title: "Gerade", icon: "rotate.right", isOn: way == .angle, isChanged: frame.angle != 0, id: "edit-angle") { way = .angle }
                    EditChoice(title: "Senkrecht", icon: "trapezoid.and.line.vertical", isOn: way == .vertical, isChanged: frame.vertical != 0, id: "edit-vertical") { way = .vertical }
                    EditChoice(title: "Waagrecht", icon: "trapezoid.and.line.horizontal", isOn: way == .horizontal, isChanged: frame.horizontal != 0, id: "edit-horizontal") { way = .horizontal }
                    if let horizon = model.horizon {
                        // Keeps its place while it does not fit, the others would move otherwise.
                        let fits = frame.angle == 0 && !frame.isFlipped && frame.turns == 0
                        EditChoice(title: "Horizont \(EditSlider.degrees(horizon))", icon: "level", id: "edit-horizon") {
                            way = .angle
                            model.setAngle(horizon, isFinal: true)
                        }
                        .opacity(fits ? 1 : 0)
                        .disabled(!fits)
                        .accessibilityHidden(!fits)
                    }
                }
            }
        }
    }

    private var aspects: some View {
        Menu {
            Picker("Format", selection: Binding { frame.aspect } set: { new in choose(new, frame.isPortrait) }) {
                ForEach(EditFrame.Aspect.allCases) { Text($0.title).tag($0) }
            }
            if frame.aspect.ratio.map({ $0 != 1 }) == true {
                Picker("Ausrichtung", selection: Binding { frame.isPortrait } set: { new in choose(frame.aspect, new) }) {
                    Label("Quer", systemImage: "rectangle").tag(false)
                    Label("Hoch", systemImage: "rectangle.portrait").tag(true)
                }
            }
        } label: {
            VStack(spacing: 5) {
                Image(systemName: "aspectratio").font(.system(size: 18, weight: .medium)).frame(width: 46, height: 46).background(Theme.pale, in: .circle)
                Text(frame.aspect.title).font(.brand(12, .medium, relativeTo: .caption)).lineLimit(1).foregroundStyle(Theme.muted)
            }
            .frame(minWidth: 70)
            .contentShape(.rect)
        }
        .accessibilityLabel("Format")
        .accessibilityValue(Text(frame.aspect.title))
        .accessibilityIdentifier("edit-aspect")
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private func choose(_ aspect: EditFrame.Aspect, _ isPortrait: Bool) {
        // The first choice follows the photo.
        let isUpright = frame.aspect.ratio == nil ? model.box.height > model.box.width : isPortrait
        model.change { $0.frame.choose(aspect, isPortrait: isUpright, of: model.size) }
    }
}

extension EditFrame.Aspect {
    var title: LocalizedStringKey {
        switch self {
        case .free: "Frei"
        case .original: "Original"
        case .square: "Quadrat"
        case .fourThree: "4:3"
        case .threeTwo: "3:2"
        case .sixteenNine: "16:9"
        }
    }
}

// MARK: Cover

struct CoverControls: View {
    @Bindable var model: EditModel
    let show: (String) -> Void
    @State private var isSearching = false

    private static let covered: LocalizedStringKey = "Was verdeckt ist, fehlt in der neuen Fassung wirklich. Geteilt wird nur sie. Dein Original bleibt unverdeckt in deiner Mediathek und in deiner Sicherung."
    private static let guessable: LocalizedStringKey = "Verpixeltes lässt sich manchmal erraten. Für Kennzeichen, Namen und Zahlen ist eine feste Fläche sicherer."
    fileprivate static let withoutFilm: LocalizedStringKey = "Der kurze Film dieses Live Photos kommt nicht in die neue Fassung, denn darin wäre alles zu sehen."

    private var selected: EditCover? { model.recipe.covers.first { $0.id == model.selection } }

    private var note: LocalizedStringKey {
        if selected?.style == .mosaic { return Self.guessable }
        return model.source?.isLive == true && !model.recipe.covers.isEmpty ? Self.withoutFilm : Self.covered
    }

    var body: some View {
        VStack(spacing: 10) {
            EditNotes(shown: note, all: model.source?.isLive == true ? [Self.covered, Self.guessable, Self.withoutFilm] : [Self.covered, Self.guessable])
            EditRow {
                EditChoice(title: "Fläche", icon: "plus", id: "edit-add-cover", action: add)
                EditChoice(title: "Gesichter", icon: "face.dashed", id: "edit-faces", action: findFaces).disabled(isSearching).opacity(isSearching ? 0.5 : 1)
                if let selected {
                    EditChoice(title: "Fest", icon: "rectangle.fill", isOn: selected.style == .solid, id: "edit-solid") { set(.solid) }
                    EditChoice(title: "Verpixelt", icon: "square.grid.3x3.fill", isOn: selected.style == .mosaic, id: "edit-mosaic") { set(.mosaic) }
                    EditChoice(title: "Entfernen", icon: "trash", id: "edit-remove-cover") {
                        model.change { recipe in recipe.covers.removeAll { $0.id == selected.id } }
                        model.selection = nil
                    }
                }
            }
        }
    }

    private func set(_ style: EditCover.Style) {
        model.change { recipe in if let index = recipe.covers.firstIndex(where: { $0.id == model.selection }) { recipe.covers[index].style = style } }
    }

    private func add() {
        let part = model.recipe.frame.cut(of: model.size)
        let box = model.box
        let side = 0.28 * min(part.width * box.width, part.height * box.height)
        let area = CGRect(x: part.midX - side / box.width, y: part.midY - side / box.height / 2, width: 2 * side / box.width, height: side / box.height)
        let cover = EditCover(corners: area.corners.map { model.recipe.frame.toOriginal($0, of: model.size) })
        model.change { $0.covers.append(cover) }
        model.selection = cover.id
    }

    private func findFaces() {
        isSearching = true
        Task {
            let count = await model.coverFaces()
            isSearching = false
            show(count == 0 ? String(localized: "Kein weiteres Gesicht gefunden. Setze selbst eine Fläche darauf.") : String(localized: "\(count) Gesichter verdeckt. Prüfe, ob eines fehlt."))
        }
    }
}

// MARK: Live Photo

struct LiveControls: View {
    let model: EditModel
    /// `nil` until it is known.
    @State private var duration: Double?

    private static let fromFilm: LocalizedStringKey = "Das Bild kommt aus dem Film. Es ist kleiner als das Foto der Kamera und wird ohne Bewegung gesichert."

    private var note: LocalizedStringKey? { model.recipe.film.keyTime != nil ? Self.fromFilm : model.recipe.covers.isEmpty ? nil : CoverControls.withoutFilm }

    var body: some View {
        let isReady = (duration ?? 0) > 0
        VStack(spacing: 10) {
            EditSlider(title: "Bild aus dem Film", value: model.recipe.film.keyTime ?? 0, range: 0...(isReady ? duration ?? 1 : 1), home: -1, text: { value in model.recipe.film.keyTime == nil ? String(localized: "Foto der Kamera") : EditTime.text(value) }, id: "edit-moment") { value, isFinal in
                model.change(isFinal: isFinal) { $0.film.keyTime = value < 0 ? nil : value }
            }
            .opacity(isReady ? 1 : 0)
            .disabled(!isReady)
            .accessibilityHidden(!isReady)
            ZStack {
                EditNotes(shown: note, all: [Self.fromFilm, CoverControls.withoutFilm])
                if note == nil {
                    Toggle(isOn: Binding { !model.recipe.film.isStill } set: { isOn in model.change { $0.film.isStill = !isOn } }) { Text("Bewegung behalten").font(.brand(16)) }
                        .tint(Theme.accent)
                        .padding(.horizontal, 24)
                        .accessibilityIdentifier("edit-live")
                }
            }
        }
        .task { duration = if let film = model.source?.film { (try? await EditTime.duration(of: film)) ?? 0 } else { 0 } }
    }
}
