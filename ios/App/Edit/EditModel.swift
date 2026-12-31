import AVFoundation
import Observation
import SwiftUI

/// The state of the open editor. Pictures are calculated one after the other, only the latest wish counts.
@Observable
final class EditModel {
    enum Phase: Equatable { case opening(Double?), ready, failed(String) }
    enum Tool: String, CaseIterable, Identifiable { case look, crop, cover, draw, live, trim; var id: String { rawValue } }

    let item: PhotoItem
    private(set) var phase = Phase.opening(nil)
    private(set) var history = EditHistory(EditRecipe())
    /// What the recipe was when it was opened.
    private var start = EditRecipe()
    private(set) var source: EditSource?
    /// Of the upright original, in pixels.
    private(set) var size = CGSize(width: 1, height: 1)
    private(set) var picture: UIImage?
    private(set) var saving: Double?
    private(set) var isSaving = false
    /// Suggested by the picture itself, in degrees.
    private(set) var horizon: Double?
    var errorMessage: String?
    var tool = Tool.look { didSet { if tool != oldValue { (selection, isPicking) = (nil, false); render() } } }
    /// The cover or the words that are being changed.
    var selection: UUID?
    var pen = EditPen.last
    /// For the double tap on the Apple Pencil.
    @ObservationIgnored private var penBefore = EditPen.Kind.eraser
    /// The next touch on the picture chooses the color.
    var isPicking = false
    var showsBefore = false { didSet { if showsBefore != oldValue { render() } } }

    // Films
    private(set) var duration = 0.0
    private(set) var player: AVPlayer?

    @ObservationIgnored private var small: EditSmall?
    @ObservationIgnored private var rendering: Task<Void, Never>?
    @ObservationIgnored private var wish: Wish?
    /// What the picture shows or will show next.
    @ObservationIgnored private var shownWish: Wish?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var savingTask: Task<Void, Never>?
    @ObservationIgnored private var automatic: [EditControl: Double]?

    init(_ item: PhotoItem) {
        self.item = item
        if item.isVideo { tool = .trim }
    }

    var recipe: EditRecipe { history.now }
    var hasChanges: Bool { recipe != start }
    var isVideo: Bool { item.isVideo }
    var box: CGSize { recipe.frame.box(size) }
    var tools: [Tool] { isVideo ? [.trim, .crop, .look] : source?.isLive == true ? [.look, .crop, .cover, .draw, .live] : [.look, .crop, .cover, .draw] }

    /// The part of the box that is on the screen.
    var shownPart: CGRect { tool == .crop ? EditFrame.whole : recipe.frame.cut(of: size) }
    /// The size of what is on the screen, for its shape.
    var shownSize: CGSize { CGSize(width: shownPart.width * box.width, height: shownPart.height * box.height) }

    // MARK: Opening

    func open() async {
        do {
            let source = try await EditSource.open(item) { [weak self] progress in Task { @MainActor in self?.opened(progress) } }
            guard !Task.isCancelled else { return source.close() }
            self.source = source
            history = EditHistory(source.recipe)
            start = source.recipe
            if isVideo { try await openFilm(source) } else { try await openPicture() }
            phase = .ready
            render()
            if !isVideo { horizon = await small?.horizon() }
        } catch is CancellationError {
        } catch {
            phase = .failed(ErrorText.text(error is EditRender.Failure ? AssetExport.Failure.unreadable : error))
        }
    }

    private func opened(_ progress: Double) { if case .opening = phase { phase = .opening(progress) } }

    private func openPicture() async throws {
        guard let source else { return }
        let small = try await EditSmall(source, at: recipe.film.keyTime)
        self.small = small
        size = small.fullSize
    }

    private func openFilm(_ source: EditSource) async throws {
        let asset = AVURLAsset(url: source.url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditRender.Failure.unreadable }
        size = try await EditVideo.upright(track)
        duration = try await asset.load(.duration).seconds
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    }

    func close() {
        rendering?.cancel()
        player?.pause()
        source?.close()
        pen.keep()
    }

    // MARK: Drawing

    func choose(_ kind: EditPen.Kind) {
        if kind != pen.kind { penBefore = pen.kind }
        pen.kind = kind
        isPicking = false
        if kind != .words { selection = nil }
    }

    func choosePenBefore() { choose(penBefore) }
    func switchEraser() { choose(pen.kind == .eraser ? (penBefore == .eraser ? .pen : penBefore) : .eraser) }

    /// The words that are being changed get it as well.
    func use(_ color: EditColor, isFinal: Bool = true) {
        pen.color = color
        guard tool == .draw, let index = recipe.markup.texts.firstIndex(where: { $0.id == selection }) else { return }
        change(isFinal: isFinal) { $0.markup.texts[index].paint(color) }
    }

    /// The color of the photo at a point that goes from 0 to 1.
    func color(at point: CGPoint) -> EditColor? { picture?.cgImage.flatMap { EditColor(of: $0, at: point) } }

    // MARK: Changes

    /// `isFinal` is off while a finger moves.
    func change(isFinal: Bool = true, _ edit: (inout EditRecipe) -> Void) {
        var new = recipe
        edit(&new)
        let hasOtherMoment = new.film.keyTime != recipe.film.keyTime
        history.change(to: new, isFinal: isFinal)
        if hasOtherMoment { reloadMoment() } else { render(isMoving: !isFinal) }
    }

    func undo() { step { $0.undo() } }
    func redo() { step { $0.redo() } }

    private func step(_ move: (inout EditHistory) -> Void) {
        let moment = recipe.film.keyTime
        move(&history)
        if recipe.film.keyTime != moment { reloadMoment() } else { render() }
    }

    func resetAll() { change { $0 = EditRecipe() } }

    /// The strength of the automatic is taken over, what it does is found again for this picture.
    func useLook(_ look: EditLook) {
        Task {
            var look = look
            if look.auto != nil {
                guard let values = await findAutomatic() else { return }
                look.auto?.values = values
            }
            change { $0.look = look }
        }
    }

    func setAutomatic(_ strength: Double, isFinal: Bool = true) {
        if let automatic { return change(isFinal: isFinal) { $0.look.auto = strength > 0 ? .init(strength: strength, values: automatic) : nil } }
        Task { if await findAutomatic() != nil { setAutomatic(strength) } }
    }

    private func findAutomatic() async -> [EditControl: Double]? {
        if let automatic { return automatic }
        guard let source else { return nil }
        do {
            automatic = if isVideo { try await EditVideo.automatic(for: source.url) } else { await small?.automatic() ?? [:] }
        } catch { errorMessage = ErrorText.text(AssetExport.Failure.unreadable) }
        return automatic
    }

    func setAngle(_ angle: Double, isFinal: Bool) {
        let area = EditMarkup.area(recipe.frame, of: size)
        change(isFinal: isFinal) {
            $0.markup.straighten(by: angle - $0.frame.angle, area)
            $0.frame.angle = angle
        }
    }

    func turn() {
        change {
            $0.markup.turn(EditMarkup.area($0.frame, of: size))
            // To the left, like everywhere on the phone.
            for step in 0..<3 {
                if step > 0 { $0.markup.turn(EditMarkup.area($0.frame, of: size)) }
                $0.frame.turn()
            }
        }
    }

    func flip() {
        change {
            $0.markup.flip(EditMarkup.area($0.frame, of: size))
            $0.frame.flip()
        }
    }

    /// Covers every face that is found. Returns how many.
    func coverFaces() async -> Int {
        let faces = await small?.faces() ?? []
        let new = faces.filter { face in !recipe.covers.contains { CGRect(around: $0.corners).contains(CGPoint(x: face.midX, y: face.midY)) } }
        if !new.isEmpty { change { $0.covers += new.map { EditCover(corners: $0.corners) } } }
        return new.count
    }

    // MARK: Preview

    private struct Wish: Equatable {
        let recipe: EditRecipe
        let parts: EditRender.Parts
        let isSmall: Bool
    }

    private func render(isMoving: Bool = false) {
        guard phase == .ready || picture == nil, source != nil else { return }
        if isVideo { return renderFilm() }
        guard small != nil else { return }
        var shown = recipe
        if showsBefore {
            shown = EditRecipe()
            shown.frame = recipe.frame
        }
        // While drawing, lines and words lie on top of the picture.
        let isMarked = tool != .draw || showsBefore
        if !isMarked { shown.markup = EditMarkup() }
        let next = Wish(recipe: shown, parts: EditRender.Parts(isCut: tool != .crop, hasLines: isMarked, hasWords: isMarked), isSmall: isMoving)
        // A new line does not change the picture below.
        if wish == nil, let shownWish, shownWish.recipe == next.recipe, shownWish.parts == next.parts, isMoving || !shownWish.isSmall { return }
        wish = next
        guard rendering == nil else { return }
        rendering = Task {
            while let next = wish, !Task.isCancelled {
                (wish, shownWish) = (nil, next)
                if let image = await small?.render(next.recipe, next.parts, isSmall: next.isSmall) { picture = UIImage(cgImage: image) }
            }
            rendering = nil
        }
    }

    /// Another moment of the film of a Live Photo takes the place of the photo.
    private func reloadMoment() {
        guard let source, loading == nil else { return }
        loading = Task {
            var shown: Double??
            while shown != .some(recipe.film.keyTime), !Task.isCancelled {
                let moment = recipe.film.keyTime
                guard let new = try? await EditSmall(source, at: moment) else { break }
                shown = .some(moment)
                (small, size, automatic, shownWish) = (new, new.fullSize, nil, nil)
                render()
            }
            loading = nil
        }
    }

    private func renderFilm() {
        guard let source, let player else { return }
        var shown = recipe
        if showsBefore { shown.look = EditLook() }
        player.isMuted = recipe.film.isMuted
        let isCut = tool != .crop
        rendering?.cancel()
        rendering = Task {
            guard let new = try? await EditVideo.composition(shown, for: AVURLAsset(url: source.url), isCut: isCut), !Task.isCancelled else { return }
            player.currentItem?.videoComposition = new
        }
    }

    // MARK: Saving

    func save(then done: @escaping (EditSave.Outcome) -> Void) {
        guard let source, !isSaving else { return }
        player?.pause()
        (isSaving, saving) = (true, nil)
        let onProgress: EditSave.Progress = { [weak self] progress in Task { @MainActor in self?.saving = progress } }
        savingTask = Task {
            defer { isSaving = false }
            do {
                let outcome: EditSave.Outcome
                if case .device(let asset) = source.item, recipe.isEmpty, asset.hasAdjustments, !source.isForeign {
                    outcome = try await EditSave.revert(asset)
                } else {
                    outcome = try await EditSave.save(recipe, source, onProgress: onProgress)
                }
                done(outcome)
            } catch is CancellationError {
            } catch {
                errorMessage = ErrorText.text(error)
            }
        }
    }

    func cancelSaving() { savingTask?.cancel() }

    func revert(then done: @escaping (EditSave.Outcome) -> Void) {
        guard !isSaving else { return }
        (isSaving, saving) = (true, nil)
        savingTask = Task {
            defer { isSaving = false }
            do {
                switch item {
                case .device(let asset): done(try await EditSave.revert(asset))
                case .backup(let photo):
                    guard let original = await EditSave.original(of: photo) else { return }
                    done(try await EditSave.revert(photo, to: original))
                }
            } catch is CancellationError {
            } catch { errorMessage = ErrorText.text(error) }
        }
    }

    func savePicture(at seconds: Double) async -> Bool {
        guard let source else { return false }
        do {
            try await EditVideo.savePicture(of: source.url, at: seconds, recipe, item: source.item)
            return true
        } catch {
            errorMessage = ErrorText.text(EditSave.failure(error))
            return false
        }
    }
}
