import Photos
import SwiftUI
import UIKit

struct PhotoGrid: UIViewRepresentable {
    let list: PhotoList
    @Binding var columns: Int
    @Binding var selection: Set<String>
    @Binding var isSelecting: Bool
    var bottomInset: CGFloat = 0
    var top: AnyView?
    /// Photos that get the small sign for "not saved yet".
    var unsaved: Set<String> = []
    var onOpen: (Int) -> Void
    var onTopSection: (TimelineSection?) -> Void = { _ in }

    func makeUIView(context: Context) -> PhotoGridView {
        let view = PhotoGridView()
        update(view)
        return view
    }

    func updateUIView(_ view: PhotoGridView, context: Context) { update(view) }

    private func update(_ view: PhotoGridView) {
        view.onOpen = onOpen
        view.onTopSection = onTopSection
        view.onColumns = { columns = $0 }
        view.onSelection = { ids, selecting in
            if selection != ids { selection = ids }
            if isSelecting != selecting { isSelecting = selecting }
        }
        view.setBottomInset(bottomInset)
        view.setTop(top)
        view.setUnsaved(unsaved)
        view.show(list, columns: columns)
        view.setSelection(selection, isSelecting: isSelecting)
    }
}

final class PhotoGridView: UIView {
    var onOpen: (Int) -> Void = { _ in }
    var onTopSection: (TimelineSection?) -> Void = { _ in }
    var onColumns: (Int) -> Void = { _ in }
    var onSelection: (Set<String>, Bool) -> Void = { _, _ in }

    private let layout = UICollectionViewFlowLayout()
    private let collection: UICollectionView
    private let handle = ScrubHandle()
    private var handleTop: NSLayoutConstraint?
    private let images = PHCachingImageManager()
    private let imageOptions: PHImageRequestOptions = {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        return options
    }()

    private var list = PhotoList.empty
    private var sections: [TimelineSection] = []
    private var columns = GridZoom.standard
    private var selection: Set<String> = []
    private var isSelecting = false
    private var unsaved: Set<String> = []
    private var topSection: Int?
    private var laidOutWidth: CGFloat = 0
    private var hideHandle: Task<Void, Never>?
    private var isScrubbing = false
    private var top: UIHostingController<AnyView>?
    private var topHeight: CGFloat = 0

    private var grouping: TimelineGrouping { GridZoom.grouping(for: columns) }

    override init(frame: CGRect) {
        collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: frame)
        layout.minimumInteritemSpacing = 0
        collection.backgroundColor = Theme.uiBackground
        collection.dataSource = self
        collection.delegate = self
        collection.prefetchDataSource = self
        collection.alwaysBounceVertical = true
        collection.showsVerticalScrollIndicator = false
        collection.contentInsetAdjustmentBehavior = .never
        collection.allowsMultipleSelectionDuringEditing = true
        collection.register(PhotoCell.self, forCellWithReuseIdentifier: PhotoCell.reuseID)
        collection.register(SectionHeader.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader, withReuseIdentifier: SectionHeader.reuseID)
        collection.accessibilityIdentifier = "photoGrid"

        for view in [collection, handle] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let top = handle.topAnchor.constraint(equalTo: topAnchor)
        handleTop = top
        NSLayoutConstraint.activate([
            collection.topAnchor.constraint(equalTo: topAnchor),
            collection.bottomAnchor.constraint(equalTo: bottomAnchor),
            collection.leadingAnchor.constraint(equalTo: leadingAnchor),
            collection.trailingAnchor.constraint(equalTo: trailingAnchor),
            handle.trailingAnchor.constraint(equalTo: trailingAnchor),
            top,
        ])
        handle.alpha = 0
        handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(scrub)))
        handle.onStep = { [weak self] in self?.stepMonth(towardsPast: $0) }

        let pinchGesture = UIPinchGestureRecognizer(target: self, action: #selector(pinch))
        pinchGesture.delegate = self
        collection.addGestureRecognizer(pinchGesture)
        collection.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(longPress)))
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: PhotoGridView, _) in
            view.layout.invalidateLayout()
            view.layOutTop()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    // MARK: Content

    func show(_ list: PhotoList, columns: Int) {
        let isSameList = self.list.version == list.version
        if isSameList && self.columns == columns { return }
        if isSameList {
            applyZoom(columns, around: centerIndex())
            return
        }
        // Favouriting changes the photos but not their order, so the grid must not jump or flash.
        let keepsLayout = self.columns == columns && self.list.days == list.days && self.list.count == list.count && self.list.stacks == list.stacks
        let anchor = keepsLayout ? nil : currentAnchor()
        self.list = list
        self.columns = columns
        sections = list.sections(for: grouping)
        images.stopCachingImagesForAllAssets()
        if keepsLayout {
            collection.reconfigureItems(at: collection.indexPathsForVisibleItems)
        } else {
            topSection = nil
            updateItemSize()
            collection.reloadData()
            if let anchor { restore(anchor) }
            restoreSelection()
        }
        reportTopSection()
    }

    /// The topmost photo on the screen. Photos arriving above it must not move it away.
    private func currentAnchor() -> (id: String, y: CGFloat)? {
        guard window != nil, collection.contentOffset.y > 1,
              let path = collection.indexPathsForVisibleItems.min(), let frame = layout.layoutAttributesForItem(at: path)?.frame else { return nil }
        return (item(at: path).id, frame.minY - collection.contentOffset.y)
    }

    private func restore(_ anchor: (id: String, y: CGFloat)) {
        collection.layoutIfNeeded()
        guard let path = list.index(of: anchor.id).flatMap(indexPath), let frame = layout.layoutAttributesForItem(at: path)?.frame else { return }
        collection.contentOffset.y = min(max(0, frame.minY - anchor.y), scrollableHeight)
    }

    func setUnsaved(_ ids: Set<String>) {
        guard ids != unsaved else { return }
        unsaved = ids
        for path in collection.indexPathsForVisibleItems where sections.indices.contains(path.section) {
            (collection.cellForItem(at: path) as? PhotoCell)?.isUnsaved = columns < 6 && ids.contains(item(at: path).id)
        }
    }

    /// Part of the first header, so that all positions below stay simple.
    func setTop(_ view: AnyView?) {
        guard view != nil || top != nil else { return }
        if let view {
            if let top { top.rootView = view } else {
                let new = UIHostingController(rootView: view)
                new.view.backgroundColor = .clear
                new.safeAreaRegions = []
                collection.addSubview(new.view)
                top = new
            }
        } else {
            top?.view.removeFromSuperview()
            top = nil
        }
        layOutTop()
    }

    private func layOutTop() {
        let height = top.map { $0.sizeThatFits(in: CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height } ?? 0
        top?.view.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        top?.view.layer.zPosition = 1
        guard height != topHeight else { return }
        let difference = height - topHeight
        topHeight = height
        let isScrolled = collection.contentOffset.y > 1
        layout.invalidateLayout()
        (collection.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: 0)) as? SectionHeader)?.spaceAbove = height
        collection.layoutIfNeeded()
        if isScrolled { collection.contentOffset.y = max(0, collection.contentOffset.y + difference) }
    }

    func setBottomInset(_ inset: CGFloat) {
        guard collection.contentInset.bottom != inset else { return }
        collection.contentInset.bottom = inset
    }

    override func layoutSubviews() {
        let isAtTop = collection.contentOffset.y <= 1
        super.layoutSubviews()
        guard bounds.width != laidOutWidth else { return }
        let index = laidOutWidth > 0 && !isAtTop ? centerIndex() : nil
        laidOutWidth = bounds.width
        updateItemSize()
        layOutTop()
        if let path = index.flatMap(indexPath) {
            collection.layoutIfNeeded()
            collection.scrollToItem(at: path, at: .centeredVertically, animated: false)
        }
        collection.layoutIfNeeded()
        reportTopSection()
    }

    private func updateItemSize() {
        let spacing: CGFloat = columns >= 6 ? 1 : 2
        let side = GridZoom.itemSide(width: bounds.width, columns: GridZoom.columnsOnScreen(columns, width: bounds.width), spacing: spacing, scale: traitCollection.displayScale)
        guard side > 0 else { return }
        layout.itemSize = CGSize(width: side, height: side)
        layout.minimumLineSpacing = spacing
        layout.invalidateLayout()
    }

    private func item(at path: IndexPath) -> PhotoItem {
        list.item(at: globalIndex(path))
    }

    private func globalIndex(_ path: IndexPath) -> Int {
        sections[path.section].range.lowerBound + path.item
    }

    private func indexPath(_ index: Int) -> IndexPath? {
        TimelineBuilder.section(containing: index, in: sections).map {
            IndexPath(item: index - sections[$0].range.lowerBound, section: $0)
        }
    }

    private func centerIndex() -> Int? {
        let center = CGPoint(x: collection.bounds.midX, y: collection.bounds.midY)
        return nearestIndex(to: center)
    }

    private func nearestIndex(to point: CGPoint) -> Int? {
        if let path = collection.indexPathForItem(at: point) { return globalIndex(path) }
        let nearest = collection.indexPathsForVisibleItems.min {
            distance(from: $0, to: point) < distance(from: $1, to: point)
        }
        return nearest.map(globalIndex)
    }

    private func distance(from path: IndexPath, to point: CGPoint) -> CGFloat {
        guard let frame = layout.layoutAttributesForItem(at: path)?.frame else { return .greatestFiniteMagnitude }
        return hypot(frame.midX - point.x, frame.midY - point.y)
    }

    // MARK: Zoom

    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        guard gesture.state == .changed else { return }
        let next: Int? = if gesture.scale > 1.3 {
            GridZoom.larger(than: columns)
        } else if gesture.scale < 0.75 {
            GridZoom.smaller(than: columns)
        } else {
            nil
        }
        guard let next else { return }
        gesture.scale = 1
        applyZoom(next, around: nearestIndex(to: gesture.location(in: collection)))
        UISelectionFeedbackGenerator().selectionChanged()
        onColumns(next)
    }

    /// Changes the size and keeps the photo at `index` where it was on screen.
    private func applyZoom(_ newColumns: Int, around index: Int?) {
        let oldY = index.flatMap(indexPath)
            .flatMap { layout.layoutAttributesForItem(at: $0) }
            .map { $0.frame.midY - collection.contentOffset.y }
        let change = { [self] in
            columns = newColumns
            sections = list.sections(for: grouping)
            topSection = nil
            updateItemSize()
            collection.reloadData()
            collection.layoutIfNeeded()
            if let oldY, let path = index.flatMap(indexPath), let frame = layout.layoutAttributesForItem(at: path)?.frame {
                let lowest = max(0, collection.contentSize.height + collection.contentInset.bottom - collection.bounds.height)
                collection.contentOffset.y = min(max(0, frame.midY - oldY), lowest)
                collection.layoutIfNeeded()
            }
            restoreSelection()
        }
        if UIAccessibility.isReduceMotionEnabled || window == nil {
            change()
        } else {
            UIView.transition(with: collection, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction], animations: change)
        }
        reportTopSection()
    }

    // MARK: Selection

    func setSelection(_ ids: Set<String>, isSelecting: Bool) {
        guard ids != selection || isSelecting != self.isSelecting else { return }
        selection = ids
        self.isSelecting = isSelecting
        collection.isEditing = isSelecting
        for case let cell as PhotoCell in collection.visibleCells { cell.showsSelection = isSelecting }
        restoreSelection()
    }

    private func restoreSelection() {
        collection.indexPathsForSelectedItems?.forEach { path in
            if !selection.contains(item(at: path).id) { collection.deselectItem(at: path, animated: false) }
        }
        for path in collection.indexPathsForVisibleItems where selection.contains(item(at: path).id) {
            collection.selectItem(at: path, animated: false, scrollPosition: [])
        }
        updateVisibleHeaders()
    }

    private func updateVisibleHeaders() {
        for path in collection.indexPathsForVisibleSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader) {
            let header = collection.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: path) as? SectionHeader
            header?.setSelected(isWholeSectionSelected(path.section), title: title(of: path.section))
        }
    }

    private func isWholeSectionSelected(_ section: Int) -> Bool {
        guard isSelecting, selection.count >= sections[section].range.count else { return false }
        return sections[section].range.allSatisfy { selection.contains(list.item(at: $0).id) }
    }

    private func toggleSection(_ section: Int) {
        guard sections.indices.contains(section) else { return }
        let ids = list.items(in: sections[section].range).map(\.id)
        var next = selection
        if isWholeSectionSelected(section) { next.subtract(ids) } else { next.formUnion(ids) }
        change(selection: next, isSelecting: true)
    }

    private func change(selection ids: Set<String>, isSelecting: Bool) {
        setSelection(ids, isSelecting: isSelecting)
        onSelection(ids, isSelecting)
    }

    @objc private func longPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, !isSelecting,
              let path = collection.indexPathForItem(at: gesture.location(in: collection)) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        change(selection: [item(at: path).id], isSelecting: true)
    }

    // MARK: Time

    private func title(of section: Int) -> String {
        if let title = sections[section].title { return title }
        let start = sections[section].start
        return grouping == .day ? DateText.day(start) : DateText.month(start)
    }

    /// The full date does not fit into one line with very large text.
    private func shownTitle(of section: Int) -> String {
        guard sections[section].title == nil, grouping == .day, traitCollection.preferredContentSizeCategory.isAccessibilityCategory else { return title(of: section) }
        return DateText.day(sections[section].start, isShort: true)
    }

    private func reportTopSection() {
        let y = collection.contentOffset.y + 1
        let first = layout.layoutAttributesForElements(in: CGRect(x: 0, y: y, width: max(1, bounds.width), height: max(1, bounds.height / 2)))?
            .map(\.indexPath.section).min()
        guard first != topSection || first == nil else { return }
        topSection = first
        let section = first.map { sections[$0] }
        handle.text = section?.title ?? DateText.monthAndYear(section?.start)
        // Reported after the current SwiftUI update, which must not change state itself.
        Task { onTopSection(section) }
    }

    private var scrollableHeight: CGFloat {
        max(0, collection.contentSize.height + collection.contentInset.bottom - collection.bounds.height)
    }

    private var handleTravel: CGFloat {
        max(1, bounds.height - collection.contentInset.bottom - 48 - 16)
    }

    private func moveHandle() {
        let fraction = scrollableHeight > 0 ? min(1, max(0, collection.contentOffset.y / scrollableHeight)) : 0
        handleTop?.constant = 8 + fraction * handleTravel
    }

    private func showHandle() {
        guard scrollableHeight > bounds.height, !isSelecting else { return }
        hideHandle?.cancel()
        if handle.alpha < 1 { UIView.animate(withDuration: 0.15) { self.handle.alpha = 1 } }
    }

    private func hideHandleSoon() {
        hideHandle?.cancel()
        guard !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning else { return }
        hideHandle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled, let self, !self.isScrubbing else { return }
            UIView.animate(withDuration: 0.25) { self.handle.alpha = 0 }
        }
    }

    @objc private func scrub(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            isScrubbing = true
            collection.setContentOffset(collection.contentOffset, animated: false)
            showHandle()
        case .changed:
            let fraction = min(1, max(0, (gesture.location(in: self).y - 24 - 8) / handleTravel))
            collection.contentOffset.y = fraction * scrollableHeight
        default:
            isScrubbing = false
            hideHandleSoon()
        }
    }

    private func stepMonth(towardsPast: Bool) {
        guard let current = topSection.map({ sections[$0].range.lowerBound }),
              let month = TimelineBuilder.section(containing: current, in: list.months) else { return }
        let target = month + (towardsPast ? 1 : -1)
        guard list.months.indices.contains(target), let path = indexPath(list.months[target].range.lowerBound),
              let header = layout.layoutAttributesForSupplementaryView(ofKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: path.section)) else { return }
        collection.contentOffset.y = min(header.frame.minY, scrollableHeight)
        reportTopSection()
    }
}

extension PhotoGridView: UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UICollectionViewDataSourcePrefetching {
    func numberOfSections(in collectionView: UICollectionView) -> Int { sections.count }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        sections[section].range.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: PhotoCell.reuseID, for: indexPath)
        guard let cell = cell as? PhotoCell else { return cell }
        let item = item(at: indexPath)
        cell.configure(item, images: images, pixels: thumbnailPixels, options: imageOptions, showsBadges: columns < 6, isStack: columns < 6 && list.stack(of: item) != nil)
        cell.isUnsaved = columns < 6 && unsaved.contains(item.id)
        cell.showsSelection = isSelecting
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard isSelecting, selection.contains(item(at: indexPath).id), !cell.isSelected else { return }
        collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
    }

    func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath) -> UICollectionReusableView {
        let view = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: SectionHeader.reuseID, for: indexPath)
        let count = sections[indexPath.section].range.count
        (view as? SectionHeader)?.configure(
            title: title(of: indexPath.section), shown: shownTitle(of: indexPath.section), detail: count.formatted(),
            isSelected: isWholeSectionSelected(indexPath.section), spaceAbove: indexPath.section == 0 ? topHeight : 0
        ) { [weak self] in self?.toggleSection(indexPath.section) }
        return view
    }

    func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout, referenceSizeForHeaderInSection section: Int) -> CGSize {
        let text = UIFontMetrics(forTextStyle: .headline).scaledValue(for: 22, compatibleWith: traitCollection)
        return CGSize(width: bounds.width, height: max(46, text + 20) + (section == 0 ? topHeight : 0))
    }

    private var thumbnailPixels: CGSize {
        let side = max(1, layout.itemSize.width * traitCollection.displayScale)
        return CGSize(width: side, height: side)
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard !isScrubbing else { return }
        images.startCachingImages(for: assets(at: indexPaths), targetSize: thumbnailPixels, contentMode: .aspectFill, options: imageOptions)
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        images.stopCachingImages(for: assets(at: indexPaths), targetSize: thumbnailPixels, contentMode: .aspectFill, options: imageOptions)
    }

    /// Prefetch calls can still arrive for a list that has just been replaced.
    private func assets(at paths: [IndexPath]) -> [PHAsset] {
        paths.filter { sections.indices.contains($0.section) && $0.item < sections[$0.section].range.count }.compactMap { item(at: $0).asset }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard isSelecting else {
            collectionView.deselectItem(at: indexPath, animated: false)
            onOpen(globalIndex(indexPath))
            return
        }
        selection.insert(item(at: indexPath).id)
        selectionChanged()
    }

    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
        guard isSelecting else { return }
        selection.remove(item(at: indexPath).id)
        selectionChanged()
    }

    private func selectionChanged() {
        updateVisibleHeaders()
        onSelection(selection, true)
    }

    func collectionView(_ collectionView: UICollectionView, shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
        // Outside of selecting, two fingers are for zooming.
        isSelecting
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        reportTopSection()
        moveHandle()
        guard scrollView.isDragging || scrollView.isDecelerating || isScrubbing else { return }
        showHandle()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { hideHandleSoon() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { hideHandleSoon() }
}

extension PhotoGridView: UIGestureRecognizerDelegate {
    /// The scroll gesture often starts before both fingers are down, zooming still has to work then.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        !(other is UILongPressGestureRecognizer)
    }
}
