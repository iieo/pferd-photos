import SwiftUI

/// How far two photos that lie on top of each other are enlarged and moved, both the same way.
nonisolated struct CompareView: Equatable {
    static let maximum: CGFloat = 8
    var zoom: CGFloat = 1
    var offset = CGSize.zero

    /// The place under the fingers stays where it is. `point` is measured from the middle.
    func zoomed(by factor: CGFloat, at point: CGPoint, in size: CGSize) -> CompareView {
        let new = min(Self.maximum, max(1, zoom * factor))
        let change = new / zoom
        return CompareView(zoom: new, offset: CGSize(width: point.x - (point.x - offset.width) * change, height: point.y - (point.y - offset.height) * change)).inside(size)
    }

    func moved(by way: CGSize, in size: CGSize) -> CompareView {
        CompareView(zoom: zoom, offset: CGSize(width: offset.width + way.width, height: offset.height + way.height)).inside(size)
    }

    private func inside(_ size: CGSize) -> CompareView {
        let room = CGSize(width: size.width * (zoom - 1) / 2, height: size.height * (zoom - 1) / 2)
        return CompareView(zoom: zoom, offset: CGSize(width: min(room.width, max(-room.width, offset.width)), height: min(room.height, max(-room.height, offset.height))))
    }
}

/// Two shots of a stack on top of each other, with a line to pull between them.
struct ComparePage: View {
    let items: [PhotoItem]
    /// The one in the overview. Without it nothing can be chosen, as in a series of the camera.
    var top: String?
    let choose: (PhotoItem) -> Void

    @Environment(PanelControl.self) private var panel
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @State private var left = 0
    @State private var right = 1
    @State private var line: CGFloat = 0.5
    @State private var view = CompareView()
    @GestureState private var pinch: (factor: CGFloat, point: CGPoint)?
    @GestureState private var way = CGSize.zero

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Vergleichen", back: { panel.close() }, escapes: true)
            GeometryReader { space in photos(space.size) }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) { sides }
                VStack(spacing: 12) { sides }
            }
            .padding(16)
        }
        .accessibilityAction(.escape) { panel.close() }
    }

    // MARK: Photos

    private func shown(_ size: CGSize) -> CompareView {
        var shown = view
        if let pinch { shown = shown.zoomed(by: pinch.factor, at: pinch.point, in: size) }
        return shown.moved(by: way, in: size)
    }

    private func photos(_ size: CGSize) -> some View {
        let shown = shown(size), x = size.width * line
        return ZStack(alignment: .topLeading) {
            layer(right, shown, size).mask(alignment: .trailing) { Rectangle().frame(width: max(0, size.width - x)) }
            layer(left, shown, size).mask(alignment: .leading) { Rectangle().frame(width: max(0, x)) }
            Color.clear
                .contentShape(.rect)
                .gesture(move(size).simultaneously(with: magnify(size)))
                .onTapGesture(count: 2) { point in
                    let middle = CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2)
                    withAnimation(reducesMotion ? nil : .snappy(duration: 0.25)) { view = view.zoom > 1 ? CompareView() : view.zoomed(by: 3, at: middle, in: size) }
                }
            divider
                .frame(width: 44, height: size.height)
                .contentShape(.rect)
                .position(x: x, y: size.height / 2)
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("photos")).onChanged { line = min(1, max(0, $0.location.x / size.width)) })
        }
        .coordinateSpace(.named("photos"))
        .frame(width: size.width, height: size.height)
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Trennlinie")
        .accessibilityValue(value)
        .accessibilityHint("Links davon liegt das linke Foto, rechts davon das rechte.")
        .accessibilityIdentifier("compare")
        .accessibilityAdjustableAction { line = min(1, max(0, line + ($0 == .increment ? 0.25 : -0.25))) }
        .accessibilityAction(named: "Nur das linke Foto") { line = 1 }
        .accessibilityAction(named: "Nur das rechte Foto") { line = 0 }
        .accessibilityZoomAction { action in
            view = view.zoomed(by: action.direction == .zoomIn ? 2 : 0.5, at: CGPoint(x: action.location.x - size.width / 2, y: action.location.y - size.height / 2), in: size)
        }
    }

    private var value: String {
        switch line {
        case 0: String(localized: "Nur das rechte Foto")
        case 1: String(localized: "Nur das linke Foto")
        default: String(localized: "Das linke Foto auf \(Double(line).formatted(.percent.precision(.fractionLength(0)))) der Breite")
        }
    }

    private func layer(_ index: Int, _ view: CompareView, _ size: CGSize) -> some View {
        LargePhoto(item: items[index]).frame(width: size.width, height: size.height).scaleEffect(view.zoom).offset(view.offset).frame(width: size.width, height: size.height).clipped()
    }

    private var divider: some View {
        ZStack {
            Rectangle().fill(.white).frame(width: 2).shadow(color: .black.opacity(0.5), radius: 2)
            Image(systemName: "arrow.left.and.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.black)
                .frame(width: 36, height: 36)
                .background(.white, in: .circle)
                .shadow(color: .black.opacity(0.4), radius: 3)
        }
    }

    private func move(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .updating($way) { value, way, _ in if view.zoom > 1 { way = value.translation } }
            .onEnded { if view.zoom > 1 { view = view.moved(by: $0.translation, in: size) } }
    }

    private func magnify(_ size: CGSize) -> some Gesture {
        func middle(_ value: MagnifyGesture.Value) -> CGPoint { CGPoint(x: value.startLocation.x - size.width / 2, y: value.startLocation.y - size.height / 2) }
        return MagnifyGesture()
            .updating($pinch) { value, pinch, _ in pinch = (value.magnification, middle(value)) }
            .onEnded { view = view.zoomed(by: $0.magnification, at: middle($0), in: size) }
    }

    // MARK: Which ones

    @ViewBuilder
    private var sides: some View {
        side("Linkes Foto", $left, other: right, id: "left")
        side("Rechtes Foto", $right, other: left, id: "right")
    }

    private func side(_ title: LocalizedStringKey, _ index: Binding<Int>, other: Int, id: String) -> some View {
        let item = items[index.wrappedValue]
        return VStack(spacing: 4) {
            if items.count > 2 {
                Button { next(index, other) } label: {
                    HStack(spacing: 6) {
                        Text("\(Text(title)), \(index.wrappedValue + 1) von \(items.count)").monospacedDigit()
                        Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 13, weight: .medium)).accessibilityHidden(true)
                    }
                    .font(.brand(15)).foregroundStyle(Theme.muted).frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Nimmt das nächste Foto.")
                .accessibilityIdentifier("compare-next-\(id)")
            } else { Text(title).font(.brand(15)).foregroundStyle(Theme.muted).frame(minHeight: 28) }
            if let top {
                let isTop = item.id == top
                Button { choose(item) } label: {
                    HStack(spacing: 6) {
                        if isTop { Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).accessibilityHidden(true) }
                        Text(isTop ? "Wird gezeigt" : "Dieses zeigen")
                    }
                    .font(.brand(16, .semibold)).frame(maxWidth: .infinity, minHeight: 48).padding(.horizontal, 10).background(Theme.pale, in: .capsule).contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityHint(title)
                .accessibilityAddTraits(isTop ? .isSelected : [])
                .accessibilityIdentifier("compare-choose-\(id)")
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Never the same photo on both sides.
    private func next(_ index: Binding<Int>, _ other: Int) {
        var new = (index.wrappedValue + 1) % items.count
        if new == other { new = (new + 1) % items.count }
        index.wrappedValue = new
    }
}

/// As large as it is needed to judge whether it is sharp.
private struct LargePhoto: View {
    let item: PhotoItem
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image { Image(uiImage: image).resizable().scaledToFit().accessibilityIgnoresInvertColors() } else { ProgressView() }
        }
        .task(id: item.id) {
            image = nil
            let preview = await ImageLoader.image(for: item, pixels: CGSize(width: 1200, height: 1200), fill: false)
            guard !Task.isCancelled else { return }
            image = preview
            if let large = await ImageLoader.image(for: item, pixels: CGSize(width: 4000, height: 4000), fill: false), !Task.isCancelled { image = large }
        }
    }
}
