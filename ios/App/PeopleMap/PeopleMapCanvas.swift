import SwiftUI
import UIKit

nonisolated enum PeopleMapChoice: Hashable, Sendable {
    case person(String)
    case pair(String, String)

    var people: [String] {
        switch self {
        case .person(let id): [id]
        case .pair(let one, let other): [one, other]
        }
    }
}

struct PeopleMapCanvas: UIViewRepresentable {
    let keeper: PeopleMapKeeper
    let layout: PeopleLayout
    let choice: PeopleMapChoice?
    /// Covered by what is shown above the map.
    let topInset: CGFloat
    /// Moves there whenever it changes.
    let focus: PeopleMapView.Focus?
    let image: @MainActor (String, Int) async -> UIImage?
    let onTap: (PeopleMapChoice?) -> Void
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    func makeUIView(context: Context) -> PeopleMapStage {
        let stage = keeper.stage ?? PeopleMapStage(image: image)
        keeper.stage = stage
        return stage
    }

    func updateUIView(_ stage: PeopleMapStage, context: Context) {
        stage.onTap = onTap
        stage.reducesMotion = reducesMotion
        stage.show(layout)
        stage.choose(choice, topInset: topInset)
        stage.move(to: focus)
    }
}

/// Holds the map with its zoom for as long as its page is open.
final class PeopleMapKeeper {
    fileprivate(set) var stage: PeopleMapStage?
}

/// Scrolls and zooms like every other list, but the faces are placed again for each zoom so that they stay sharp.
final class PeopleMapStage: UIScrollView, UIScrollViewDelegate {
    private struct Face {
        let node: PeopleLayout.Node
        let picture: UIImageView
        let label: UILabel
        let name: PeopleLabels.Name
    }

    /// Zooming with one finger.
    private struct Slide {
        let point: CGPoint
        let place: CGPoint
        let zoom: CGFloat
        var hasMoved = false
    }

    /// The largest zoom for the whole map, so that a few people fill the screen without looking lost or blown up.
    private static let largestWhole = 2.2
    private static let lineSteps = 5
    private static let still: [String: CAAction] = ["path": NSNull(), "transform": NSNull(), "lineWidth": NSNull(), "strokeColor": NSNull(), "opacity": NSNull()]

    var onTap: (PeopleMapChoice?) -> Void = { _ in }
    var reducesMotion = false
    private let image: @MainActor (String, Int) async -> UIImage?
    private var map = PeopleLayout.empty
    private var choice: PeopleMapChoice?
    private var topInset: CGFloat = 0
    private var focus: PeopleMapView.Focus?
    private var faces: [Face] = []
    private var pictures: [String: UIImage] = [:]
    private var loaded: [String: Int] = [:]
    private var missing: [String] = []
    private var loading: [Task<Void, Never>] = []
    private var shownSize = CGSize.zero
    /// Neither zoomed nor pushed, so it fits itself again when the room for it changes.
    private var isWholeMap = true
    private var slide: Slide?
    /// Lines only follow slowly while everything else does.
    private var isGliding = false
    /// Small when there are many, a few people are shown much larger.
    private var pixels: Int { faces.count > 30 ? 160 : 400 }
    /// Only tells the scroll view how far it has zoomed.
    private let ruler = UIView()
    private let stage = UIView()
    private let lines = (0..<lineSteps).map { _ in CAShapeLayer() }
    private let chosenLines = CAShapeLayer()

    init(image: @escaping @MainActor (String, Int) async -> UIImage?) {
        self.image = image
        super.init(frame: .zero)
        delegate = self
        backgroundColor = Theme.uiBackground
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        alwaysBounceHorizontal = true
        alwaysBounceVertical = true
        ruler.isUserInteractionEnabled = false
        stage.isUserInteractionEnabled = false
        addSubview(ruler)
        addSubview(stage)
        for line in lines + [chosenLines] {
            line.fillColor = nil
            line.lineCap = .round
            line.actions = Self.still
            stage.layer.addSublayer(line)
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        // Tapping twice zooms, and so does moving the finger while it stays down after the second tap.
        let double = UILongPressGestureRecognizer(target: self, action: #selector(tappedTwice))
        double.numberOfTapsRequired = 1
        double.minimumPressDuration = 0
        tap.require(toFail: double)
        addGestureRecognizer(tap)
        addGestureRecognizer(double)
        isAccessibilityElement = true
        accessibilityTraits = [.image, .supportsZoom]
        accessibilityIdentifier = "people-map"
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (stage: PeopleMapStage, _) in stage.lookChanged() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func stop() { loading.forEach { $0.cancel() } }

    // MARK: Content

    func show(_ new: PeopleLayout) {
        guard new.version != map.version else { return }
        let old = Dictionary(uniqueKeysWithValues: faces.map { ($0.node.id, $0) })
        map = new
        let names = PeopleLabels(traitCollection).names(new.nodes.map(\.name))
        faces = zip(new.nodes, names).map { node, name in
            let known = old[node.id]
            let face = Face(node: node, picture: known?.picture ?? UIImageView(), label: known?.label ?? UILabel(), name: name)
            if known == nil {
                face.picture.contentMode = .scaleAspectFill
                face.picture.clipsToBounds = true
                face.picture.accessibilityIgnoresInvertColors = true
                face.picture.backgroundColor = Theme.uiPale
                face.picture.image = pictures[node.id]
                face.label.textAlignment = .center
                face.label.clipsToBounds = true
                face.label.layer.cornerRadius = 5
                stage.addSubview(face.picture)
            }
            return face
        }
        let kept = Set(new.nodes.map(\.id))
        for face in old.values where !kept.contains(face.node.id) { face.picture.removeFromSuperview(); face.label.removeFromSuperview() }
        // Names are never covered by a face.
        for face in faces { stage.addSubview(face.label) }
        accessibilityLabel = String(localized: "Karte: \(new.nodes.count) Personen, \(new.circles.count) Kreise")
        accessibilityHint = String(localized: "Dasselbe steht als Liste unter „Am häufigsten zusammen“.")
        drawLines()
        lookChanged()
        isWholeMap = true
        if old.isEmpty { fit() } else { glide(0.6) { self.fit() } }
        loadPictures()
    }

    /// The largest first, a few at a time.
    private func loadPictures() {
        stop()
        let pixels = pixels
        missing = faces.filter { loaded[$0.node.id, default: 0] < pixels }.sorted { $0.node.radius < $1.node.radius }.map(\.node.id)
        loading = (0..<4).map { _ in
            Task { [weak self, image] in
                while !Task.isCancelled, let id = self?.missing.popLast() {
                    if let picture = await image(id, pixels) { self?.put(picture, for: id, pixels: pixels) }
                }
            }
        }
    }

    private func put(_ picture: UIImage, for id: String, pixels: Int) {
        loaded[id] = pixels
        pictures[id] = picture
        faces.first { $0.node.id == id }?.picture.image = picture
    }

    private func lookChanged() {
        let font = PeopleLabels.font(traitCollection), names = PeopleLabels(traitCollection).names(faces.map(\.node.name))
        faces = zip(faces, names).map { Face(node: $0.node, picture: $0.picture, label: $0.label, name: $1) }
        for face in faces {
            face.label.font = font
            face.label.textColor = Theme.uiInk
            face.label.backgroundColor = Theme.uiBackground.withAlphaComponent(0.85)
        }
        highlight()
        place()
    }

    // MARK: Lines

    private func path(_ wanted: [PeopleLayout.Line]) -> CGPath {
        let path = CGMutablePath()
        for line in wanted { path.move(to: map.nodes[line.one].center); path.addLine(to: map.nodes[line.other].center) }
        return path
    }

    private func drawLines() {
        for (step, layer) in lines.enumerated() {
            layer.path = path(map.lines.filter { min(Self.lineSteps - 1, Int($0.strength * Double(Self.lineSteps))) == step })
        }
    }

    // MARK: Choice

    func choose(_ new: PeopleMapChoice?, topInset: CGFloat) {
        guard new != choice || topInset != self.topInset else { return }
        let isNew = new != choice
        choice = new
        self.topInset = topInset
        if isNew { UIView.animate(withDuration: reducesMotion || window == nil ? 0 : 0.2) { self.highlight() } }
        place()
        center()
        if let id = new?.people.last { uncover(id) }
    }

    private func isShown(_ line: PeopleLayout.Line) -> Bool {
        let ends = [map.nodes[line.one].id, map.nodes[line.other].id]
        switch choice {
        case .person(let id): return ends.contains(id)
        case .pair(let one, let other): return ends.contains(one) && ends.contains(other)
        case nil: return true
        }
    }

    private var bright: Set<String>? {
        guard let choice else { return nil }
        guard case .person(let id) = choice else { return Set(choice.people) }
        return Set(map.lines.filter(isShown).flatMap { [map.nodes[$0.one].id, map.nodes[$0.other].id] } + [id])
    }

    private func highlight() {
        let bright = bright
        for face in faces {
            let id = face.node.id, isBright = bright?.contains(id) ?? true
            face.picture.alpha = isBright ? 1 : 0.18
            let isChosen = choice?.people.contains(id) == true
            face.picture.layer.borderColor = (isChosen ? Theme.uiInk : PeopleMapColors.ring(face.node.circle)).resolvedColor(with: traitCollection).cgColor
        }
        let color = Theme.uiMuted.resolvedColor(with: traitCollection).cgColor
        for (step, line) in lines.enumerated() { line.strokeColor = color; line.opacity = choice == nil ? 0.3 + 0.07 * Float(step) : 0.05 }
        chosenLines.strokeColor = Theme.uiInk.resolvedColor(with: traitCollection).cgColor
        chosenLines.opacity = 0.7
        chosenLines.path = choice == nil ? nil : path(map.lines.filter(isShown))
    }

    // MARK: Placing

    /// Zoomed in, faces grow slower than the way between them. Zoomed out they shrink with it, so they never cover each other.
    private func faceScale(_ zoom: CGFloat) -> CGFloat {
        let whole = max(1, wholeZoom)
        return zoom > whole ? whole * (zoom / whole).squareRoot() : zoom
    }

    private func place() {
        let (zoom, scale) = (zoomScale, faceScale(zoomScale))
        if isGliding { for line in lines + [chosenLines] { line.actions = nil } }
        stage.frame = CGRect(x: 0, y: 0, width: map.size.width * zoom, height: map.size.height * zoom)
        for (step, line) in lines.enumerated() {
            line.setAffineTransform(CGAffineTransform(scaleX: zoom, y: zoom))
            line.lineWidth = (0.75 + 0.55 * CGFloat(step)) * min(1.4, max(0.7, scale)) / zoom
        }
        chosenLines.setAffineTransform(CGAffineTransform(scaleX: zoom, y: zoom))
        chosenLines.lineWidth = 2 / zoom

        let bright = bright, chosen = Set(choice?.people ?? [])
        for face in faces {
            let radius = face.node.radius * scale
            face.picture.bounds.size = CGSize(width: radius * 2, height: radius * 2)
            face.picture.center = CGPoint(x: face.node.center.x * zoom, y: face.node.center.y * zoom)
            face.picture.layer.cornerRadius = radius
            face.picture.layer.borderWidth = max(1.25, min(2.5, radius * 0.07)) * (chosen.contains(face.node.id) ? 1.4 : 1)
        }
        // Names without room wait until the map is closer. The chosen ones and the most photographed come first.
        let order = faces.indices.filter { bright?.contains(faces[$0].node.id) ?? (faces.count <= PeopleLayout.mostNamed || faces[$0].node.radius * scale >= 9) }.sorted { (faces[$1].node.radius, faces[$0].node.id) < (faces[$0].node.radius, faces[$1].node.id) }
        let names = PeopleMapNames(faces.map { PeopleMapNames.Face(center: $0.picture.center, radius: $0.node.radius * scale, full: $0.name.fullSize, short: $0.name.shortSize) })
        let places = names.places(order: order, always: Set(order.filter { chosen.contains(faces[$0].node.id) }), size: stage.frame.size)
        for (number, face) in faces.enumerated() {
            face.label.alpha = places[number] == nil ? 0 : 1
            guard let place = places[number] else { continue }
            let text = place.isShort ? face.name.short : face.name.full
            if face.label.text != text { face.label.text = text }
            face.label.bounds.size = place.frame.size
            face.label.center = CGPoint(x: place.frame.midX, y: place.frame.midY)
        }
    }

    /// Free of the bar above and the home indicator below.
    private var shown: PeopleMapWindow {
        PeopleMapWindow(area: CGRect(x: 0, y: topInset, width: bounds.width, height: max(1, bounds.height - topInset - safeAreaInsets.bottom)))
    }

    private var wholeZoom: CGFloat {
        let height = bounds.height - safeAreaInsets.bottom
        guard map.size.width > 0, bounds.width > 0, height > 0 else { return 1 }
        return min(Self.largestWhole, min(bounds.width / map.size.width, height / map.size.height))
    }

    private func fit() {
        guard bounds.width > 0, !map.nodes.isEmpty else { return }
        shownSize = bounds.size
        minimumZoomScale = 0.001
        zoomScale = 1
        ruler.frame = CGRect(origin: .zero, size: map.size)
        contentSize = map.size
        limitZoom()
        zoomScale = wholeZoom
        place()
        center()
        contentOffset = home
        isWholeMap = true
    }

    /// Where the whole map stands in the middle.
    private var home: CGPoint {
        let size = CGSize(width: map.size.width * wholeZoom, height: map.size.height * wholeZoom)
        return CGPoint(x: (size.width - bounds.width) / 2, y: min(-topInset, (size.height - bounds.height + safeAreaInsets.bottom) / 2))
    }

    private func limitZoom() {
        minimumZoomScale = wholeZoom
        maximumZoomScale = max(6, wholeZoom * 4)
    }

    /// Room on every side, so that the map can be pushed around at any zoom.
    private func center() {
        let wanted = UIEdgeInsets(top: bounds.height / 2 + topInset, left: bounds.width / 2, bottom: bounds.height / 2 + safeAreaInsets.bottom, right: bounds.width / 2)
        if contentInset != wanted { contentInset = wanted }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != shownSize else { return }
        if isWholeMap || shownSize == .zero { return fit() }
        shownSize = bounds.size
        limitZoom()
        place()
        center()
        settle(animated: false)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        if isWholeMap { fit() } else { limitZoom(); center() }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { ruler }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        place()
        center()
        isWholeMap = false
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { isWholeMap = false }

    /// Fingers may zoom into an empty spot. Then the nearest person comes into view.
    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if scale <= wholeZoom * 1.01 { goHome() } else if !isDragging { settle() }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard isDragging, !isZooming, !isZoomBouncing else { return }
        let kept = shown.keepingSomebody(contentOffset, spots(zoomScale))
        if hypot(kept.x - contentOffset.x, kept.y - contentOffset.y) > 0.5 { contentOffset = kept }
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        targetContentOffset.pointee = inRange(shown.keepingSomebody(targetContentOffset.pointee, spots(zoomScale)))
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) { if !decelerate, !isZooming { settle() } }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }

    private func settle(animated: Bool = true) {
        guard !isWholeMap, !faces.isEmpty else { return }
        let kept = inRange(shown.keepingSomebody(contentOffset, spots(zoomScale)))
        if hypot(kept.x - contentOffset.x, kept.y - contentOffset.y) > 1 { setContentOffset(kept, animated: animated && !reducesMotion) }
    }

    private func spots(_ zoom: CGFloat) -> [PeopleMapWindow.Face] {
        let scale = faceScale(zoom)
        return map.nodes.map { PeopleMapWindow.Face(center: CGPoint(x: $0.center.x * zoom, y: $0.center.y * zoom), radius: $0.radius * scale) }
    }

    private func inRange(_ offset: CGPoint) -> CGPoint {
        CGPoint(
            x: max(-contentInset.left, min(contentSize.width + contentInset.right - bounds.width, offset.x)),
            y: max(-contentInset.top, min(contentSize.height + contentInset.bottom - bounds.height, offset.y)))
    }

    // MARK: Moving

    private func uncover(_ id: String) {
        guard topInset > 0, let face = faces.first(where: { $0.node.id == id }) else { return }
        let above = contentOffset.y + topInset + 8 - face.picture.frame.minY
        let below = face.label.frame.maxY + 8 - (contentOffset.y + bounds.height - safeAreaInsets.bottom)
        guard above > 0 || below > 0 else { return }
        setContentOffset(inRange(CGPoint(x: contentOffset.x, y: contentOffset.y + (above > 0 ? -above : below))), animated: !reducesMotion)
    }

    func move(to new: PeopleMapView.Focus?) {
        guard new != focus else { return }
        focus = new
        guard let new, let node = map.nodes.first(where: { $0.id == new.id }), bounds.width > 0 else { return }
        zoom(to: max(zoomScale, min(maximumZoomScale, max(1.2, wholeZoom * 1.6))), around: node.center, at: shown.middle)
    }

    /// `point` on the map ends up at `place` on the screen, as far as the edges allow it.
    private func zoom(to scale: CGFloat, around point: CGPoint, at place: CGPoint) {
        let scale = max(minimumZoomScale, min(maximumZoomScale, scale))
        if scale <= wholeZoom * 1.01 { return goHome() }
        let offset = shown.keepingSomebody(CGPoint(x: point.x * scale - place.x, y: point.y * scale - place.y), spots(scale))
        glide(0.3) {
            self.zoomScale = scale
            self.place()
            self.center()
            self.contentOffset = self.inRange(offset)
        }
    }

    private func glide(_ duration: TimeInterval, _ change: @escaping () -> Void) {
        guard !reducesMotion, window != nil else { return change() }
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        isGliding = true
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseInOut, .allowUserInteraction], animations: change)
        isGliding = false
        for line in lines + [chosenLines] { line.actions = Self.still }
        CATransaction.commit()
    }

    private func goHome() {
        glide(0.3) { self.fit() }
    }

    @objc private func tappedTwice(_ press: UILongPressGestureRecognizer) {
        let point = press.location(in: stage), spot = press.location(in: self)
        let place = CGPoint(x: spot.x - bounds.minX, y: spot.y - bounds.minY)
        switch press.state {
        case .began:
            slide = Slide(point: CGPoint(x: point.x / zoomScale, y: point.y / zoomScale), place: place, zoom: zoomScale)
        case .changed:
            guard var slide else { return }
            let way = place.y - slide.place.y
            guard slide.hasMoved || abs(way) > 8 else { return }
            slide.hasMoved = true
            self.slide = slide
            let scale = max(minimumZoomScale, min(maximumZoomScale, slide.zoom * exp(way / 150)))
            zoomScale = scale
            contentOffset = inRange(shown.keepingSomebody(CGPoint(x: slide.point.x * scale - slide.place.x, y: slide.point.y * scale - slide.place.y), spots(scale)))
        case .ended:
            guard let slide else { return }
            self.slide = nil
            if slide.hasMoved {
                if zoomScale <= wholeZoom * 1.01 { goHome() }
            } else if zoomScale > wholeZoom * 2 { goHome() } else { zoom(to: zoomScale * 2.5, around: slide.point, at: slide.place) }
        default: slide = nil
        }
    }

    /// Without fingers there is no spot to zoom to, so it goes to whoever is closest to the middle.
    func zoomToNearest() -> Bool {
        guard zoomScale < maximumZoomScale * 0.99, let near = shown.nearest(contentOffset, spots(zoomScale)) else { return false }
        zoom(to: zoomScale * 1.6, around: map.nodes[near].center, at: shown.middle)
        return true
    }

    override func accessibilityZoomIn(at point: CGPoint) -> Bool { zoomToNearest() }

    override func accessibilityZoomOut(at point: CGPoint) -> Bool {
        guard zoomScale > minimumZoomScale * 1.01, let near = shown.nearest(contentOffset, spots(zoomScale)) else { return false }
        zoom(to: zoomScale / 1.6, around: map.nodes[near].center, at: shown.middle)
        return true
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) { onTap(hit(tap.location(in: stage))) }

    /// The nearest face within reach of a finger, otherwise the nearest line that can be seen.
    func hit(_ point: CGPoint) -> PeopleMapChoice? {
        func distance(_ one: CGPoint, _ other: CGPoint) -> CGFloat { hypot(one.x - other.x, one.y - other.y) }
        let near = faces.map { ($0, distance($0.picture.center, point)) }.filter { $0.1 <= max(22, $0.0.picture.bounds.width / 2) }.min { $0.1 < $1.1 }
        if let near { return .person(near.0.node.id) }
        var best: (line: PeopleLayout.Line, distance: CGFloat)?
        for line in map.lines where isShown(line) {
            let (one, other) = (faces[line.one].picture.center, faces[line.other].picture.center)
            let way = CGPoint(x: other.x - one.x, y: other.y - one.y)
            let part = max(0, min(1, ((point.x - one.x) * way.x + (point.y - one.y) * way.y) / max(1, way.x * way.x + way.y * way.y)))
            let away = distance(point, CGPoint(x: one.x + part * way.x, y: one.y + part * way.y))
            if away <= 14, away < best?.distance ?? .infinity { best = (line, away) }
        }
        return best.map { .pair(map.nodes[$0.line.one].id, map.nodes[$0.line.other].id) }
    }
}

extension PeopleLabels {
    static func font(_ traits: UITraitCollection) -> UIFont {
        let font = UIFont(name: BrandFont.name(.semibold), size: 13) ?? .systemFont(ofSize: 13, weight: .semibold)
        return UIFontMetrics(forTextStyle: .footnote).scaledFont(for: font, maximumPointSize: 26, compatibleWith: traits)
    }

    init(_ traits: UITraitCollection) {
        let font = Self.font(traits)
        self.init { ($0 as NSString).size(withAttributes: [.font: font]) }
    }
}
