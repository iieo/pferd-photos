import SwiftUI

/// One row for the settings of the tool, one for the colors and one for the tools. All of them keep their room, or the picture would jump.
struct DrawControls: View {
    let model: EditModel
    @State private var isMixing = false
    @State private var isWriting = false
    @State private var asksToClear = false
    @State private var text = ""
    @State private var written: UUID?

    private var pen: EditPen { model.pen }
    private var markup: EditMarkup { model.recipe.markup }
    private var selected: EditMarkup.Words? { markup.texts.first { $0.id == model.selection } }
    private var color: EditColor { selected?.shownColor ?? pen.color }

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                lineSettings.hidden()
                settings
            }
            .padding(.horizontal, 16)
            ZStack {
                colors
                    .opacity(pen.kind.hasColor ? 1 : 0)
                    .disabled(!pen.kind.hasColor)
                    .accessibilityHidden(!pen.kind.hasColor)
                if pen.kind == .eraser, !markup.isEmpty { capsule("Alles löschen", "trash", id: "edit-clear") { asksToClear = true } }
            }
            tools
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .onChange(of: pen.kind) { isMixing = false }
        .onChange(of: model.selection) { isMixing = false }
        .alert(written == nil ? "Text hinzufügen" : "Text ändern", isPresented: $isWriting) {
            TextField("Text", text: $text).accessibilityIdentifier("edit-words")
            Button("Fertig", action: finish)
            Button("Abbrechen", role: .cancel) {}
        }
        .alert("Alles löschen?", isPresented: $asksToClear) {
            Button("Alles löschen", role: .destructive) { model.change { $0.markup = EditMarkup() } }
            Button("Abbrechen", role: .cancel) {}
        } message: { Text("Alle Striche, Formen und Texte werden entfernt. Mit dem Pfeil oben holst du sie zurück.") }
    }

    // MARK: Settings

    @ViewBuilder
    private var settings: some View {
        if model.isPicking {
            EditNote("Tippe im Bild auf die Farbe, die du möchtest.")
        } else if isMixing {
            ColorMixer(color: color) { model.use($0, isFinal: $1) }
        } else {
            switch pen.kind {
            case .words: if let selected { wordSettings(selected) } else { capsule("Text hinzufügen", "plus", id: "edit-add-text") { write(nil) } }
            case .eraser: eraserSettings
            case .lasso: EditNote("Umkreise etwas und ziehe es an seine neue Stelle.")
            default: lineSettings
            }
        }
    }

    private var lineSettings: some View {
        HStack(spacing: 14) {
            LinePreview(pen: pen)
            width
            SmallSlider(title: "Deckkraft", value: pen.line.opacity, range: EditPen.Line.opacities, text: pen.line.opacity.formatted(.percent.precision(.fractionLength(0))), id: "edit-opacity") { value, _ in model.pen.line.opacity = value }
        }
    }

    private var width: some View {
        SmallSlider(title: "Stärke", value: pen.line.width, range: 0...1, text: max(1, Int((pen.line.width * 100).rounded())).formatted(), id: "edit-slider") { value, _ in model.pen.line.width = value }
            .id(pen.kind)
    }

    private var eraserSettings: some View {
        HStack(spacing: 14) {
            Picker("Radierer", selection: Binding { pen.erasesParts } set: { model.pen.erasesParts = $0 }) {
                Text("Ganze Striche").tag(false)
                Text("Genau").tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("edit-eraser-way")
            width
                .frame(maxWidth: 130)
                .opacity(pen.erasesParts ? 1 : 0)
                .disabled(!pen.erasesParts)
                .accessibilityHidden(!pen.erasesParts)
        }
    }

    private func wordSettings(_ words: EditMarkup.Words) -> some View {
        HStack(spacing: 6) {
            SmallSlider(title: "Größe", value: words.size, range: 20...200, text: Int(words.size.rounded()).formatted(), id: "edit-slider") { value, isFinal in change(isFinal) { $0.size = value } }
            SmallChoice(title: "Hintergrund", icon: words.hasPlate ? "a.square.fill" : "a.square", isOn: words.hasPlate, id: "edit-plate") { change(true) { $0.hasPlate.toggle() } }
            SmallChoice(title: "Ändern", icon: "character.cursor.ibeam", id: "edit-rewrite") { write(words) }
            SmallChoice(title: "Entfernen", icon: "trash", id: "edit-remove-text") {
                model.change { recipe in recipe.markup.texts.removeAll { $0.id == words.id } }
                model.selection = nil
            }
        }
    }

    private func capsule(_ title: LocalizedStringKey, _ icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.brand(15, .semibold)).lineLimit(1).padding(.horizontal, 18).frame(minHeight: 44).background(Theme.pale, in: .capsule).contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    // MARK: Colors

    private static let palette: [(name: LocalizedStringKey, color: EditColor)] = [
        ("Weiß", .white), ("Schwarz", .black), ("Rot", .red),
        ("Orange", EditColor(rawValue: 0xFF8A00)), ("Gelb", EditColor(rawValue: 0xFFD60A)), ("Grün", EditColor(rawValue: 0x2FB344)),
        ("Türkis", EditColor(rawValue: 0x14B8A6)), ("Hellblau", EditColor(rawValue: 0x38BDF8)), ("Blau", EditColor(rawValue: 0x1D5FE0)),
        ("Lila", EditColor(rawValue: 0x8B3FD9)), ("Rosa", EditColor(rawValue: 0xFF4F9A)), ("Braun", EditColor(rawValue: 0x8A5A33)),
    ]

    private var colors: some View {
        let isOwn = !Self.palette.contains { $0.color == color }
        return HStack(spacing: 0) {
            Button {
                model.isPicking = false
                isMixing.toggle()
            } label: {
                Swatch(color: isOwn ? color : nil, isOn: isOwn)
            }
            .buttonStyle(.plain)
            .background { if isMixing { Circle().fill(Theme.pale) } }
            .accessibilityLabel("Eigene Farbe")
            .accessibilityValue(isMixing ? Text("Regler geöffnet") : Text(verbatim: ""))
            .accessibilityAddTraits(isOwn ? .isSelected : [])
            .accessibilityIdentifier("edit-own-color")
            Button {
                isMixing = false
                model.isPicking.toggle()
            } label: {
                Image(systemName: "eyedropper").font(.system(size: 18, weight: .medium)).foregroundStyle(model.isPicking ? .black : .white)
                    .frame(width: 34, height: 34).background(model.isPicking ? Color.white : Theme.pale, in: .circle).frame(width: 44, height: 44).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Farbe aus dem Bild nehmen")
            .accessibilityAddTraits(model.isPicking ? .isSelected : [])
            .accessibilityIdentifier("edit-pick")
            Theme.line.frame(width: 1, height: 26).padding(.horizontal, 6)
            ScrollViewReader { row in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(Self.palette, id: \.color) { choice in
                            Button {
                                (isMixing, model.isPicking) = (false, false)
                                model.use(choice.color)
                            } label: {
                                Swatch(color: choice.color, isOn: color == choice.color)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(choice.name)
                            .accessibilityAddTraits(color == choice.color ? .isSelected : [])
                            .accessibilityIdentifier("edit-color-\(String(choice.color.rawValue, radix: 16))")
                        }
                    }
                    .padding(.trailing, 12)
                }
                .scrollIndicators(.hidden)
                    // The chosen color of other words may lie outside.
                    .onChange(of: color, initial: true) { row.scrollTo(color) }
            }
        }
        .padding(.leading, 12)
    }

    // MARK: Tools

    /// Narrow enough that the next tool can be seen at the edge of every iPhone.
    private static let choice: CGFloat = 62

    private var tools: some View {
        EditRow {
            EditChoice(title: "Stift", icon: "pencil.tip", isOn: pen.kind == .pen, width: Self.choice, id: "edit-pen") { model.choose(.pen) }
            EditChoice(title: "Marker", icon: "highlighter", isOn: pen.kind == .marker, width: Self.choice, id: "edit-marker") { model.choose(.marker) }
            EditChoice(title: "Radierer", icon: "eraser", isOn: pen.kind == .eraser, width: Self.choice, id: "edit-eraser") { model.choose(.eraser) }
            shapes
            EditChoice(title: "Text", icon: "textformat", isOn: pen.kind == .words, width: Self.choice, id: "edit-text") {
                let wasOn = pen.kind == .words
                model.choose(.words)
                if wasOn || markup.texts.isEmpty { write(nil) }
            }
            EditChoice(title: "Bleistift", icon: "pencil", isOn: pen.kind == .pencil, width: Self.choice, id: "edit-pencil") { model.choose(.pencil) }
            EditChoice(title: "Füller", icon: "paintbrush.pointed", isOn: pen.kind == .fountain, width: Self.choice, id: "edit-fountain") { model.choose(.fountain) }
            EditChoice(title: "Lasso", icon: "lasso", isOn: pen.kind == .lasso, width: Self.choice, id: "edit-lasso") { model.choose(.lasso) }
        }
    }

    private var shapes: some View {
        Menu {
            Picker("Form", selection: Binding<EditShape.Kind?> { pen.kind == .shape ? pen.shape : nil } set: { new in
                guard let new else { return }
                model.pen.shape = new
                model.choose(.shape)
            }) {
                ForEach(EditShape.Kind.allCases, id: \.self) { Label($0.title, systemImage: $0.icon).tag(Optional($0)) }
            }
            .pickerStyle(.inline)
        } label: {
            let isOn = pen.kind == .shape
            EditChoiceLabel(title: isOn ? pen.shape.title : "Form", icon: isOn ? pen.shape.icon : "square.on.circle", isOn: isOn, width: Self.choice)
        }
        .accessibilityLabel("Form")
        .accessibilityValue(pen.kind == .shape ? Text(pen.shape.title) : Text(verbatim: ""))
        .accessibilityAddTraits(pen.kind == .shape ? .isSelected : [])
        .accessibilityIdentifier("edit-shape")
    }

    // MARK: Words

    private func write(_ words: EditMarkup.Words?) {
        (written, text, isWriting) = (words?.id, words?.text ?? "", true)
    }

    private func finish() {
        let clean = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard !clean.isEmpty else { return }
        if written != nil { return change(true) { $0.text = clean } }
        let area = EditMarkup.area(model.recipe.frame, of: model.size), part = model.shownPart
        var words = EditMarkup.Words(text: clean, center: CGPoint(x: part.midX * area.width, y: part.midY * area.height), size: 60 * max(part.width, part.height))
        words.paint(pen.color)
        model.change { $0.markup.texts.append(words) }
        model.selection = words.id
    }

    private func change(_ isFinal: Bool, _ edit: (inout EditMarkup.Words) -> Void) {
        model.change(isFinal: isFinal) { recipe in if let index = recipe.markup.texts.firstIndex(where: { $0.id == model.selection }) { edit(&recipe.markup.texts[index]) } }
    }
}

extension EditShape.Kind {
    var title: LocalizedStringKey {
        switch self {
        case .arrow: "Pfeil"
        case .line: "Linie"
        case .rectangle: "Rechteck"
        case .ellipse: "Kreis"
        }
    }

    var icon: String {
        switch self {
        case .arrow: "arrow.up.right"
        case .line: "line.diagonal"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        }
    }
}

// MARK: Parts

/// A color to choose. The check mark and the ring show the chosen one, not only its color.
private struct Swatch: View {
    /// `nil` is every color.
    let color: EditColor?
    let isOn: Bool

    var body: some View {
        ZStack {
            if let color { Circle().fill(Color(uiColor: color.ui)) } else { Circle().fill(AngularGradient(colors: Spectrum.hues, center: .center)) }
            Circle().strokeBorder(.white.opacity(0.4), lineWidth: 1)
            if isOn, let color { Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(color.isLight ? .black : .white) }
        }
        .frame(width: 28, height: 28)
        .overlay { if isOn { Circle().stroke(.white, lineWidth: 2).padding(-4) } }
        .frame(width: 44, height: 44)
        .contentShape(.rect)
    }
}

private enum Spectrum {
    static let hues = stride(from: 0.0, through: 1, by: 1.0 / 12).map { Color(hue: $0, saturation: 1, brightness: 1) }
}

/// How a line will look when the whole picture is shown, on something light and on something dark.
private struct LinePreview: View {
    let pen: EditPen

    var body: some View {
        HStack(spacing: 0) { Color(white: 0.8); Color(white: 0.25) }
            .overlay {
                Path { path in
                    path.move(to: CGPoint(x: 10, y: 28))
                    path.addCurve(to: CGPoint(x: 38, y: 20), control1: CGPoint(x: 20, y: 6), control2: CGPoint(x: 28, y: 42))
                }
                .stroke(Color(uiColor: pen.color.ui).opacity(pen.line.opacity), style: StrokeStyle(lineWidth: pen.width, lineCap: .round))
            }
            .frame(width: 48, height: 48)
            .clipShape(.rect(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line) }
            .accessibilityHidden(true)
    }
}

/// A slider with its name and value above, half as wide as the others.
private struct SmallSlider: View {
    let title: LocalizedStringKey
    let value: Double
    let range: ClosedRange<Double>
    let text: String
    let id: String
    let set: (_ value: Double, _ isFinal: Bool) -> Void
    @State private var moving: Double?

    var body: some View {
        VStack(spacing: 0) {
            SliderTitle(title: title, value: text)
            Slider(value: Binding { min(range.upperBound, max(range.lowerBound, moving ?? value)) } set: { moving = $0; set($0, false) }, in: range) { isEditing in
                if isEditing { return }
                if let moving { set(moving, true) }
                moving = nil
            }
            .accessibilityLabel(title)
            .accessibilityValue(text)
            .accessibilityIdentifier(id)
        }
    }
}

private struct SliderTitle: View {
    let title: LocalizedStringKey
    let value: String

    var body: some View {
        HStack(spacing: 5) {
            Text(title).foregroundStyle(Theme.muted)
            Text(value).fontWeight(.semibold).monospacedDigit()
        }
        .font(.brand(12, .medium, relativeTo: .caption))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .accessibilityHidden(true)
    }
}

private struct SmallChoice: View {
    let title: LocalizedStringKey
    let icon: String
    var isOn = false
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(height: 26)
                Text(title).font(.brand(12, .medium, relativeTo: .caption)).lineLimit(1).minimumScaleFactor(0.7).foregroundStyle(isOn ? .white : Theme.muted)
            }
            .frame(width: 66)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier(id)
        .accessibilityShowsLargeContentViewer { Label(title, systemImage: icon) }
    }
}

// MARK: Any color

/// Hue, saturation and brightness, right where the thickness is otherwise.
private struct ColorMixer: View {
    let color: EditColor
    let set: (_ color: EditColor, _ isFinal: Bool) -> Void
    /// Kept apart, because grey and black have no hue.
    @State private var parts = SIMD3<Double>(0, 1, 1)
    @State private var made: EditColor?

    var body: some View {
        let (hue, saturation, brightness) = (parts.x, parts.y, parts.z)
        HStack(spacing: 14) {
            MixSlider(title: "Farbton", value: hue, text: "\(Int((hue * 360).rounded()))°", colors: Spectrum.hues, id: "edit-hue") { mix(0, $0, $1) }
            MixSlider(title: "Sättigung", value: saturation, text: percent(saturation), colors: [Color(hue: hue, saturation: 0, brightness: max(0.3, brightness)), Color(hue: hue, saturation: 1, brightness: max(0.3, brightness))], id: "edit-saturation") { mix(1, $0, $1) }
            MixSlider(title: "Helligkeit", value: brightness, text: percent(brightness), colors: [.black, Color(hue: hue, saturation: saturation, brightness: 1)], id: "edit-brightness-color") { mix(2, $0, $1) }
        }
        .onChange(of: color, initial: true) { if color != made { read() } }
    }

    private func percent(_ value: Double) -> String { value.formatted(.percent.precision(.fractionLength(0))) }

    private func read() {
        var (hue, saturation, brightness): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        color.ui.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
        parts = SIMD3(saturation > 0 ? hue : parts.x, saturation, brightness)
    }

    private func mix(_ part: Int, _ value: Double, _ isFinal: Bool) {
        parts[part] = value
        let new = EditColor(UIColor(hue: parts.x, saturation: parts.y, brightness: parts.z, alpha: 1))
        made = new
        set(new, isFinal)
    }
}

private struct MixSlider: View {
    let title: LocalizedStringKey
    let value: Double
    let text: String
    let colors: [Color]
    let id: String
    let set: (_ value: Double, _ isFinal: Bool) -> Void

    private static let knob: CGFloat = 24

    var body: some View {
        VStack(spacing: 0) {
            SliderTitle(title: title, value: text)
            GeometryReader { space in
                let way = max(1, space.size.width - Self.knob)
                ZStack(alignment: .leading) {
                    Capsule().fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)).frame(height: 12)
                        .overlay { Capsule().strokeBorder(.white.opacity(0.3), lineWidth: 1) }
                    Circle().fill(.white).frame(width: Self.knob, height: Self.knob).shadow(color: .black.opacity(0.4), radius: 2)
                        .offset(x: way * value)
                }
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { set(part($0.location.x, way), false) }
                    .onEnded { set(part($0.location.x, way), true) })
            }
            .frame(height: 34)
        }
        .accessibilityElement()
        .accessibilityLabel(title)
        .accessibilityValue(text)
        .accessibilityAdjustableAction { set(min(1, max(0, value + ($0 == .increment ? 0.05 : -0.05))), true) }
        .accessibilityIdentifier(id)
    }

    private func part(_ x: CGFloat, _ way: CGFloat) -> Double { min(1, max(0, (x - Self.knob / 2) / way)) }
}
