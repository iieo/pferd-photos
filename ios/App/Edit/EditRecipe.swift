import CoreGraphics
import Foundation
import PencilKit

/// Everything that was changed in a photo or video. The original is never touched, this is applied to it again and again.
nonisolated struct EditRecipe: Codable, Equatable, Sendable {
    /// Never changes, also not in a white-label build. Otherwise older edits could not be opened again.
    static let identifier = "photos.edit.recipe"
    static let version = "1"

    var look = EditLook()
    var frame = EditFrame()
    var covers: [EditCover] = []
    var markup = EditMarkup()
    var film = EditFilm()

    var isEmpty: Bool { self == EditRecipe() }

    /// The same recipe always gives the same bytes, the backup compares them.
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }

    /// `nil` for the edits of other apps and of newer versions of this one.
    static func decode(identifier: String, version: String, data: Data) -> EditRecipe? {
        guard canRead(identifier: identifier, version: version) else { return nil }
        guard let recipe = try? JSONDecoder().decode(EditRecipe.self, from: data), recipe.isSound else { return nil }
        return recipe
    }

    private struct Kept: Codable {
        let format: String
        let version: String
        let recipe: EditRecipe
    }

    /// For the backup, where only this account can read it.
    func kept() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(Kept(format: Self.identifier, version: Self.version, recipe: self)), as: UTF8.self)
    }

    static func read(kept text: String) -> EditRecipe? {
        guard let kept = try? JSONDecoder().decode(Kept.self, from: Data(text.utf8)), canRead(identifier: kept.format, version: kept.version), kept.recipe.isSound else { return nil }
        return kept.recipe
    }

    static func canRead(identifier: String, version: String) -> Bool { identifier == Self.identifier && version == Self.version }

    /// The data comes from the library, where other apps can write as well. The limits are far beyond what the editor makes.
    private var isSound: Bool { look.isSound && frame.isSound && covers.count <= 500 && covers.allSatisfy(\.isSound) && markup.isSound && film.isSound }
}

// Not a number is in no range, so comparing is enough.

nonisolated private extension EditLook {
    var isSound: Bool {
        values.allSatisfy { $0.key.range.contains($0.value) } && auto.map { (0...1).contains($0.strength) && $0.values.values.allSatisfy { (-2...2).contains($0) } } ?? true
    }
}

nonisolated private extension EditFrame {
    var isSound: Bool {
        let slack = 0.001
        return (0...3).contains(turns) && (-45...45).contains(angle) && (-1...1).contains(vertical) && (-1...1).contains(horizontal)
            && crop.origin.x >= -slack && crop.origin.y >= -slack && crop.size.width >= slack && crop.size.height >= slack
            && crop.origin.x + crop.size.width <= 1 + slack && crop.origin.y + crop.size.height <= 1 + slack
    }
}

nonisolated private extension EditCover {
    /// A corner can lie outside of the original after straightening.
    var isSound: Bool { corners.count == 4 && corners.allSatisfy { (-50...50).contains($0.x) && (-50...50).contains($0.y) } }
}

nonisolated private extension EditMarkup {
    var isSound: Bool {
        texts.count <= 500 && texts.allSatisfy { words in
            words.text.utf8.count <= 10_000 && (-10_000...10_000).contains(words.center.x) && (-10_000...10_000).contains(words.center.y)
                && (0.1...2000).contains(words.size) && (-1_000_000...1_000_000).contains(words.angle) && words.color?.isSound ?? true
        } && hasSoundDrawing
    }

    private var hasSoundDrawing: Bool {
        guard let drawing else { return true }
        guard drawing.count <= 32 << 20 else { return false }
        // What cannot be opened is not drawn.
        guard let strokes = (try? PKDrawing(data: drawing))?.strokes else { return true }
        guard strokes.count <= 10_000 else { return false }
        var points = 0
        for stroke in strokes {
            points += stroke.path.count
            let area = stroke.renderBounds
            guard points <= 1_000_000, area.isNull || [area.origin.x, area.origin.y, area.size.width, area.size.height].allSatisfy(\.isFinite) else { return false }
        }
        return true
    }
}

nonisolated private extension EditFilm {
    var isSound: Bool { [start, end, keyTime].allSatisfy { $0.map { (0...1_000_000).contains($0) } ?? true } && (start ?? 0) <= (end ?? .infinity) }
}

/// What only films and Live Photos have.
nonisolated struct EditFilm: Codable, Equatable, Sendable {
    /// Seconds from the beginning of the original.
    var start: Double?
    var end: Double?
    var isMuted = false
    /// A Live Photo without its film.
    var isStill = false
    /// The moment of the film of a Live Photo that is shown instead of its photo.
    var keyTime: Double?
}

/// Steps back and forth. A movement of a slider is one step, no matter how many values it went through.
nonisolated struct EditHistory: Sendable {
    private(set) var now: EditRecipe
    private(set) var past: [EditRecipe] = []
    private(set) var future: [EditRecipe] = []
    private var beforeGesture: EditRecipe?
    private static let limit = 100

    init(_ start: EditRecipe) { now = start }

    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }

    mutating func change(to new: EditRecipe, isFinal: Bool) {
        let before = beforeGesture ?? now
        now = new
        beforeGesture = isFinal ? nil : before
        guard isFinal, new != before else { return }
        past.append(before)
        if past.count > Self.limit { past.removeFirst() }
        future = []
    }

    mutating func undo() {
        finish()
        guard let last = past.popLast() else { return }
        future.append(now)
        now = last
    }

    mutating func redo() {
        finish()
        guard let next = future.popLast() else { return }
        past.append(now)
        now = next
    }

    private mutating func finish() { if beforeGesture != nil { change(to: now, isFinal: true) } }
}
