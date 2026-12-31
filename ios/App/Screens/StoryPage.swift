import AVFoundation
import SwiftUI

/// The photos of one earlier year, in the order they were taken.
nonisolated struct StoryChapter: Hashable, Sendable {
    let yearsAgo: Int
    let source: PhotoSource
    let items: [PhotoItem]

    var title: String { String(localized: "Vor \(yearsAgo) Jahren") }

    @MainActor static func load(_ library: PhotoLibrary) async -> [StoryChapter] {
        guard library.timeline != nil else { return [] }
        var chapters: [StoryChapter] = []
        for (yearsAgo, range) in Memories.ranges(today: .now, years: library.years(until: .now), calendar: .current) {
            let source = PhotoSource.search(SearchQuery(dates: [range], leavesOutArchive: true))
            let list = await library.list(source)
            if list.count > 0 { chapters.append(StoryChapter(yearsAgo: yearsAgo, source: source, items: list.items(in: 0..<list.count).reversed())) }
        }
        return chapters
    }
}

/// Where somebody is in the look back.
nonisolated struct StoryPlace: Equatable, Sendable {
    private(set) var chapters: [StoryChapter]
    private(set) var chapter: Int
    private(set) var position = 0

    /// `nil` when there is nothing to show.
    init?(_ chapters: [StoryChapter], yearsAgo: Int?) {
        guard !chapters.isEmpty, chapters.allSatisfy({ !$0.items.isEmpty }) else { return nil }
        self.chapters = chapters
        chapter = chapters.firstIndex { $0.yearsAgo == yearsAgo } ?? 0
    }

    var current: StoryChapter { chapters[chapter] }
    var item: PhotoItem { current.items[position] }
    var following: PhotoItem? {
        var next = self
        return next.forward() ? next.item : nil
    }

    /// Returns `false` at the very end.
    mutating func forward() -> Bool {
        guard position + 1 < current.items.count else { return nextChapter() }
        position += 1
        return true
    }

    /// At the very beginning it stays.
    mutating func back() {
        if position > 0 { position -= 1 } else if chapter > 0 {
            chapter -= 1
            position = current.items.count - 1
        }
    }

    mutating func nextChapter() -> Bool {
        guard chapter + 1 < chapters.count else { return false }
        (chapter, position) = (chapter + 1, 0)
        return true
    }

    mutating func previousChapter() { (chapter, position) = (max(0, chapter - 1), 0) }

    /// The same place after photos came or went, otherwise the closest one.
    func moved(to new: [StoryChapter]) -> StoryPlace? {
        guard var place = StoryPlace(new, yearsAgo: current.yearsAgo) else { return nil }
        guard place.current.yearsAgo == current.yearsAgo else { return place }
        place.position = place.current.items.firstIndex { $0.id == item.id } ?? min(position, place.current.items.count - 1)
        return place
    }
}

/// Which look back to open, `nil` for the newest year.
struct StoryStart: Identifiable {
    let id = UUID()
    var yearsAgo: Int?
}

/// Photos and videos of this day in earlier years over the whole screen, one after the other.
struct StoryPage: View {
    let start: StoryStart

    @Environment(PhotoLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var hasVoiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var hasSwitchControl
    @State private var place: StoryPlace?
    @State private var clock = StoryClock()
    @State private var pictures = StoryPictures()
    @State private var actions = PhotoActions()
    @State private var gridOf: Grid?
    @State private var isPaused = false
    @State private var isHolding = false
    @State private var drag: CGFloat = 0
    @State private var isLeaving = false
    @GestureState private var isTouched = false

    private struct Grid: Identifiable {
        let source: PhotoSource
        let title: String
        var id: PhotoSource { source }
    }

    /// Nothing moves on by itself for somebody who needs more time, or while something lies above.
    private var rests: Bool {
        isPaused || isTouched || scenePhase != .active || AppLock.shared.needsKey || gridOf != nil
            || actions.panel != nil || actions.isPreparing || actions.errorMessage != nil || actions.incomplete != nil
    }
    private var goesOn: Bool { !hasVoiceOver && !hasSwitchControl && !reduceMotion }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let place { story(place) } else { ProgressView().tint(.white) }
        }
        .statusBarHidden()
        .presentationBackground(.black)
        .accessibilityAction(.escape) { dismiss() }
        .task(id: library.revision) {
            guard library.timeline != nil else { return }
            let chapters = await StoryChapter.load(library)
            guard !Task.isCancelled else { return }
            let new = place.map { $0.moved(to: chapters) } ?? StoryPlace(chapters, yearsAgo: start.yearsAgo)
            if let new { place = new } else { dismiss() }
        }
        .onChange(of: rests, initial: true) { clock.isResting = rests }
        .onChange(of: rests || !goesOn, initial: true) { UIApplication.shared.isIdleTimerDisabled = !(rests || !goesOn) }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .task(id: isTouched) {
            guard isTouched else { return isHolding = false }
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled { isHolding = true }
        }
        // A swipe to the home screen takes the finger away without an end.
        .onChange(of: isTouched) { if !isTouched, drag != 0, !isLeaving { withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { drag = 0 } } }
        .fullPage(item: $gridOf) { PhotoListScreen(source: $0.source, title: $0.title).swipesOutOfPanel() }
        .photoActions(actions)
    }

    private func story(_ place: StoryPlace) -> some View {
        ZStack {
            StoryMedia(item: place.item, clock: clock, pictures: pictures, goesOn: goesOn) { move { $0.forward() } }
                .id(place.item.id)
                .ignoresSafeArea()
                .accessibilityHidden(true)
            touchArea(place)
            VStack(spacing: 0) {
                top(place)
                Spacer(minLength: 0)
                bottom(place)
            }
            .opacity(isHolding || drag > 20 ? 0 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHolding)
        }
        .offset(y: max(0, drag))
        .task(id: place.item.id) { pictures.keep([place.item, place.following].compactMap(\.self)) }
    }

    // MARK: Moving on

    private func move(_ step: (inout StoryPlace) -> Bool) {
        guard var next = place else { return }
        guard step(&next) else { return dismiss() }
        if next == place { clock.startOver() } else { place = next }
    }

    private func back() { move { $0.back(); return true } }

    private func touchArea(_ place: StoryPlace) -> some View {
        GeometryReader { area in
            Color.clear
                .contentShape(.rect)
                // Global, because the area moves with the finger.
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .updating($isTouched) { _, isTouched, _ in isTouched = true }
                        .onChanged { drag = abs($0.translation.height) > abs($0.translation.width) ? $0.translation.height : 0 }
                        .onEnded { end($0, width: area.size.width) }
                )
        }
        .ignoresSafeArea()
        .accessibilityElement()
        .accessibilityIdentifier("story")
        .accessibilityLabel(DateText.accessibilityLabel(for: place.item))
        .accessibilityValue("\(place.position + 1) von \(place.current.items.count)")
        .accessibilityAddTraits(.isImage)
        .accessibilityHint("Nach oben oder unten wischen, um weiterzugehen.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: move { $0.forward() }
            case .decrement: back()
            @unknown default: break
            }
        }
    }

    private func end(_ touch: DragGesture.Value, width: CGFloat) {
        let (across, down) = (touch.translation.width, touch.translation.height)
        if down > abs(across), down > 110 || touch.predictedEndTranslation.height > 320 {
            isLeaving = true
            return dismiss()
        }
        if abs(across) > 60, abs(across) > abs(down) {
            return move { place in
                if across < 0 { return place.nextChapter() }
                place.previousChapter()
                return true
            }
        }
        // Who has held the photo only wanted to look at it longer.
        guard !isHolding, abs(across) < 12, abs(down) < 12 else { return }
        if touch.location.x < width / 3 { back() } else { move { $0.forward() } }
    }

    // MARK: Around the photo

    private func top(_ place: StoryPlace) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            StoryProgress(clock: clock, position: place.position, count: place.current.items.count).accessibilityHidden(true)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(place.current.title).font(.brand(19, .bold, relativeTo: .title3)).accessibilityAddTraits(.isHeader)
                    Text(DateText.fullDay(place.item.date)).font(.brand(14, relativeTo: .footnote)).foregroundStyle(.white)
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                Spacer(minLength: 8)
                if goesOn || place.item.isVideo {
                    IconButton(icon: isPaused ? "play.fill" : "pause.fill", label: isPaused ? "Fortsetzen" : "Anhalten") { isPaused.toggle() }.accessibilityIdentifier("story-pause")
                }
                IconButton(icon: "xmark", label: "Schließen") { dismiss() }.accessibilityIdentifier("story-close")
            }
        }
        .foregroundStyle(.white)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.top, 8)
        .padding(.bottom, 48)
        .background { shade(.top).ignoresSafeArea() }
    }

    private func bottom(_ place: StoryPlace) -> some View {
        ActionBar(items: [
            .init(icon: "square.and.arrow.up", label: "Teilen", id: "share") { actions.share([place.item]) },
        ] + (place.item.isOwn ? [
            .init(icon: place.item.isFavorite ? "heart.fill" : "heart", label: "Favorit", id: "favorite", isOn: place.item.isFavorite) { actions.toggleFavorite([place.item]) },
        ] : []) + [
            .init(icon: "square.grid.2x2", label: "Alle ansehen", id: "story-all") { gridOf = Grid(source: place.current.source, title: place.current.title) },
        ])
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
        .padding(.top, 28)
        .padding(.bottom, 8)
        .background { shade(.bottom).ignoresSafeArea() }
    }

    /// White on a bright sky would not be readable.
    private func shade(_ edge: UnitPoint) -> some View {
        LinearGradient(stops: [.init(color: .black.opacity(0.75), location: 0), .init(color: .black.opacity(0.6), location: 0.7), .init(color: .clear, location: 1)], startPoint: edge, endPoint: edge == .top ? .bottom : .top).allowsHitTesting(false)
    }
}

/// How much of the current photo is over. Apart from the page, so that only the line is drawn again and again.
@Observable
final class StoryClock {
    static let photo: TimeInterval = 5
    var isResting = false
    var progress = 0.0
    /// Counts up when the same photo starts once more.
    private(set) var round = 0

    func startOver() {
        progress = 0
        round += 1
    }
}

private struct StoryProgress: View {
    let clock: StoryClock
    let position: Int
    let count: Int

    /// More would be too thin to see.
    private static let most = 30

    var body: some View {
        HStack(spacing: 4) {
            if count > Self.most { part((Double(position) + clock.progress) / Double(count)) } else {
                ForEach(0..<count, id: \.self) { part($0 < position ? 1 : $0 == position ? clock.progress : 0) }
            }
        }
        .frame(height: 3)
        .padding(.trailing, 8)
    }

    private func part(_ share: Double) -> some View {
        Capsule().fill(.white.opacity(0.4)).overlay(alignment: .leading) {
            GeometryReader { area in Rectangle().fill(.white).frame(width: area.size.width * min(1, max(0, share))) }
        }
        .clipShape(.capsule)
    }
}

/// The next photo is loaded ahead, so a tap shows it at once.
final class StoryPictures {
    private var tasks: [String: Task<UIImage?, Never>] = [:]

    func picture(of item: PhotoItem) -> Task<UIImage?, Never> {
        if let task = tasks[item.id] { return task }
        let side = CGFloat(min(2600, max(1, item.pixels.width, item.pixels.height)))
        let task = Task { await ImageLoader.image(for: item, pixels: CGSize(width: side, height: side), fill: false) }
        tasks[item.id] = task
        return task
    }

    func keep(_ items: [PhotoItem]) {
        let ids = Set(items.map(\.id))
        for (id, task) in tasks where !ids.contains(id) {
            task.cancel()
            tasks[id] = nil
        }
        for item in items where !item.isVideo { _ = picture(of: item) }
    }

    isolated deinit { tasks.values.forEach { $0.cancel() } }
}

private struct StoryMedia: View {
    let item: PhotoItem
    let clock: StoryClock
    let pictures: StoryPictures
    let goesOn: Bool
    let onEnd: () -> Void
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    /// Feeds the player with a video of the backup.
    @State private var video: BackupVideo?
    @State private var isReady = false
    @State private var hasFailed = false
    @State private var isWaiting = false

    private struct Run: Hashable {
        let isReady: Bool
        let round: Int
        let goesOn: Bool
    }

    var body: some View {
        ZStack {
            if let image { Image(uiImage: image).resizable().scaledToFit().accessibilityIgnoresInvertColors() }
            if let player { PlayerLayer(player: player).accessibilityIgnoresInvertColors() }
            if hasFailed {
                Text("Konnte nicht geladen werden. Prüfe deine Internetverbindung, falls das Original nicht auf diesem Gerät liegt.")
                    .font(.brand(16)).foregroundStyle(.white).multilineTextAlignment(.center).padding(32)
            } else if isWaiting { ProgressView().tint(.white) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await load() }
        .task {
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled, !isReady { isWaiting = true }
        }
        .task(id: Run(isReady: isReady, round: clock.round, goesOn: goesOn)) { if isReady { await run() } }
        .onDisappear { player?.pause() }
    }

    private func load() async {
        clock.progress = 0
        if let photo = item.backup { image = BackupMedia.blurred(photo) }
        if let preview = await ImageLoader.image(for: item, pixels: CGSize(width: 400, height: 400), fill: false), !Task.isCancelled { image = preview }
        guard !Task.isCancelled else { return }
        if item.isVideo {
            switch item {
            case .device(let asset): player = await ImageLoader.video(for: asset).map { AVPlayer(playerItem: $0) }
            case .backup(let photo):
                video = await BackupVideo(photo, isSaving: Account.shared.engine.isConnectionLimited)
                player = video?.player
            }
            hasFailed = player == nil
        } else {
            let full = await pictures.picture(of: item).value
            guard !Task.isCancelled else { return }
            if let full { image = full } else { hasFailed = image == nil }
        }
        guard !Task.isCancelled else { return }
        (isReady, isWaiting) = (true, false)
    }

    /// Counts only what was really seen: not while it is held, nor while a video is still loading.
    private func run() async {
        if let player, !hasFailed { await player.seek(to: .zero) }
        var seen: TimeInterval = 0
        var last = ContinuousClock.now
        while !Task.isCancelled {
            let now = ContinuousClock.now
            let step = last.duration(to: now) / .seconds(1)
            last = now
            if let player, !hasFailed {
                if player.currentItem?.status == .failed { (hasFailed, isWaiting) = (true, false); continue }
                if clock.isResting { player.pause() } else if player.timeControlStatus == .paused { player.play() }
                isWaiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                let known = player.currentItem?.duration.seconds ?? 0
                let length = known.isFinite && known > 0 ? known : item.duration
                let time = player.currentTime().seconds
                if length > 0, time.isFinite {
                    clock.progress = time / length
                    if time >= length - 0.05 {
                        player.pause()
                        return goesOn ? onEnd() : ()
                    }
                }
            } else if goesOn {
                if !clock.isResting { seen += step }
                clock.progress = seen / StoryClock.photo
                if seen >= StoryClock.photo { return onEnd() }
            } else {
                clock.progress = 1
                return
            }
            try? await Task.sleep(for: .milliseconds(33))
        }
    }
}

private struct PlayerLayer: UIViewRepresentable {
    let player: AVPlayer

    final class Screen: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
    }

    func makeUIView(context: Context) -> Screen {
        let view = Screen()
        view.isUserInteractionEnabled = false
        (view.layer as? AVPlayerLayer)?.player = player
        return view
    }

    func updateUIView(_ view: Screen, context: Context) {}
}
