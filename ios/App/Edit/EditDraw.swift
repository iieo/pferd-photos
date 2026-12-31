import PencilKit
import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// How far two fingers have pulled the picture up while drawing, and the shape that is just being made.
@Observable
final class DrawZoom {
    struct Preview {
        let shape: EditShape
        let width: CGFloat
        let color: Color
    }

    fileprivate(set) var scale: CGFloat = 1
    /// Of the upper left corner of the picture, from where it lies when all of it is shown.
    fileprivate(set) var offset = CGSize.zero
    fileprivate(set) var preview: Preview?

    fileprivate func show(_ scale: CGFloat, _ offset: CGSize) {
        if self.scale != scale { self.scale = scale }
        if self.offset != offset { self.offset = offset }
    }

    fileprivate func reset() {
        show(1, .zero)
        preview = nil
    }
}

/// Everything that is drawn or written, over the whole room, so that a small part can be large on the screen.
struct DrawLayer: View {
    let model: EditModel
    let zoom: DrawZoom
    let space: CGSize
    /// Of the picture when all of it is shown.
    let area: CGSize
    @State private var picked: (color: EditColor, place: CGPoint)?

    /// From the units of the markup to points on the screen, while all of the picture is shown.
    private var unit: CGFloat { area.width / max(1, model.shownPart.width * markup.width) }
    private var scale: CGFloat { unit * zoom.scale }
    private var markup: CGSize { EditMarkup.area(model.recipe.frame, of: model.size) }
    private var corner: CGPoint { CGPoint(x: model.shownPart.minX * markup.width, y: model.shownPart.minY * markup.height) }
    /// Where the picture lies now.
    private var shown: CGRect {
        CGRect(x: (space.width - area.width) / 2 + zoom.offset.width, y: (space.height - area.height) / 2 + zoom.offset.height, width: area.width * zoom.scale, height: area.height * zoom.scale)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            DrawCanvas(model: model, zoom: zoom, pen: model.pen, stored: model.recipe.markup.drawing, area: area, unit: unit, corner: corner)
                .accessibilityLabel("Zeichenfläche")
            writing
            // Lines end where the picture ends.
            Path { path in
                path.addRect(CGRect(origin: .zero, size: space))
                path.addRect(shown)
            }
            .fill(.black, style: FillStyle(eoFill: true))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            if model.pen.kind == .words { ForEach(model.recipe.markup.texts) { frame($0) }.allowsHitTesting(false) }
            if model.isPicking { picker }
        }
        .frame(width: space.width, height: space.height)
        .clipped()
        .contentShape(.interaction, .rect)
        .onDisappear { zoom.reset() }
    }

    private var writing: some View {
        let (texts, corner, scale, shown, preview) = (model.recipe.markup.texts, corner, scale, shown, zoom.preview)
        return Canvas { context, _ in
            context.translateBy(x: shown.minX, y: shown.minY)
            if let preview {
                var context = context
                context.scaleBy(x: zoom.scale, y: zoom.scale)
                context.stroke(Path(preview.shape.path(preview.width)), with: .color(preview.color), style: StrokeStyle(lineWidth: preview.width, lineCap: .round, lineJoin: .round))
            }
            context.withCGContext { canvas in
                canvas.scaleBy(x: scale, y: scale)
                canvas.translateBy(x: -corner.x, y: -corner.y)
                for words in texts { words.draw(in: canvas) }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: Words

    /// Fingers go to the canvas below, or a second one next to the words could not pull up the picture.
    private func frame(_ words: EditMarkup.Words) -> some View {
        let isSelected = model.selection == words.id
        let size = CGSize(width: max(44, words.bounds.width * scale + 8), height: max(44, words.bounds.height * scale + 8))
        let place = CGPoint(x: shown.minX + (words.center.x - corner.x) * scale, y: shown.minY + (words.center.y - corner.y) * scale)
        let line = StrokeStyle(lineWidth: isSelected ? 2 : 1, dash: isSelected ? [] : [4, 4])
        return RoundedRectangle(cornerRadius: 4)
            .strokeBorder(Color.white.opacity(isSelected ? 1 : 0.5), style: line)
            .frame(width: size.width, height: size.height)
            .rotationEffect(.degrees(words.angle))
            .position(place)
            .modifier(WordActions(text: words.text, isSelected: isSelected, select: { model.selection = words.id }, nudge: { model.place(words.id, at: CGPoint(x: words.center.x + $0, y: words.center.y + $1)) }))
    }

    // MARK: Color of the picture

    private var picker: some View {
        Color.clear
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { pick($0.location) }
                .onEnded { value in
                    pick(value.location)
                    if let picked { model.use(picked.color) }
                    (picked, model.isPicking) = (nil, false)
                })
            .overlay {
                if let picked {
                    // Above the finger, or below it at the top.
                    let place = CGPoint(x: min(space.width - 40, max(40, picked.place.x)), y: picked.place.y > 110 ? picked.place.y - 70 : picked.place.y + 70)
                    Circle().fill(Color(uiColor: picked.color.ui)).strokeBorder(.white, lineWidth: 4).frame(width: 64, height: 64)
                        .overlay { Circle().strokeBorder(.black.opacity(0.5), lineWidth: 1) }
                        .position(place)
                    Circle().stroke(.black, lineWidth: 3).stroke(.white, lineWidth: 1.5).frame(width: 14, height: 14).position(picked.place)
                }
            }
            .accessibilityElement()
            .accessibilityLabel("Farbe aus dem Bild nehmen")
            .accessibilityAddTraits(.allowsDirectInteraction)
            .accessibilityIdentifier("edit-pick-area")
    }

    private func pick(_ place: CGPoint) {
        let place = CGPoint(x: min(shown.maxX, max(shown.minX, place.x)), y: min(shown.maxY, max(shown.minY, place.y)))
        if let color = model.color(at: CGPoint(x: (place.x - shown.minX) / shown.width, y: (place.y - shown.minY) / shown.height)) { picked = (color, place) }
    }
}

private extension EditModel {
    /// The middle of words stays on the picture, otherwise they could not be reached anymore.
    func place(_ words: UUID, at center: CGPoint, isFinal: Bool = true) {
        let area = EditMarkup.area(recipe.frame, of: size), part = shownPart
        let center = CGPoint(x: min(part.maxX * area.width, max(part.minX * area.width, center.x)), y: min(part.maxY * area.height, max(part.minY * area.height, center.y)))
        change(isFinal: isFinal) { recipe in if let index = recipe.markup.texts.firstIndex(where: { $0.id == words }) { recipe.markup.texts[index].center = center } }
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

// MARK: PencilKit

/// The canvas fills the whole room. Its content is as large as the picture, which follows its zoom.
private struct DrawCanvas: UIViewRepresentable {
    let model: EditModel
    let zoom: DrawZoom
    let pen: EditPen
    let stored: Data?
    let area: CGSize
    let unit: CGFloat
    let corner: CGPoint

    func makeCoordinator() -> Coordinator { Coordinator(model, zoom) }

    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = Board()
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.accessibilityIdentifier = "edit-canvas"
        canvas.drawingPolicy = .anyInput
        canvas.panGestureRecognizer.minimumNumberOfTouches = 2
        // In the dark appearance PencilKit would turn black into white.
        canvas.overrideUserInterfaceStyle = .light
        canvas.contentInsetAdjustmentBehavior = .never
        (canvas.minimumZoomScale, canvas.maximumZoomScale) = (1, 8)
        // The picture could not follow the way back from beyond the limits.
        (canvas.bounces, canvas.bouncesZoom) = (false, false)
        (canvas.showsHorizontalScrollIndicator, canvas.showsVerticalScrollIndicator) = (false, false)
        context.coordinator.attach(canvas)
        return canvas
    }

    func updateUIView(_ canvas: PKCanvasView, context: Context) {
        let coordinator = context.coordinator
        coordinator.load(stored, unit: unit, corner: corner)
        coordinator.fit(area)
        coordinator.take(pen)
    }

    static func dismantleUIView(_ canvas: PKCanvasView, coordinator: Coordinator) { coordinator.leave() }

    final class Board: PKCanvasView {
        var onResize: () -> Void = {}
        private var known = CGSize.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != known else { return }
            known = bounds.size
            onResize()
        }
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate, UIGestureRecognizerDelegate, UIPencilInteractionDelegate {
        private let model: EditModel
        private let zoom: DrawZoom
        private weak var canvas: PKCanvasView?
        private var area = CGSize.zero
        private var unit: CGFloat = 1
        private var corner = CGPoint.zero
        private var pen: EditPen?
        /// What the canvas shows, as it is stored and as PencilKit has it.
        private var shown: Data?
        private var drawn = PKDrawing() { didSet { describe() } }
        private var isLoading = false
        private var isFitting = false
        private var isUsingTool = false
        private var isUnfinished = false
        /// Takes the place of the line that is still being drawn.
        private var held: (stroke: PKStroke, count: Int)?
        private var forgetting: Task<Void, Never>?
        private lazy var shaping = FingerDrag(target: self, action: #selector(makeShape))
        private lazy var tapping = UITapGestureRecognizer(target: self, action: #selector(chooseWords))
        private lazy var moving = FingerDrag(target: self, action: #selector(moveWords))
        /// The words under the finger, and where they were.
        private var moved: (id: UUID, center: CGPoint)?
        private lazy var holding = HoldWatcher()

        init(_ model: EditModel, _ zoom: DrawZoom) { (self.model, self.zoom) = (model, zoom) }

        func attach(_ canvas: Board) {
            self.canvas = canvas
            canvas.delegate = self
            canvas.onResize = { [weak self] in
                guard let self else { return }
                fit()
                put(drawn)
            }
            shaping.delegate = self
            moving.delegate = self
            holding.delegate = self
            holding.onHold = { [weak self] in self?.hold($0) }
            holding.onMoveOn = { [weak self] in self?.forget() }
            holding.onEnd = { [weak self] in self?.forget(after: 1) }
            for recognizer in [shaping, tapping, moving, holding] { canvas.addGestureRecognizer(recognizer) }
            canvas.addInteraction(UIPencilInteraction(delegate: self))
        }

        func leave() { forgetting?.cancel() }

        // MARK: Drawing

        func load(_ stored: Data?, unit: CGFloat, corner: CGPoint) {
            guard shown != stored || self.unit != unit || self.corner != corner else { return }
           
            (shown, self.unit, self.corner) = (stored, unit, corner)
            let lines = stored.flatMap { try? PKDrawing(data: $0) } ?? PKDrawing()
            put(lines.transformed(using: CGAffineTransform(translationX: -corner.x, y: -corner.y).concatenating(CGAffineTransform(scaleX: unit, y: unit))))
        }

        private func put(_ drawing: PKDrawing) {
            guard let canvas else { return }
            drawn = drawing
            // PencilKit does not always paint what it got before it had a size.
            guard canvas.bounds.width > 0 else { return }
            isLoading = true
            canvas.drawing = drawing
            drawn = canvas.drawing
            isLoading = false
        }

        func canvasViewDidBeginUsingTool(_ canvas: PKCanvasView) { isUsingTool = true }

        func canvasViewDidEndUsingTool(_ canvas: PKCanvasView) {
            isUsingTool = false
            guard isUnfinished else { return }
            isUnfinished = false
            model.change { _ in }
        }

        func canvasViewDrawingDidChange(_ canvas: PKCanvasView) {
           
            guard !isLoading, canvas.drawing != drawn else { return }
            if let held {
                forget()
                var drawing = canvas.drawing
                if drawing.strokes.count == held.count + 1 {
                    drawing.strokes[held.count] = held.stroke
                    put(drawing)
                }
            }
            drawn = canvas.drawing
            store()
        }

        private func store() {
            guard unit > 0 else { return }
            let lines = drawn.transformed(using: CGAffineTransform(scaleX: 1 / unit, y: 1 / unit).concatenating(CGAffineTransform(translationX: corner.x, y: corner.y)))
            let data = lines.strokes.isEmpty ? nil : lines.dataRepresentation()
           
            guard data != model.recipe.markup.drawing else { return }
            shown = data
            // The eraser changes the drawing many times on its way. That is one step.
            isUnfinished = isUsingTool
            model.change(isFinal: !isUsingTool) { $0.markup.drawing = data }
        }

        /// For VoiceOver: how much is drawn, and how far the picture is pulled up.
        private func describe() {
            guard let canvas else { return }
            let lines = String(localized: "\(drawn.strokes.count) Striche")
            canvas.accessibilityValue = canvas.zoomScale > 1.001 ? "\(lines), \(Double(canvas.zoomScale).formatted(.percent.precision(.fractionLength(0))))" : lines
        }

        // MARK: Tools

        func take(_ pen: EditPen) {
            guard let canvas, self.pen != pen else { return }
            // A new lasso would drop what is chosen with the old one.
            if self.pen?.kind != .lasso || pen.kind != .lasso { canvas.tool = pen.tool }
            self.pen = pen
            canvas.drawingGestureRecognizer.isEnabled = pen.kind != .shape && pen.kind != .words
            shaping.isEnabled = pen.kind == .shape
            (tapping.isEnabled, moving.isEnabled) = (pen.kind == .words, pen.kind == .words)
            holding.isEnabled = pen.kind.ink != nil
        }

        private func toMarkup(_ place: CGPoint) -> CGPoint {
            let scale = unit * (canvas?.zoomScale ?? 1)
            return CGPoint(x: place.x / scale + corner.x, y: place.y / scale + corner.y)
        }

        private func words(at place: CGPoint) -> EditMarkup.Words? {
            let scale = unit * (canvas?.zoomScale ?? 1), place = toMarkup(place)
            return model.recipe.markup.texts.last { $0.isHit(at: place, reach: 22 / scale) }
        }

        @objc private func chooseWords(_ tap: UITapGestureRecognizer) { model.selection = words(at: tap.location(in: canvas))?.id }

        @objc private func moveWords(_ drag: FingerDrag) {
            if drag.state == .began {
                moved = words(at: drag.start).map { ($0.id, $0.center) }
                if let moved { model.selection = moved.id }
            }
            guard let moved else { return }
            let (from, to) = (toMarkup(drag.start), toMarkup(drag.end))
            switch drag.state {
            case .began, .changed: model.place(moved.id, at: CGPoint(x: moved.center.x + to.x - from.x, y: moved.center.y + to.y - from.y), isFinal: false)
            case .ended:
                model.place(moved.id, at: CGPoint(x: moved.center.x + to.x - from.x, y: moved.center.y + to.y - from.y))
                self.moved = nil
            default:
                model.place(moved.id, at: moved.center)
                self.moved = nil
            }
        }

        @objc private func makeShape(_ drag: FingerDrag) {
            guard let canvas, let pen else { return }
            let (start, end, scale) = (drag.start, drag.end, canvas.zoomScale)
            let shape = EditShape(kind: pen.shape, from: CGPoint(x: start.x / scale, y: start.y / scale), to: CGPoint(x: end.x / scale, y: end.y / scale)).snapped
            switch drag.state {
            case .began, .changed: show(shape, pen)
            case .ended:
                zoom.preview = nil
                guard shape.length >= 6 else { return }
                put(PKDrawing(strokes: canvas.drawing.strokes + [stroke(shape, pen)]))
                store()
            default: zoom.preview = nil
            }
        }

        private func show(_ shape: EditShape, _ pen: EditPen) {
            zoom.preview = .init(shape: shape, width: pen.width, color: Color(uiColor: pen.color.ui.withAlphaComponent(pen.line.opacity)))
        }

        private func stroke(_ shape: EditShape, _ pen: EditPen) -> PKStroke { shape.stroke(pen.color, opacity: pen.line.opacity, width: pen.width) }

        // MARK: Resting at the end of a line

        private func hold(_ points: [CGPoint]) {
            guard let canvas, let pen, let shape = EditShape.find(in: points.map { CGPoint(x: $0.x / canvas.zoomScale, y: $0.y / canvas.zoomScale) }) else { return }
            forgetting?.cancel()
            held = (stroke(shape, pen), canvas.drawing.strokes.count)
            show(shape, pen)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }

        private func forget() {
            forgetting?.cancel()
            guard held != nil else { return }
            (held, zoom.preview) = (nil, nil)
        }

        /// PencilKit hands over the finished line a moment after the finger is gone.
        private func forget(after seconds: Double) {
            guard held != nil else { return }
            forgetting?.cancel()
            forgetting = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { self?.forget() }
            }
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        // MARK: Zoom

        func fit(_ area: CGSize) {
            guard self.area != area else { return }
            self.area = area
            fit()
        }

        /// Shows the whole picture, in the middle.
        private func fit() {
            guard let canvas, canvas.bounds.width > 0, area.width > 0 else { return }
            isFitting = true
            canvas.zoomScale = 1
            canvas.contentSize = area
            center()
            canvas.contentOffset = CGPoint(x: -canvas.contentInset.left, y: -canvas.contentInset.top)
            isFitting = false
            zoom.show(1, .zero)
            describe()
        }

        private func center() {
            guard let canvas else { return }
            let (x, y) = (max(0, (canvas.bounds.width - area.width * canvas.zoomScale) / 2), max(0, (canvas.bounds.height - area.height * canvas.zoomScale) / 2))
            let insets = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
            if canvas.contentInset != insets { canvas.contentInset = insets }
        }

        private func follow() {
            guard let canvas, !isFitting else { return }
            let home = CGPoint(x: (canvas.bounds.width - area.width) / 2, y: (canvas.bounds.height - area.height) / 2)
            zoom.show(canvas.zoomScale, CGSize(width: -canvas.contentOffset.x - home.x, height: -canvas.contentOffset.y - home.y))
        }

        /// Almost back is back.
        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            if scale < 1.08 { fit() }
            describe()
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            let size = CGSize(width: area.width * scrollView.zoomScale, height: area.height * scrollView.zoomScale)
            if abs(scrollView.contentSize.width - size.width) > 1 || abs(scrollView.contentSize.height - size.height) > 1 { scrollView.contentSize = size }
            center()
            follow()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) { follow() }

        // MARK: Apple Pencil

        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) { act(UIPencilInteraction.preferredTapAction) }

        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
            if squeeze.phase == .ended { act(UIPencilInteraction.preferredSqueezeAction) }
        }

        private func act(_ action: UIPencilPreferredAction) {
            switch action {
            case .switchEraser: model.switchEraser()
            case .switchPrevious: model.choosePenBefore()
            default: break
            }
        }
    }
}

/// Notices when a finger rests at the end of its line. It never takes a touch away from the canvas.
private final class HoldWatcher: UIGestureRecognizer {
    var onHold: ([CGPoint]) -> Void = { _ in }
    var onMoveOn: () -> Void = {}
    var onEnd: () -> Void = {}
    private var points: [CGPoint] = []
    private var rest = CGPoint.zero
    private var waiting: Task<Void, Never>?

    init() {
        super.init(target: nil, action: nil)
        (cancelsTouchesInView, delaysTouchesBegan, delaysTouchesEnded) = (false, false, false)
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard points.isEmpty, touches.count == 1, let touch = touches.first else { return stop() }
        rest = touch.location(in: view)
        points = [rest]
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard !points.isEmpty, let touch = touches.first else { return }
        let place = touch.location(in: view)
        guard hypot(place.x - rest.x, place.y - rest.y) > 5 else { return }
        for part in event.coalescedTouches(for: touch) ?? [touch] { points.append(part.location(in: view)) }
        rest = place
        onMoveOn()
        waiting?.cancel()
        waiting = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(550))
            if !Task.isCancelled, let self { onHold(points) }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        waiting?.cancel()
        onEnd()
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { stop() }

    private func stop() {
        waiting?.cancel()
        onMoveOn()
        state = .failed
    }

    override func reset() {
        super.reset()
        waiting?.cancel()
        points = []
    }
}

/// One finger from the first touch on, not only from where the system is sure that it moves. A second finger means the picture, not a shape.
private final class FingerDrag: UIGestureRecognizer {
    private(set) var start = CGPoint.zero
    private(set) var end = CGPoint.zero
    private var finger: UITouch?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard finger == nil, touches.count == 1, let touch = touches.first else {
            state = state == .possible ? .failed : .cancelled
            return
        }
        finger = touch
        start = touch.location(in: view)
        end = start
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let finger, touches.contains(finger) else { return }
        end = finger.location(in: view)
        if state != .possible { state = .changed } else if hypot(end.x - start.x, end.y - start.y) > 4 { state = .began }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let finger, touches.contains(finger) else { return }
        end = finger.location(in: view)
        state = state == .possible ? .failed : .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = state == .possible ? .failed : .cancelled }

    override func reset() {
        super.reset()
        finger = nil
    }
}
