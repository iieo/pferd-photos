import AVFoundation
import PencilKit
import SwiftUI

/// The picture with what belongs to the current tool on top of it.
struct EditStage: View {
    let model: EditModel
    @State private var isHolding = false

    var body: some View {
        GeometryReader { space in
            let margin: CGFloat = model.tool == .crop ? 26 : 12
            let area = fitted(CGSize(width: max(1, space.size.width - margin * 2), height: max(1, space.size.height - margin * 2)))
            ZStack {
                picture
                    .frame(width: area.width, height: area.height)
                    .accessibilityElement()
                    .accessibilityLabel(DateText.accessibilityLabel(for: model.item))
                    .accessibilityAddTraits(.isImage)
                    .accessibilityAction(named: model.showsBefore ? "Bearbeitung zeigen" : "Vorher zeigen") { model.showsBefore.toggle() }
                    .accessibilityIdentifier("edit-picture")
                    .gesture(hold, isEnabled: [.look, .live, .trim].contains(model.tool))
                switch model.tool {
                case .crop: CropFrame(model: model, area: area)
                case .cover: CoverLayer(model: model, area: area)
                case .draw: DrawLayer(model: model, area: area)
                default: EmptyView()
                }
            }
            .frame(width: area.width, height: area.height)
            .position(x: space.size.width / 2, y: space.size.height / 2)
            .overlay(alignment: .top) {
                if model.showsBefore { Text("Vorher").font(.brand(14, .semibold)).foregroundStyle(.black).padding(.horizontal, 14).padding(.vertical, 6).background(.white, in: .capsule).padding(.top, 8).accessibilityHidden(true) }
            }
        }
    }

    @ViewBuilder
    private var picture: some View {
        if let player = model.player { PlayerView(player: player) } else if let picture = model.picture { Image(uiImage: picture).resizable().accessibilityIgnoresInvertColors() } else { Color.clear }
    }

    private var hold: some Gesture {
        LongPressGesture(minimumDuration: 0.15).sequenced(before: DragGesture(minimumDistance: 0))
            .onChanged { if case .second(true, _) = $0, !isHolding { (isHolding, model.showsBefore) = (true, true) } }
            .onEnded { _ in (isHolding, model.showsBefore) = (false, false) }
    }

    private func fitted(_ space: CGSize) -> CGSize {
        let size = model.shownSize
        guard size.width > 0, size.height > 0 else { return space }
        let scale = min(space.width / size.width, space.height / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
}

private struct PlayerView: UIViewRepresentable {
    let player: AVPlayer

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        (view.layer as? AVPlayerLayer)?.player = player
        (view.layer as? AVPlayerLayer)?.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {}
}

// MARK: Crop

/// The chosen part. Corners, edges and the inside can be pulled, and every edge can be moved without pulling.
private struct CropFrame: View {
    let model: EditModel
    let area: CGSize
    @State private var start: CGRect?

    private static let handles: [EditFrame.Edges] = [[.left, .top], [.right, .top], [.right, .bottom], [.left, .bottom], .left, .right, .top, .bottom]
    private static let reach: CGFloat = 44

    var body: some View {
        let cut = model.recipe.frame.cut(of: model.size)
        let rect = CGRect(x: cut.minX * area.width, y: cut.minY * area.height, width: cut.width * area.width, height: cut.height * area.height)
        ZStack(alignment: .topLeading) {
            Path { path in
                path.addRect(CGRect(origin: .zero, size: area))
                path.addRect(rect)
            }
            .fill(.black.opacity(0.6), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)
            Path { path in
                for part in [1.0 / 3, 2.0 / 3] {
                    path.move(to: CGPoint(x: rect.minX + rect.width * part, y: rect.minY)); path.addLine(to: CGPoint(x: rect.minX + rect.width * part, y: rect.maxY))
                    path.move(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * part)); path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * part))
                }
            }
            .stroke(.white.opacity(0.4), lineWidth: 0.5)
            .allowsHitTesting(false)
            Rectangle().strokeBorder(.white, lineWidth: 1.5).contentShape(.rect)
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
                .gesture(pull([], cut))
                .accessibilityHidden(true)
            ForEach(Self.handles, id: \.rawValue) { edges in
                let isCorner = edges.rawValue.nonzeroBitCount == 2
                let x = edges.contains(.left) ? rect.minX : edges.contains(.right) ? rect.maxX : rect.midX
                let y = edges.contains(.top) ? rect.minY : edges.contains(.bottom) ? rect.maxY : rect.midY
                let isUpright = !edges.isDisjoint(with: [.left, .right])
                Group {
                    if isCorner { Circle().fill(.white).frame(width: 18, height: 18) } else { Capsule().fill(.white).frame(width: isUpright ? 5 : 30, height: isUpright ? 30 : 5) }
                }
                .frame(width: Self.reach, height: Self.reach)
                .contentShape(.rect)
                .position(x: x, y: y)
                .gesture(pull(edges, cut))
                .accessibilityElement()
                .accessibilityHidden(isCorner)
                .accessibilityLabel(name(edges))
                .accessibilityValue(value(edges, cut))
                .accessibilityAdjustableAction { direction in nudge(edges, direction == .increment ? 0.02 : -0.02, cut) }
                .accessibilityIdentifier("crop-\(edges.rawValue)")
            }
        }
        .frame(width: area.width, height: area.height)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ausschnitt")
    }

    private func pull(_ edges: EditFrame.Edges, _ cut: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { move(edges, $0.translation, isFinal: false, cut) }
            .onEnded { move(edges, $0.translation, isFinal: true, cut); start = nil }
    }

    private func move(_ edges: EditFrame.Edges, _ way: CGSize, isFinal: Bool, _ cut: CGRect) {
        let from = start ?? cut
        start = from
        model.change(isFinal: isFinal) { $0.frame.pull(edges, from: from, by: CGSize(width: way.width / area.width, height: way.height / area.height), of: model.size) }
    }

    /// Up makes the part larger.
    private func nudge(_ edges: EditFrame.Edges, _ step: Double, _ cut: CGRect) {
        let way = CGSize(width: edges.contains(.left) ? -step : edges.contains(.right) ? step : 0, height: edges.contains(.top) ? -step : edges.contains(.bottom) ? step : 0)
        model.change { $0.frame.pull(edges, from: cut, by: way, of: model.size) }
    }

    private func name(_ edges: EditFrame.Edges) -> LocalizedStringKey {
        edges == .left ? "Linker Rand" : edges == .right ? "Rechter Rand" : edges == .top ? "Oberer Rand" : "Unterer Rand"
    }

    private func value(_ edges: EditFrame.Edges, _ cut: CGRect) -> String {
        let off = edges == .left ? cut.minX : edges == .right ? 1 - cut.maxX : edges == .top ? cut.minY : 1 - cut.maxY
        return String(localized: "\(Int((off * 100).rounded())) Prozent abgeschnitten")
    }
}

// MARK: Covers

private struct CoverLayer: View {
    let model: EditModel
    let area: CGSize
    @State private var start: CGRect?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(.rect).onTapGesture { model.selection = nil }.accessibilityHidden(true)
            ForEach(Array(model.recipe.covers.enumerated()), id: \.element.id) { index, cover in
                let points = cover.corners.map(toScreen)
                outline(index, cover, points)
                if model.selection == cover.id { grips(cover, CGRect(around: points)) }
            }
        }
        .frame(width: area.width, height: area.height)
    }

    private func outline(_ index: Int, _ cover: EditCover, _ points: [CGPoint]) -> some View {
        let isSelected = model.selection == cover.id
        let shape = Path { path in
            path.addLines(points)
            path.closeSubpath()
        }
        let line = StrokeStyle(lineWidth: isSelected ? 2 : 1, dash: isSelected ? [] : [4, 4])
        return shape.stroke(Color.white, style: line)
            .background { shape.fill(Color.white.opacity(0.001)) }
            .contentShape(shape)
            .onTapGesture { model.selection = cover.id }
            .gesture(drag(cover, corner: nil))
            .modifier(CoverActions(index: index, isSelected: isSelected, select: { model.selection = cover.id }, nudge: { nudge(cover, x: $0, y: $1, grow: $2) }))
    }

    private func grips(_ cover: EditCover, _ rect: CGRect) -> some View {
        ForEach(0..<4, id: \.self) { corner in
            Circle().fill(.white).frame(width: 16, height: 16).frame(width: 44, height: 44).contentShape(.rect)
                .position(rect.corners[corner])
                .gesture(drag(cover, corner: corner))
                .accessibilityHidden(true)
        }
    }

    private func toScreen(_ point: CGPoint) -> CGPoint {
        let part = model.shownPart, box = model.recipe.frame.toBox(point, of: model.size)
        return CGPoint(x: (box.x - part.minX) / part.width * area.width, y: (box.y - part.minY) / part.height * area.height)
    }

    private func toOriginal(_ point: CGPoint) -> CGPoint {
        let part = model.shownPart
        return model.recipe.frame.toOriginal(CGPoint(x: part.minX + point.x / area.width * part.width, y: part.minY + point.y / area.height * part.height), of: model.size)
    }

    private func drag(_ cover: EditCover, corner: Int?) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { move(cover, corner, $0.translation, isFinal: false) }
            .onEnded { move(cover, corner, $0.translation, isFinal: true); start = nil }
    }

    private func move(_ cover: EditCover, _ corner: Int?, _ way: CGSize, isFinal: Bool) {
        model.selection = cover.id
        let from = start ?? CGRect(around: cover.corners.map(toScreen))
        start = from
        var rect = from
        if let corner {
            let fixed = from.corners[(corner + 2) % 4], moved = from.corners[corner]
            rect = CGRect(around: [fixed, CGPoint(x: moved.x + way.width, y: moved.y + way.height)])
            rect.size = CGSize(width: max(12, rect.width), height: max(12, rect.height))
        } else {
            // Its middle stays on the picture, otherwise it could not be reached anymore.
            rect.origin.x = min(area.width, max(0, from.midX + way.width)) - from.width / 2
            rect.origin.y = min(area.height, max(0, from.midY + way.height)) - from.height / 2
        }
        put(rect, cover, isFinal: isFinal)
    }

    private func nudge(_ cover: EditCover, x: CGFloat, y: CGFloat, grow: CGFloat) {
        let rect = CGRect(around: cover.corners.map(toScreen)).offsetBy(dx: x * area.width, dy: y * area.height).insetBy(dx: -grow * area.width, dy: -grow * area.height)
        guard rect.width >= 12, rect.height >= 12 else { return }
        put(rect, cover, isFinal: true)
    }

    private func put(_ rect: CGRect, _ cover: EditCover, isFinal: Bool) {
        let corners = rect.corners.map(toOriginal)
        model.change(isFinal: isFinal) { recipe in if let index = recipe.covers.firstIndex(where: { $0.id == cover.id }) { recipe.covers[index].corners = corners } }
    }
}

/// Everything a finger can do with a cover, without dragging.
private struct CoverActions: ViewModifier {
    let index: Int
    let isSelected: Bool
    let select: () -> Void
    let nudge: (_ x: CGFloat, _ y: CGFloat, _ grow: CGFloat) -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityElement()
            .accessibilityLabel("Verdeckte Stelle \(index + 1)")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { select() }
            .accessibilityAction(named: "Nach links") { nudge(-0.04, 0, 0) }
            .accessibilityAction(named: "Nach rechts") { nudge(0.04, 0, 0) }
            .accessibilityAction(named: "Nach oben") { nudge(0, -0.04, 0) }
            .accessibilityAction(named: "Nach unten") { nudge(0, 0.04, 0) }
            .accessibilityAction(named: "Größer") { nudge(0, 0, 0.02) }
            .accessibilityAction(named: "Kleiner") { nudge(0, 0, -0.02) }
            .accessibilityIdentifier("cover-\(index)")
    }
}

// MARK: Lines and words

private struct DrawLayer: View {
    let model: EditModel
    let area: CGSize
    @State private var start: CGPoint?

    /// From the units of the markup to points on the screen.
    private var scale: CGFloat { area.width / max(1, model.shownPart.width * markup.width) }
    private var markup: CGSize { EditMarkup.area(model.recipe.frame, of: model.size) }
    private var corner: CGPoint { CGPoint(x: model.shownPart.minX * markup.width, y: model.shownPart.minY * markup.height) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas(model: model, scale: scale, corner: corner)
                .allowsHitTesting(model.pen.kind != .words)
                .accessibilityLabel("Zeichenfläche")
            if model.pen.kind == .words {
                Color.clear.contentShape(.rect).onTapGesture { model.selection = nil }.accessibilityHidden(true)
                ForEach(model.recipe.markup.texts) { frame($0) }
            }
        }
        .frame(width: area.width, height: area.height)
    }

    private func frame(_ words: EditMarkup.Words) -> some View {
        let isSelected = model.selection == words.id
        let size = CGSize(width: max(44, words.bounds.width * scale + 8), height: max(44, words.bounds.height * scale + 8))
        let place = CGPoint(x: (words.center.x - corner.x) * scale, y: (words.center.y - corner.y) * scale)
        let line = StrokeStyle(lineWidth: isSelected ? 2 : 1, dash: isSelected ? [] : [4, 4])
        return RoundedRectangle(cornerRadius: 4)
            .strokeBorder(Color.white.opacity(isSelected ? 1 : 0.5), style: line)
            .contentShape(.rect)
            .frame(width: size.width, height: size.height)
            .rotationEffect(.degrees(words.angle))
            .position(place)
            .onTapGesture { model.selection = words.id }
            .gesture(drag(words))
            .modifier(WordActions(text: words.text, isSelected: isSelected, select: { model.selection = words.id }, nudge: { put(words, CGPoint(x: words.center.x + $0, y: words.center.y + $1), isFinal: true) }))
    }

    private func drag(_ words: EditMarkup.Words) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { move(words, $0.translation, isFinal: false) }
            .onEnded { move(words, $0.translation, isFinal: true); start = nil }
    }

    private func move(_ words: EditMarkup.Words, _ way: CGSize, isFinal: Bool) {
        model.selection = words.id
        let from = start ?? words.center
        start = from
        put(words, CGPoint(x: from.x + way.width / scale, y: from.y + way.height / scale), isFinal: isFinal)
    }

    private func put(_ words: EditMarkup.Words, _ center: CGPoint, isFinal: Bool) {
        let area = CGRect(origin: corner, size: CGSize(width: model.shownPart.width * markup.width, height: model.shownPart.height * markup.height))
        let center = CGPoint(x: min(area.maxX, max(area.minX, center.x)), y: min(area.maxY, max(area.minY, center.y)))
        model.change(isFinal: isFinal) { recipe in if let index = recipe.markup.texts.firstIndex(where: { $0.id == words.id }) { recipe.markup.texts[index].center = center } }
    }
}

private struct WordActions: ViewModifier {
    let text: String
    let isSelected: Bool
    let select: () -> Void
    let nudge: (_ x: CGFloat, _ y: CGFloat) -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityElement()
            .accessibilityLabel(text)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { select() }
            .accessibilityAction(named: "Nach links") { nudge(-40, 0) }
            .accessibilityAction(named: "Nach rechts") { nudge(40, 0) }
            .accessibilityAction(named: "Nach oben") { nudge(0, -40) }
            .accessibilityAction(named: "Nach unten") { nudge(0, 40) }
    }
}

private struct Canvas: UIViewRepresentable {
    let model: EditModel
    let scale: CGFloat
    let corner: CGPoint

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = PKCanvasView()
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.drawingPolicy = .anyInput
        canvas.isScrollEnabled = false
        // In the dark appearance PencilKit would turn black into white.
        canvas.overrideUserInterfaceStyle = .light
        canvas.delegate = context.coordinator
        return canvas
    }

    func updateUIView(_ canvas: PKCanvasView, context: Context) {
        let coordinator = context.coordinator
        (coordinator.model, coordinator.scale, coordinator.corner) = (model, scale, corner)
        let stored = model.recipe.markup.drawing
        if coordinator.shown != stored || coordinator.shownScale != scale || coordinator.shownCorner != corner {
            (coordinator.shown, coordinator.shownScale, coordinator.shownCorner) = (stored, scale, corner)
            coordinator.isLoading = true
            canvas.drawing = (stored.flatMap { try? PKDrawing(data: $0) } ?? PKDrawing()).transformed(using: CGAffineTransform(translationX: -corner.x, y: -corner.y).concatenating(CGAffineTransform(scaleX: scale, y: scale)))
            coordinator.isLoading = false
        }
        let pen = model.pen
        let color = pen.isLight ? UIColor.white : .black
        canvas.tool = switch pen.kind {
        case .eraser: PKEraserTool(.vector)
        case .marker: PKInkingTool(.marker, color: color.withAlphaComponent(0.5), width: pen.width * 3 * scale)
        default: PKInkingTool(.pen, color: color, width: pen.width * scale)
        }
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        var model: EditModel?
        var scale: CGFloat = 1
        var corner = CGPoint.zero
        var shown: Data?
        var shownScale: CGFloat = 0
        var shownCorner = CGPoint.zero
        var isLoading = false

        func canvasViewDrawingDidChange(_ canvas: PKCanvasView) {
            guard !isLoading, let model, scale > 0 else { return }
            let lines = canvas.drawing.transformed(using: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale).concatenating(CGAffineTransform(translationX: corner.x, y: corner.y)))
            let data = lines.strokes.isEmpty ? nil : lines.dataRepresentation()
            guard data != model.recipe.markup.drawing else { return }
            shown = data
            model.change { $0.markup.drawing = data }
        }
    }
}

struct DrawControls: View {
    @Bindable var model: EditModel
    @State private var isWriting = false
    @State private var text = ""
    @State private var written: UUID?

    private var selected: EditMarkup.Words? { model.recipe.markup.texts.first { $0.id == model.selection } }

    var body: some View {
        VStack(spacing: 8) {
            if let selected {
                EditSlider(title: "Größe", value: selected.size, range: 20...200, home: 60, step: 1, text: { Int($0.rounded()).formatted() }, id: "edit-slider") { value, isFinal in change(isFinal) { $0.size = value } }.id("size")
            } else if model.pen.kind == .pen || model.pen.kind == .marker {
                EditSlider(title: "Strichstärke", value: model.pen.width, range: 2...40, home: 8, step: 1, text: { Int($0.rounded()).formatted() }, id: "edit-slider") { value, _ in model.pen.width = value }.id("width")
            } else {
                // Only its room, or the picture would grow under the finger.
                EditSlider(title: "Strichstärke", value: model.pen.width, range: 2...40, home: 8, step: 1, text: { _ in " " }, id: "edit-slider") { _, _ in }.hidden()
            }
            EditRow {
                EditChoice(title: "Stift", icon: "pencil.tip", isOn: model.pen.kind == .pen, id: "edit-pen") { choose(.pen) }
                EditChoice(title: "Marker", icon: "highlighter", isOn: model.pen.kind == .marker, id: "edit-marker") { choose(.marker) }
                EditChoice(title: "Radierer", icon: "eraser", isOn: model.pen.kind == .eraser, id: "edit-eraser") { choose(.eraser) }
                EditChoice(title: "Text", icon: "textformat", isOn: model.pen.kind == .words, id: "edit-text") {
                    choose(.words)
                    write(nil)
                }
                // Keeps its place for the eraser as well, the others would move otherwise.
                let isLight = selected?.isLight ?? model.pen.isLight, hasInk = model.pen.kind != .eraser
                EditChoice(title: isLight ? "Weiß" : "Schwarz", icon: isLight ? "circle.fill" : "circle", id: "edit-ink") {
                    model.pen.isLight = !isLight
                    if selected != nil { change(true) { $0.isLight = !isLight } }
                }
                .opacity(hasInk ? 1 : 0)
                .disabled(!hasInk)
                .accessibilityHidden(!hasInk)
                if let selected {
                    EditChoice(title: "Hintergrund", icon: "a.square.fill", isOn: selected.hasPlate, id: "edit-plate") { change(true) { $0.hasPlate.toggle() } }
                    EditChoice(title: "Ändern", icon: "character.cursor.ibeam", id: "edit-rewrite") { write(selected) }
                    EditChoice(title: "Entfernen", icon: "trash", id: "edit-remove-text") {
                        model.change { recipe in recipe.markup.texts.removeAll { $0.id == selected.id } }
                        model.selection = nil
                    }
                }
            }
        }
        .alert(written == nil ? "Text hinzufügen" : "Text ändern", isPresented: $isWriting) {
            TextField("Text", text: $text).accessibilityIdentifier("edit-words")
            Button("Fertig", action: finish)
            Button("Abbrechen", role: .cancel) {}
        }
    }

    private func choose(_ kind: EditModel.Pen.Kind) {
        model.pen.kind = kind
        if kind != .words { model.selection = nil }
    }

    private func write(_ words: EditMarkup.Words?) {
        (written, text, isWriting) = (words?.id, words?.text ?? "", true)
    }

    private func finish() {
        let clean = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard !clean.isEmpty else { return }
        if written != nil { return change(true) { $0.text = clean } }
        let area = EditMarkup.area(model.recipe.frame, of: model.size), part = model.shownPart
        let words = EditMarkup.Words(text: clean, center: CGPoint(x: part.midX * area.width, y: part.midY * area.height), size: 60 * max(part.width, part.height), isLight: model.pen.isLight)
        model.change { $0.markup.texts.append(words) }
        model.selection = words.id
    }

    private func change(_ isFinal: Bool, _ edit: (inout EditMarkup.Words) -> Void) {
        model.change(isFinal: isFinal) { recipe in if let index = recipe.markup.texts.firstIndex(where: { $0.id == model.selection }) { edit(&recipe.markup.texts[index]) } }
    }
}
