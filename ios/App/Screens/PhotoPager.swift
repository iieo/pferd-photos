import AVKit
import Photos
import SwiftUI

struct PhotoPager: View {
    let source: PhotoSource
    let album: Album?

    @Environment(PhotoLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var height
    @State private var list: PhotoList
    @State private var index: Int
    @State private var item: PhotoItem
    @State private var asksForever = false
    @Environment(Account.self) private var account
    @State private var isImmersive = false
    @State private var actions = PhotoActions()
    @State private var panel: Panel?
    @State private var isInfoOpen = false
    @State private var isLiked = false
    @State private var hasComments = false
    /// The photo that was found to be editable.
    @State private var editable: String?
    /// Albums that still show the version before the edit.
    @State private var stillShared: Int?
    @State private var infoDrag: CGFloat = 0
    @State private var lastDrag = Date.distantPast
    @State private var screenHeight: CGFloat = 0
    @State private var infoContentHeight: CGFloat = 180
    @State private var isPulledDown = false
    @AccessibilityFocusState private var isInfoFocused: Bool

    enum Panel: String, Identifiable {
        case details, date, stack, comments, edit
        var id: String { rawValue }
    }

    init(list: PhotoList, startID: String, album: Album?) {
        source = list.source
        self.album = album
        let start = list.index(of: startID) ?? 0
        _list = State(initialValue: list)
        _index = State(initialValue: start)
        _item = State(initialValue: list.item(at: start))
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isImmersive {
                header
                ReceiptBar()
            }
            Pages(list: list, index: $index, subjectActions: source == .trash ? nil : actions, isInfoOpen: isInfoOpen, onTap: tapPhoto, onDrag: dragInfo, onDragEnd: { endInfoDrag($0, velocity: $1) }, onInfo: { showInfo(true) })
                .ignoresSafeArea(edges: isImmersive ? .all : [])
                .overlay(alignment: .top) { if !isImmersive, list.stack(of: item) != nil { stackButton } }
            if !isImmersive {
                controls
                if infoHeight > 0 { info.transition(.move(edge: .bottom)) }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { screenHeight = $0 }
        .background((isImmersive ? Color.black : Theme.background).ignoresSafeArea())
        .ignoresSafeArea(.keyboard)
        .statusBarHidden(isImmersive)
        .persistentSystemOverlays(isImmersive ? .hidden : .automatic)
        .foregroundStyle(Theme.ink)
        .tint(Theme.ink)
        .onChange(of: index) { item = list.item(at: index) }
        .task(id: SocialKey(file: item.id, sync: account.lastSync, isOpen: panel == .comments)) { await loadSocial() }
        .task(id: item.id) {
            guard source != .trash, item.isOwn, await EditSource.canEdit(item), !Task.isCancelled else { return }
            editable = item.id
        }
        .onChange(of: library.revision) { Task { await refresh() } }
        // A swipe to the home screen takes the finger away without an end.
        .onChange(of: usesPanel) { isInfoOpen = false }
        .onChange(of: album.map { LockedAlbums.shared.isClosed($0.id) } ?? false) { if $1 { dismiss() } }
        .accessibilityAction(.escape) { if isInfoOpen { setInfo(open: false) } else { dismiss() } }
        .sheet(item: $panel.only { $0 == .details }) { _ in DetailsView(item: item, actions: actions) }
        .card(item: $panel.only { $0 == .date }) { _ in DateEditor(item: item) }
        .fullPage(item: $panel.only { $0 == .comments || $0 == .stack || $0 == .edit }) { panel in
            if panel == .edit {
                EditPage(item: item, onDone: edited)
            } else if panel == .stack {
                if let stack = list.stack(of: item) { StackPage(stack: stack, shownID: item.id) }
            } else if let album, let file = account.fileID(item) { CommentsPage(album: album, file: file) }
        }
        .photoActions(actions)
        .alert("In Alben noch die alte Fassung", isPresented: Binding(get: { stillShared != nil }, set: { if !$0 { stillShared = nil } }), presenting: stillShared) { _ in
            Button("OK", role: .cancel) {}
        } message: { count in
            Text("Dein Foto ist gesichert. In \(count) Alben ist noch die Fassung von vorher zu sehen. Sie wird ausgetauscht, sobald die neue in deiner Sicherung ist. Likes und Kommentare am alten Foto gehen dabei verloren. Wer es schon geladen hat, kann die alte Fassung behalten.")
        }
        .alert("Endgültig löschen?", isPresented: $asksForever) {
            Button("Endgültig löschen", role: .destructive) { actions.deleteForever([item]) }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Was endgültig gelöscht ist, lässt sich nicht wiederherstellen.")
        }
    }

    private var header: some View {
        HStack {
            IconButton(icon: "chevron.left", label: "Zurück") { dismiss() }
            Spacer()
            VStack(spacing: 0) {
                Text(DateText.fullDay(item.date)).font(.brand(16, .semibold)).accessibilityAddTraits(.isHeader)
                Text(item.date?.formatted(.dateTime.hour().minute()) ?? " ").font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted).accessibilityHidden(item.date == nil)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            Spacer()
            Menu {
                Button(isInfoOpen ? "Informationen schließen" : "Informationen", systemImage: "info.circle") { showInfo(!isInfoOpen) }
                if item.asset?.canPerform(.properties) ?? (source != .trash && item.isOwn) {
                    Button("Datum ändern", systemImage: "calendar") { panel = .date }
                }
                if isSocial, item.isOwn { Button("Album", systemImage: "rectangle.stack.badge.plus") { actions.chooseAlbum(for: [item]) } }
                if let album, album.canAdd, item.isOwn || album.isOwn {
                    Button("Aus Album entfernen", systemImage: "rectangle.stack.badge.minus") {
                        actions.removeFromAlbum([item], album)
                    }
                }
                if item.isOwn, account.fileID(item) != nil, source != .trash {
                    Button(source == .archive ? "Aus dem Archiv nehmen" : "Archivieren", systemImage: "archivebox") { actions.setArchived([item], source != .archive) }
                }
                if item.backup != nil, source != .trash {
                    Button("In Fotos sichern", systemImage: "square.and.arrow.down") { actions.saveToLibrary([item]) }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 20, weight: .medium)).frame(width: 44, height: 44).contentShape(.rect)
            }
            .accessibilityLabel("Mehr")
        }
        .padding(.horizontal, 6)
        .frame(minHeight: 54)
    }

    private var stackButton: some View {
        Button { panel = .stack } label: {
            Label("Stapel ansehen", systemImage: "square.on.square")
                .font(.brand(15, .medium))
                .lineLimit(1)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .padding(.horizontal, 16)
                .frame(minHeight: 36)
                .background(Theme.pale, in: .capsule)
                .frame(minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("open-stack")
    }

    private var controls: some View {
        ActionBar(items: source == .trash ? [
            .init(icon: "arrow.uturn.backward", label: "Wiederherstellen", id: "restore") { actions.restore([item]) },
            .init(icon: "trash", label: "Endgültig löschen", id: "delete-forever") { asksForever = true },
        ] : !item.isOwn ? [
            .init(icon: "square.and.arrow.up", label: "Teilen", id: "share") { actions.share([item]) },
            .init(icon: isLiked ? "hand.thumbsup.fill" : "hand.thumbsup", label: "Gefällt mir", id: "like-photo", isOn: isLiked, action: toggleLike),
            comments,
            .init(icon: "square.and.arrow.down", label: "Sichern", id: "save") { actions.saveToLibrary([item]) },
        ] : isSocial ? [
            .init(icon: "square.and.arrow.up", label: "Teilen", id: "share") { actions.share([item]) },
            .init(icon: item.isFavorite ? "heart.fill" : "heart", label: "Favorit", id: "favorite", isOn: item.isFavorite) { actions.toggleFavorite([item]) },
            comments,
            edit,
            .init(icon: "trash", label: "Löschen", id: "delete") { actions.delete([item]) },
        ] : [
            .init(icon: "square.and.arrow.up", label: "Teilen", id: "share") { actions.share([item]) },
            .init(icon: item.isFavorite ? "heart.fill" : "heart", label: "Favorit", id: "favorite", isOn: item.isFavorite) { actions.toggleFavorite([item]) },
            edit,
            .init(icon: "rectangle.stack.badge.plus", label: "Album", id: "album") { actions.chooseAlbum(for: [item]) },
            .init(icon: "trash", label: "Löschen", id: "delete") { actions.delete([item]) },
        ])
        .padding(.vertical, 8)
        .background(Theme.background)
        .gesture(InfoPull(isEnabled: true, onMove: dragInfo, onEnd: endInfoDrag))
    }

    private var edit: ActionBar.Item {
        .init(icon: "slider.horizontal.3", label: "Bearbeiten", id: "edit", isDisabled: editable != item.id) { panel = .edit }
    }

    /// The pages keep the picture they have loaded, so they are built again.
    private func edited(_ outcome: EditSave.Outcome) {
        Task {
            let current = item.id
            let next = await library.list(source)
            guard next.count > 0 else { return dismiss() }
            index = next.index(of: current) ?? min(index, next.count - 1)
            list = next
            item = next.item(at: index)
        }
        switch outcome {
        case .saved: break
        case .stillShared(let count): stillShared = count
        case .waiting: actions.show(String(localized: "Gesichert. Die neue Fassung wird hochgeladen, sobald du wieder Internet hast."))
        }
    }

    private var isSocial: Bool { album?.isShared == true && account.fileID(item) != nil }

    private var comments: ActionBar.Item { .init(icon: hasComments ? "bubble.fill" : "bubble", label: "Kommentare", id: "comments") { panel = .comments } }

    private struct SocialKey: Hashable {
        let file: String
        let sync: Date?
        let isOpen: Bool
    }

    private func loadSocial() async {
        guard isSocial, let album, let file = account.fileID(item), let session = account.session else { return (isLiked, hasComments) = (false, false) }
        isLiked = (try? await session.likes(albumId: album.id, fileId: file).contains(where: \.isOwn)) ?? false
        hasComments = (try? await session.comments(albumId: album.id, fileId: file).isEmpty == false) ?? false
    }

    private func toggleLike() {
        guard let album, let file = account.fileID(item) else { return }
        let isOn = !isLiked
        actions.run {
            try await account.setLike(isOn, file, in: album.id)
            await loadSocial()
        }
    }

    private var info: some View {
        ScrollView {
            DetailsList(item: item, actions: actions)
                .padding(.vertical, 6)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    withAnimation(reduceMotion || !isInfoOpen ? nil : .snappy(duration: 0.3)) { infoContentHeight = height }
                }
                .accessibilityElement(children: .contain)
                .accessibilityFocused($isInfoFocused)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: fullInfoHeight)
        .frame(height: infoHeight, alignment: .top)
        .clipped()
        .gesture(InfoPull(isEnabled: infoContentHeight <= fullInfoHeight, onMove: dragInfo, onEnd: endInfoDrag))
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top < -50 } action: { isPulledDown = $1 }
        .onScrollPhaseChange { if $0 == .interacting, $1 != .interacting, isPulledDown { setInfo(open: false) } }
        .accessibilityHidden(!isInfoOpen)
    }

    /// In landscape and with very large text there is no room next to the photo, a sheet opens instead.
    private var usesPanel: Bool { height == .regular && !typeSize.isAccessibilitySize }

    private var fullInfoHeight: CGFloat { min(infoContentHeight, screenHeight * 0.5) }

    private var infoHeight: CGFloat {
        guard usesPanel else { return 0 }
        return min(fullInfoHeight, max(0, (isInfoOpen ? fullInfoHeight : 0) - infoDrag))
    }

    private func dragInfo(_ distance: CGFloat) {
        if isImmersive {
            guard distance < 0, usesPanel else { return }
            isImmersive = false
        }
        infoDrag = distance
        lastDrag = .now
    }

    private func endInfoDrag(_ distance: CGFloat, velocity: CGFloat) {
        // The system keeps reporting the last speed when the finger rests before it lifts.
        let isResting = Date.now.timeIntervalSince(lastDrag) > 0.1
        let predicted = distance + (isResting ? 0 : velocity * 0.2)
        let open = isInfoOpen ? predicted < 80 : predicted < -80
        setInfo(open: open)
    }

    private func setInfo(open: Bool) {
        if open { isImmersive = false }
        guard usesPanel else {
            infoDrag = 0
            if open { panel = .details }
            return
        }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) {
            isInfoOpen = open
            infoDrag = 0
        }
    }

    /// Opened without the gesture, so VoiceOver has to be led to the new content.
    private func showInfo(_ open: Bool) {
        setInfo(open: open)
        if open { isInfoFocused = true }
    }

    private func tapPhoto() {
        if isInfoOpen { return setInfo(open: false) }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { isImmersive.toggle() }
    }

    /// Follows edits and deletions made while the photo is open.
    private func refresh() async {
        let current = item
        let next = await library.list(source)
        guard item.id == current.id else { return }
        if let index = next.index(of: current.id) {
            item = next.item(at: index)
            return
        }
        // Removing the heart keeps the photo open, so it can be set again.
        switch source {
        case .favorites, .search:
            if let updated = await library.list(.items(ids: [current.id])).items(withIDs: [current.id]).first {
                item = updated
                return
            }
        default: break
        }
        guard next.count > 0 else { return dismiss() }
        list = next
        index = min(index, next.count - 1)
        item = next.item(at: index)
    }
}

private struct Pages: UIViewControllerRepresentable {
    let list: PhotoList
    @Binding var index: Int
    /// For what is lifted out of a photo. In the trash nothing is shared or copied.
    let subjectActions: PhotoActions?
    let isInfoOpen: Bool
    let onTap: () -> Void
    let onDrag: (CGFloat) -> Void
    let onDragEnd: (_ distance: CGFloat, _ velocity: CGFloat) -> Void
    let onInfo: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pages = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal, options: [.interPageSpacing: 16])
        pages.dataSource = context.coordinator
        pages.delegate = context.coordinator
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan))
        pan.delegate = context.coordinator
        pan.maximumNumberOfTouches = 1
        pages.view.addGestureRecognizer(pan)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapVideo))
        tap.delegate = context.coordinator
        pages.view.addGestureRecognizer(tap)
        context.coordinator.pages = pages
        context.coordinator.show(index, in: pages)
        return pages
    }

    func updateUIViewController(_ pages: UIPageViewController, context: Context) {
        let changedList = context.coordinator.parent.list.version != list.version
        context.coordinator.parent = self
        if changedList { context.coordinator.show(index, in: pages) }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
        var parent: Pages
        weak var pages: UIPageViewController?
        init(_ parent: Pages) { self.parent = parent }

        func show(_ index: Int, in pages: UIPageViewController) {
            guard let page = page(index) else { return }
            pages.setViewControllers([page], direction: .forward, animated: false)
        }

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            // Window coordinates, because the photo shrinks while dragging.
            let distance = gesture.translation(in: gesture.view?.window).y
            switch gesture.state {
            case .changed: parent.onDrag(distance)
            case .ended: parent.onDragEnd(distance, gesture.velocity(in: gesture.view?.window).y)
            case .cancelled, .failed: parent.onDragEnd(0, 0)
            default: break
            }
        }

        @objc func tapVideo() { parent.onTap() }

        /// Only vertical, so swiping between photos and moving a zoomed photo keep working.
        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            let page = pages?.viewControllers?.first as? AssetPage
            // Photos handle taps themselves. On a video the tap belongs to the player unless it closes the information.
            if gesture is UITapGestureRecognizer { return page is VideoPage && parent.isInfoOpen }
            guard let pan = gesture as? UIPanGestureRecognizer, page?.isZoomed != true, page?.isSelecting != true else { return false }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.y) > abs(velocity.x) * 1.5
        }

        /// Otherwise the scroll views sometimes claim a vertical movement first, and nothing happens.
        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard gesture is UIPanGestureRecognizer, other is UIPanGestureRecognizer, let area = pages?.view else { return false }
            return other.view?.isDescendant(of: area) == true
        }

        private func page(_ index: Int) -> UIViewController? {
            guard index >= 0, index < parent.list.count else { return nil }
            let item = parent.list.item(at: index)
            let page: AssetPage = item.isVideo ? VideoPage(item: item) : PhotoPage(item: item, subjectActions: parent.subjectActions) { [weak self] in self?.parent.onTap() }
            page.index = index
            page.onInfo = { [weak self] in self?.parent.onInfo() }
            return page
        }

        func pageViewController(_ pages: UIPageViewController, viewControllerBefore controller: UIViewController) -> UIViewController? {
            (controller as? AssetPage).flatMap { page($0.index - 1) }
        }

        func pageViewController(_ pages: UIPageViewController, viewControllerAfter controller: UIViewController) -> UIViewController? {
            (controller as? AssetPage).flatMap { page($0.index + 1) }
        }

        func pageViewController(_ pages: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            guard completed, let page = pages.viewControllers?.first as? AssetPage else { return }
            parent.index = page.index
        }
    }
}

private class AssetPage: UIViewController {
    let item: PhotoItem
    var index = 0
    var loading: Task<Void, Never>?
    var onInfo: () -> Void = {}
    var isZoomed: Bool { false }
    var isSelecting: Bool { false }

    init(item: PhotoItem) {
        self.item = item
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    isolated deinit { loading?.cancel() }

    var infoAction: UIAccessibilityCustomAction {
        UIAccessibilityCustomAction(name: String(localized: "Informationen")) { [weak self] _ in
            self?.onInfo()
            return true
        }
    }

    func showFailure() {
        let label = UILabel()
        label.text = String(localized: "Konnte nicht geladen werden. Prüfe deine Internetverbindung, falls das Original nicht auf diesem Gerät liegt.")
        label.font = .brand(16, weight: .regular, style: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Theme.uiMuted
        label.textAlignment = .center
        label.numberOfLines = 0
        label.frame = view.bounds.insetBy(dx: 32, dy: 32)
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(label)
    }
}

private final class PhotoPage: AssetPage, UIScrollViewDelegate {
    private let scroll = UIScrollView()
    private let imageView = UIImageView()
    private let onTap: () -> Void
    private var original: Task<Void, Never>?
    private var isLoaded = false
    private lazy var text = TextInPicture(imageView)
    private let subjectActions: PhotoActions?
    private var subject: SubjectLift?
    private var isShown = false
    override var isZoomed: Bool { scroll.zoomScale > 1 }
    override var isSelecting: Bool { text.isSelecting || subject?.isActive == true }

    init(item: PhotoItem, subjectActions: PhotoActions?, onTap: @escaping () -> Void) {
        self.subjectActions = subjectActions
        self.onTap = onTap
        super.init(item: item)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        scroll.frame = view.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.delegate = self
        scroll.maximumZoomScale = 5
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        imageView.contentMode = .scaleAspectFit
        imageView.accessibilityIgnoresInvertColors = true
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image
        imageView.accessibilityLabel = DateText.accessibilityLabel(for: item)
        scroll.addSubview(imageView)
        view.addSubview(scroll)
        subject = subjectActions.map { SubjectLift(item, imageView, in: scroll, $0) }
        nameActions()

        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTap))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: self, action: #selector(singleTap(_:)))
        single.require(toFail: double)
        scroll.addGestureRecognizer(double)
        scroll.addGestureRecognizer(single)

        loading = Task { [weak self, item] in
            var hasPreview = false
            if let photo = item.backup { self?.imageView.image = BackupMedia.blurred(photo) }
            if let preview = await ImageLoader.image(for: item, pixels: CGSize(width: 400, height: 400), fill: false) {
                self?.imageView.image = preview
                hasPreview = true
            }
            guard !Task.isCancelled else { return }
            let side = CGFloat(min(4096, max(item.pixels.width, item.pixels.height)))
            let full = await ImageLoader.image(for: item, pixels: CGSize(width: side, height: side), fill: false)
            guard !Task.isCancelled, let self else { return }
            if let full {
                self.imageView.image = full
                self.isLoaded = true
                self.subject?.isReady = true
                self.findText()
            } else if !hasPreview { self.showFailure() }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard scroll.zoomScale == 1 || imageView.bounds.size != scroll.bounds.size else { return }
        if imageView.bounds.size != scroll.bounds.size {
            subject?.close()
            // The bars come and go, the person still looks at the same spot.
            let (zoom, area, before) = (scroll.zoomScale, scroll.contentSize, imageView.bounds.size)
            let center = CGPoint(x: (scroll.contentOffset.x + before.width / 2) / max(1, area.width), y: (scroll.contentOffset.y + before.height / 2) / max(1, area.height))
            scroll.zoomScale = 1
            imageView.frame = CGRect(origin: .zero, size: scroll.bounds.size)
            scroll.contentSize = scroll.bounds.size
            guard zoom > 1 else { return }
            scroll.zoomScale = zoom
            func offset(_ center: CGFloat, _ content: CGFloat, _ shown: CGFloat) -> CGFloat { min(max(0, center * content - shown / 2), max(0, content - shown)) }
            scroll.contentOffset = CGPoint(x: offset(center.x, scroll.contentSize.width, scroll.bounds.width), y: offset(center.y, scroll.contentSize.height, scroll.bounds.height))
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        scroll.zoomScale = 1
        original?.cancel()
        original = nil
        isShown = false
        text.stop()
        subject?.stop()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isShown = true
        findText()
    }

    private func findText() {
        guard isShown, isLoaded else { return }
        text.look { [weak self] in
            self?.nameActions()
        }
    }

    private func nameActions() {
        var actions = [infoAction]
        if let subject {
            actions.append(UIAccessibilityCustomAction(name: String(localized: "Motiv kopieren")) { [weak subject] _ in
                subject?.copyAll()
                return true
            })
        }
        if !text.text.isEmpty {
            actions.append(UIAccessibilityCustomAction(name: String(localized: "Text im Bild kopieren")) { [weak self] _ in
                UIPasteboard.general.string = self?.text.text
                return true
            })
        }
        imageView.accessibilityCustomActions = actions
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) { subject?.close() }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    /// Zooming in on a photo of the backup shows more than its preview has.
    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        guard let photo = item.backup, original == nil, scale > 1.2, max(photo.width, photo.height) > AssetExport.previewPixels else { return }
        original = Task { [weak self] in
            let image = await BackupMedia.original(of: photo)
            guard !Task.isCancelled, let self else { return }
            if let image { self.imageView.image = image } else { self.original = nil }
        }
    }

    @objc private func singleTap(_ gesture: UITapGestureRecognizer) {
        if subject?.takesTap == true {
            subject?.close()
        } else if !text.takesTap(at: gesture.location(in: imageView)) { onTap() }
    }

    @objc private func doubleTap(_ gesture: UITapGestureRecognizer) {
        let animated = !UIAccessibility.isReduceMotionEnabled
        guard scroll.zoomScale == 1 else { return scroll.setZoomScale(1, animated: animated) }
        let point = gesture.location(in: imageView)
        let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
        scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: animated)
    }
}

private final class VideoPage: AssetPage {
    private let player = AVPlayerViewController()
    private var video: BackupVideo?
    private let playButton = UIButton(configuration: .filled())

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(player)
        player.view.frame = view.bounds
        player.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        player.view.backgroundColor = .clear
        // Until it plays there is only the large button.
        player.showsPlaybackControls = false
        view.addSubview(player.view)
        player.didMove(toParent: self)
        addPlayButton()
        loading = Task { [weak self, item] in
            let shown: AVPlayer?
            var video: BackupVideo?
            switch item {
            case .device(let asset): shown = await ImageLoader.video(for: asset).map { AVPlayer(playerItem: $0) }
            case .backup(let photo):
                video = await BackupVideo(photo, isSaving: Account.shared.engine.isConnectionLimited)
                shown = video?.player
            }
            guard !Task.isCancelled, let self else { return }
            guard let shown else { return self.showFailure() }
            self.video = video
            self.player.player = shown
            self.playButton.isHidden = false
        }
    }

    private func addPlayButton() {
        playButton.configuration?.image = UIImage(systemName: "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 24))
        playButton.configuration?.baseBackgroundColor = .black.withAlphaComponent(0.7)
        playButton.configuration?.baseForegroundColor = .white
        playButton.configuration?.cornerStyle = .capsule
        playButton.accessibilityLabel = String(localized: "Video abspielen")
        playButton.accessibilityCustomActions = [infoAction]
        playButton.isHidden = true
        playButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            playButton.isHidden = true
            // The controls darken all around the picture, on a light background that turns grey.
            UIView.animate(withDuration: 0.2) { self.player.view.backgroundColor = .black }
            player.showsPlaybackControls = true
            player.player?.play()
        }, for: .primaryActionTriggered)
        playButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(playButton)
        NSLayoutConstraint.activate([
            playButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            playButton.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            playButton.widthAnchor.constraint(equalToConstant: 72),
            playButton.heightAnchor.constraint(equalToConstant: 72),
        ])
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        player.player?.pause()
        player.showsPlaybackControls = false
        player.view.backgroundColor = .clear
        playButton.isHidden = player.player == nil
    }
}

/// Pulls the information up and down. As a gesture of UIKit it takes the touch away from a button it started on, and leaves moving sideways to the row of faces.
private struct InfoPull: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let onMove: (CGFloat) -> Void
    let onEnd: (_ distance: CGFloat, _ velocity: CGFloat) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let speed = (gesture as? UIPanGestureRecognizer)?.velocity(in: nil) else { return false }
            return abs(speed.y) > abs(speed.x)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) { pan.isEnabled = isEnabled }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        // In the window, because the views themselves move with the finger.
        let distance = pan.translation(in: nil).y
        switch pan.state {
        case .began, .changed: onMove(distance)
        case .ended: onEnd(distance, pan.velocity(in: nil).y)
        case .cancelled, .failed: onEnd(0, 0)
        default: break
        }
    }
}
