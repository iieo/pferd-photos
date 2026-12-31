import AVFoundation
import Photos
import UIKit
import UniformTypeIdentifiers
import VisionKit

/// Holding something in an open photo lifts it out, to copy, share or keep it.
final class SubjectLift: NSObject, UIEditMenuInteractionDelegate, UIGestureRecognizerDelegate {
    private let item: PhotoItem
    private let view: UIImageView
    private let actions: PhotoActions
    private weak var area: UIView?
    private lazy var menu = UIEditMenuInteraction(delegate: self)
    private var finder: (image: UIImage, finder: SubjectFinder)?
    private var task: Task<Void, Never>?
    private var stage: SubjectStage?
    private var closed = Date.distantPast
    /// Before that there is only a small preview of the photo.
    var isReady = false

    init(_ item: PhotoItem, _ view: UIImageView, in area: UIView, _ actions: PhotoActions) {
        (self.item, self.view, self.area, self.actions) = (item, view, area, actions)
        super.init()
        let press = UILongPressGestureRecognizer(target: self, action: #selector(hold))
        press.delegate = self
        area.addGestureRecognizer(press)
        area.addInteraction(menu)
    }

    isolated deinit { task?.cancel() }

    var isActive: Bool { stage != nil }
    /// The tap that closes the menu must not also hide the buttons around the photo.
    var takesTap: Bool { isActive || Date.now.timeIntervalSince(closed) < 0.6 }

    // MARK: Lifting

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        let point = gesture.location(in: view)
        return isReady && stage == nil && picture.contains(point) && !belongsToText(point)
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { other.view === view }

    /// Holding a word selects it.
    private func belongsToText(_ point: CGPoint) -> Bool {
        view.interactions.contains { ($0 as? ImageAnalysisInteraction).map { $0.analysis != nil && ($0.hasActiveTextSelection || $0.hasText(at: point) || $0.hasInteractiveItem(at: point)) } ?? false }
    }

    private var picture: CGRect {
        guard let size = view.image?.size, size.width > 0, size.height > 0 else { return .zero }
        return AVMakeRect(aspectRatio: size, insideRect: view.bounds)
    }

    @objc private func hold(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let (point, picture) = (gesture.location(in: view), picture)
        guard picture.width > 0, picture.height > 0 else { return }
        let place = CGPoint(x: (point.x - picture.minX) / picture.width, y: (point.y - picture.minY) / picture.height)
        task?.cancel()
        task = Task { [weak self] in
            guard let finder = await self?.subjects(), let cut = await finder.cut(at: place), !Task.isCancelled else { return }
            self?.lift(cut)
        }
    }

    private func subjects() async -> SubjectFinder? {
        guard let image = view.image else { return nil }
        if let finder, finder.image === image { return finder.finder }
        guard let upright = await Self.upright(image), !Task.isCancelled else { return nil }
        let new = SubjectFinder(upright)
        finder = (image, new)
        return new
    }

    @concurrent
    private nonisolated static func upright(_ image: UIImage) async -> CGImage? {
        if image.imageOrientation == .up, let picture = image.cgImage, picture.bitsPerComponent == 8 { return picture }
        let format = image.imageRendererFormat
        format.scale = image.scale
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }.cgImage
    }

    private func lift(_ cut: SubjectCut) {
        guard stage == nil, let area, area.window != nil else { return }
        let stage = SubjectStage(cut, ratio: view.image?.size ?? .zero)
        stage.frame = view.bounds
        view.addSubview(stage)
        self.stage = stage
        stage.rise()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let place = stage.cutFrame
        menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: view.convert(CGPoint(x: place.midX, y: place.minY), to: area)))
    }

    /// Puts it back, also when the photo moves away under it.
    func close() {
        task?.cancel()
        task = nil
        guard stage != nil else { return }
        menu.dismissMenu()
        putBack()
    }

    /// The page is not shown any more, and what was found takes a lot of memory.
    func stop() {
        close()
        finder = nil
    }

    private func putBack() {
        guard let stage else { return }
        self.stage = nil
        closed = .now
        stage.sink()
    }

    // MARK: Menu

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let image = stage?.cut.image else { return nil }
        return UIMenu(children: [
            UIAction(title: String(localized: "Kopieren"), image: UIImage(systemName: "doc.on.doc")) { [self] _ in Task { await copy(image) } },
            UIAction(title: String(localized: "Teilen"), image: UIImage(systemName: "square.and.arrow.up")) { [self] _ in Task { await share(image) } },
            UIAction(title: String(localized: "Als Foto sichern"), image: UIImage(systemName: "square.and.arrow.down")) { [self] _ in keep(image) },
        ])
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        guard let stage, let area else { return .null }
        // A zoomed subject can be larger than the screen.
        let place = view.convert(stage.cutFrame, to: area).intersection(area.bounds)
        return place.isEmpty ? .null : place
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration, animator: any UIEditMenuInteractionAnimating) { putBack() }

    // MARK: What can be done with it

    /// For VoiceOver, which cannot point at something in the photo.
    func copyAll() {
        task?.cancel()
        guard isReady else { return }
        task = Task { [weak self] in
            let cut = await self?.subjects()?.cutAll()
            guard !Task.isCancelled else { return }
            guard let cut else { return AccessibilityNotification.Announcement(String(localized: "Kein Motiv gefunden")).post() }
            await self?.copy(cut.image)
        }
    }

    private func copy(_ image: CGImage) async {
        guard let data = await PlainPNG.data(image) else { return fail() }
        // What is locked here does not go on to other devices by itself.
        UIPasteboard.general.setItems([[UTType.png.identifier: data]], options: [.localOnly: item.isLocked])
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        AccessibilityNotification.Announcement(String(localized: "Motiv kopiert")).post()
    }

    private func share(_ image: CGImage) async {
        guard let data = await PlainPNG.data(image) else { return fail() }
        do { actions.panel = .share([try await SubjectFile.write(data)]) } catch { actions.errorMessage = ErrorText.text(error) }
    }

    /// A new photo without date, camera and place of the old one. The lock of an album does not go with it either, so that is asked first.
    private func keep(_ image: CGImage) {
        let save = { [actions] in
            actions.run {
                guard let data = await PlainPNG.data(image) else { throw LibraryError.exportFailed }
                try await SubjectFile.save(data)
                actions.show(String(localized: "In Fotos gesichert"))
            }
        }
        if item.isLocked { actions.unlockedCopy = UnlockedCopy(count: 1, save: save) } else { save() }
    }

    private func fail() { actions.errorMessage = ErrorText.text(LibraryError.exportFailed) }
}

private nonisolated enum SubjectFile {
    private static var name: String { String(localized: "Motiv") + ".png" }

    /// Below the folder of `ShareExport`, which is emptied when the share sheet closes and when the app starts.
    @concurrent
    static func write(_ data: Data) async throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: "share/\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        let url = folder.appending(path: name)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }

    @concurrent
    static func save(_ data: Data) async throws {
        let name = name
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = name
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
        }
    }
}

/// The photo grows darker and the subject stands out of it with a bright edge.
private final class SubjectStage: UIView {
    let cut: SubjectCut
    private let ratio: CGSize
    private let veil = UIView()
    private let subject: UIImageView

    init(_ cut: SubjectCut, ratio: CGSize) {
        (self.cut, self.ratio) = (cut, ratio)
        subject = UIImageView(image: UIImage(cgImage: cut.image))
        super.init(frame: .zero)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityIdentifier = "subject"
        veil.backgroundColor = .black.withAlphaComponent(0.45)
        veil.alpha = 0
        subject.alpha = 0
        subject.accessibilityIgnoresInvertColors = true
        subject.layer.shadowColor = UIColor.white.cgColor
        subject.layer.shadowOffset = .zero
        subject.layer.shadowRadius = 3
        subject.layer.shadowOpacity = 1
        addSubview(veil)
        addSubview(subject)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    private var picture: CGRect { ratio.width > 0 && ratio.height > 0 ? AVMakeRect(aspectRatio: ratio, insideRect: bounds) : bounds }

    var cutFrame: CGRect {
        let picture = picture
        return CGRect(x: picture.minX + cut.area.minX * picture.width, y: picture.minY + cut.area.minY * picture.height, width: cut.area.width * picture.width, height: cut.area.height * picture.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        veil.frame = picture
        // The frame is not to be set while it is scaled.
        (subject.bounds.size, subject.center) = (cutFrame.size, CGPoint(x: cutFrame.midX, y: cutFrame.midY))
    }

    func rise() {
        layoutIfNeeded()
        UIView.animate(withDuration: 0.2) { [self] in (veil.alpha, subject.alpha) = (1, 1) }
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.6, initialSpringVelocity: 0) { [self] in subject.transform = CGAffineTransform(scaleX: 1.04, y: 1.04) }
    }

    func sink() {
        UIView.animate(withDuration: 0.2) { [self] in
            (veil.alpha, subject.alpha) = (0, 0)
            subject.transform = .identity
        } completion: { [self] _ in removeFromSuperview() }
    }
}
