import AVFoundation
import SwiftUI

/// The picture with what belongs to the current tool on top of it.
struct EditStage: View {
    let model: EditModel
    @State private var isHolding = false
    @State private var zoom = DrawZoom()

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
                    // Pulled up it reaches below the buttons around it and would take their taps.
                    .allowsHitTesting(!isDrawing)
                    .scaleEffect(isDrawing ? zoom.scale : 1, anchor: .topLeading)
                    .offset(isDrawing ? zoom.offset : .zero)
                switch model.tool {
                case .crop: CropFrame(model: model, area: area)
                case .cover: CoverLayer(model: model, area: area)
                default: EmptyView()
                }
            }
            .frame(width: area.width, height: area.height)
            .position(x: space.size.width / 2, y: space.size.height / 2)
            .overlay { if isDrawing { DrawLayer(model: model, zoom: zoom, space: space.size, area: area) } }
            .overlay(alignment: .top) {
                if model.showsBefore { Text("Vorher").font(.brand(14, .semibold)).foregroundStyle(.black).padding(.horizontal, 14).padding(.vertical, 6).background(.white, in: .capsule).padding(.top, 8).accessibilityHidden(true) }
            }
        }
    }

    private var isDrawing: Bool { model.tool == .draw && !model.showsBefore }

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
