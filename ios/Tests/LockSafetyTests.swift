import Foundation
import PencilKit
import Synchronization
import Testing
@testable import PhotosApp

/// What must hold so that nothing from a locked album gets out by itself.
struct LockSafetyTests {
    // MARK: Sharing by itself

    @Test func neverSharesLockedPhotosByItself() {
        let saved = ["open": "1", "locked": "2", "sameFile": "3"]
        let sorted = AutoSharing.sort(["open", "locked", "sameFile", "notSaved", "lockedNotSaved"], saved: saved, locked: ["locked", "backup:3", "lockedNotSaved"])
        #expect(sorted.open == ["open": "1"])
        #expect(sorted.locked == ["locked", "sameFile", "lockedNotSaved"])
        #expect(AutoSharing.sort(["open"], saved: saved, locked: []).open == ["open": "1"])
    }

    @Test @MainActor func aPhotoThatWasLockedDoesNotComeLater() throws {
        let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let rule = AutoSharing.Rule(album: "a", choice: .folders(["f"]), handled: ["before"])
        try JSONEncoder().encode([rule]).write(to: file)
        try AutoSharing(file: file).leaveOut(["here", "backup:1"])
        // Also after a restart.
        #expect(AutoSharing(file: file).rule(for: "a")?.handled == ["before", "here"])
    }

    // MARK: Before the first unlock

    @Test @MainActor func knowsNothingUntilTheFileCanBeRead() async {
        var file = LockFile(isOn: true, isUnreadable: true)
        let locks = LockedAlbums { file }
        #expect(!locks.isReadable && locks.entries.isEmpty)
        #expect(await locks.refresh(nil) == false)

        file = LockFile(albums: ["gone": .init(title: "Privat", isBackup: true, photos: ["backup:1", "here"])])
        #expect(locks.isReadable && locks.isLocked("gone"))
        #expect(locks.photos == ["backup:1", "here"])
        // Out of reach is not empty.
        #expect(await locks.refresh(nil))
        #expect(locks.photos == ["backup:1", "here"])
        await locks.ready()
    }

    @Test @MainActor func withoutAnyLockNothingWaits() async {
        let locks = LockedAlbums { LockFile() }
        await locks.ready()
        #expect(locks.isReadable && locks.photos.isEmpty)
    }

    // MARK: The file

    private final class Key: Sendable {
        let value: Mutex<Data?>
        init(_ value: Data? = nil) { self.value = Mutex(value) }
        var source: LockFile.KeySource { .init(read: { self.value.withLock { $0 } }, save: { new in self.value.withLock { $0 = new } }) }
    }

    private struct Closed: Error {}

    private static let file = LockFile(isOn: false, minutes: 5, albums: ["a": .init(title: "Geheimer Titel", isBackup: true, photos: ["backup:12345"])])

    private func inFolder(_ work: (URL) throws -> Void) throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try work(folder.appending(path: "Lock.json"))
    }

    @Test func theFileTellsNothing() throws {
        try inFolder { place in
            let key = Key()
            try Self.file.save(to: place, key: key.source)
            let data = try Data(contentsOf: place)
            #expect(data.range(of: Data("Geheimer".utf8)) == nil && data.range(of: Data("12345".utf8)) == nil)
            #expect(LockFile.load(from: place, key: key.source) == Self.file)
        }
    }

    @Test func anOldFileIsTakenOverAndEncrypted() throws {
        try inFolder { place in
            try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Self.file).write(to: place)
            // Without a keychain it stays as it was, and is still understood.
            let closed = LockFile.KeySource(read: { throw Closed() }, save: { _ in throw Closed() })
            #expect(LockFile.load(from: place, key: closed) == Self.file)
            let key = Key()
            #expect(LockFile.load(from: place, key: key.source) == Self.file)
            #expect(try Data(contentsOf: place).range(of: Data("Geheimer".utf8)) == nil)
            #expect(LockFile.load(from: place, key: key.source) == Self.file)
        }
    }

    @Test func locksDoNotVanishWithoutTheirKey() throws {
        try inFolder { place in
            // Nothing was ever locked.
            #expect(LockFile.load(from: place, key: Key().source) == LockFile())
            try Self.file.save(to: place, key: Key().source)

            let waiting = LockFile.load(from: place, key: .init(read: { throw Closed() }, save: { _ in }))
            #expect(waiting.isOn && waiting.isUnreadable && !waiting.isLost)
            for other in [Key(), Key(Data(repeating: 7, count: 32))] {
                let lost = LockFile.load(from: place, key: other.source)
                #expect(lost.isOn && lost.isUnreadable && lost.isLost)
            }
            var data = try Data(contentsOf: place)
            data[data.count - 1] ^= 1
            try data.write(to: place)
            #expect(LockFile.load(from: place, key: Key().source).isLost)
        }
    }

    // MARK: Edits from outside

    private func decode(_ recipe: EditRecipe) throws -> EditRecipe? {
        EditRecipe.decode(identifier: EditRecipe.identifier, version: EditRecipe.version, data: try recipe.encoded())
    }

    private func decode(replacing old: String, with new: String, in recipe: EditRecipe = EditRecipe()) throws -> EditRecipe? {
        let text = String(decoding: try recipe.encoded(), as: UTF8.self)
        try #require(text.contains(old))
        return EditRecipe.decode(identifier: EditRecipe.identifier, version: EditRecipe.version, data: Data(text.replacing(old, with: new).utf8))
    }

    @Test(arguments: [-1, 4, 2_000_000_000]) func refusesOtherQuarterTurns(_ turns: Int) throws {
        #expect(try decode(replacing: #""turns":0"#, with: #""turns":\#(turns)"#) == nil)
    }

    @Test func acceptsWhatTheEditorMakes() throws {
        var recipe = EditRecipe()
        for _ in 0..<4 {
            recipe.frame.turn()
            recipe.frame.flip()
            #expect(try decode(recipe) == recipe)
        }
        for control in EditControl.allCases { recipe.look[control] = control.range.lowerBound }
        recipe.look.auto = .init(strength: 1, values: [.exposure: -0.5])
        (recipe.frame.angle, recipe.frame.vertical, recipe.frame.horizontal) = (-45, 1, -1)
        recipe.covers = [EditCover(corners: CGRect(x: -0.2, y: 0.9, width: 0.4, height: 0.4).corners)]
        recipe.markup.texts = [.init(text: String(repeating: "ä", count: 200), center: CGPoint(x: 1000, y: 0), size: 200, angle: 3600)]
        (recipe.film.start, recipe.film.end, recipe.film.keyTime) = (0.5, 7200, 0)
        #expect(try decode(recipe) == recipe)
    }

    @Test func refusesWhatIsOutOfReach() throws {
        func isRefused(_ change: (inout EditRecipe) -> Void) throws -> Bool {
            var recipe = EditRecipe()
            change(&recipe)
            return try decode(recipe) == nil
        }
        let cover = EditCover(corners: EditFrame.whole.corners)
        let words = EditMarkup.Words(text: "a", center: .zero)
        #expect(try isRefused { $0.frame.angle = 46 })
        #expect(try isRefused { $0.frame.crop = CGRect(x: 0.5, y: 0, width: 0.6, height: 1) })
        #expect(try isRefused { $0.frame.crop = CGRect(x: 1, y: 0, width: -1, height: 1) })
        #expect(try isRefused { $0.look.auto = .init(strength: 1e9, values: [:]) })
        #expect(try isRefused { $0.covers = Array(repeating: cover, count: 501) })
        #expect(try isRefused { $0.covers = [EditCover(corners: [.zero, .zero, .zero, CGPoint(x: 1e12, y: 0)])] })
        #expect(try isRefused { $0.markup.texts = Array(repeating: words, count: 501) })
        #expect(try isRefused { $0.markup.texts = [.init(text: "a", center: .zero, size: 1e6)] })
        #expect(try isRefused { $0.markup.texts = [.init(text: String(repeating: "a", count: 10_001), center: .zero)] })
        #expect(try isRefused { $0.film.start = -1 })
        #expect(try isRefused { $0.film.end = 1e9 })
        #expect(try isRefused { ($0.film.start, $0.film.end) = (5, 4) })
    }

    @Test func limitsTheLinesOfADrawing() throws {
        func drawing(_ strokes: Int) -> Data {
            let point = PKStrokePoint(location: CGPoint(x: 5, y: 5), timeOffset: 0, size: CGSize(width: 4, height: 4), opacity: 1, force: 1, azimuth: 0, altitude: 1)
            let stroke = PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: [point], creationDate: Date(timeIntervalSince1970: 0)))
            return PKDrawing(strokes: Array(repeating: stroke, count: strokes)).dataRepresentation()
        }
        var recipe = EditRecipe()
        recipe.markup.drawing = drawing(3)
        #expect(try decode(recipe) == recipe)
        recipe.markup.drawing = drawing(10_001)
        #expect(try decode(recipe) == nil)
    }
}
