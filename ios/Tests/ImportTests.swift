import Foundation
import Photos
import Testing
@testable import PhotosApp

struct ZipTests {
    private typealias Part = ImportSamples.ZipPart

    private func open(_ data: Data) throws -> ZipFile {
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).zip")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try ZipFile(url)
    }

    private let long = Data((0..<900_000).map { UInt8(truncatingIfNeeded: $0 / 7 &* 31) })

    @Test func readsStoredPackedAndLarge() throws {
        let zip = try open(ImportSamples.zip([
            Part(path: "a/", data: Data(), isPacked: false), Part(path: "a/plain.bin", data: long, isPacked: false),
            Part(path: "a/päck.bin", data: long), Part(path: "large.bin", data: long, isLarge: true), Part(path: "empty", data: Data(), isPacked: false),
        ]))
        #expect(zip.entries.map(\.path) == ["a/plain.bin", "a/päck.bin", "large.bin", "empty"])
        for entry in zip.entries { #expect(try zip.data(of: entry, maximum: 1 << 20) == (entry.size == 0 ? Data() : long), "\(entry)") }
        let url = URL.temporaryDirectory.appending(path: "\(UUID())")
        defer { try? FileManager.default.removeItem(at: url) }
        try zip.extract(zip.entries[1], to: url)
        #expect(try Data(contentsOf: url) == long)
        #expect(throws: ZipFile.Failure.tooLarge) { try zip.data(of: zip.entries[0], maximum: 1000) }
    }

    @Test func refusesPathsThatLeaveTheArchive() throws {
        let data = Data("x".utf8)
        let zip = try open(ImportSamples.zip([
            Part(path: "../../evil.jpg", data: data), Part(path: "/etc/evil.jpg", data: data), Part(path: "a\\..\\evil.jpg", data: data),
            Part(path: "a/./b.jpg", data: data), Part(path: "link.jpg", data: data, mode: 0o120777), Part(path: "fine..name.jpg", data: data),
        ]))
        #expect(zip.entries.map(\.path) == ["fine..name.jpg"])
        #expect(zip.refused == 5)
    }

    @Test func refusesLies() throws {
        // More comes out than was said, less comes out, wrong checksum.
        for part in [Part(path: "a", data: long, size: 1000), Part(path: "a", data: long, size: 900_001), Part(path: "a", data: long, crc: 1)] {
            let zip = try open(ImportSamples.zip([part]))
            #expect(throws: ZipFile.Failure.self) { try zip.data(of: zip.entries[0], maximum: 1 << 20) }
        }
        // A few bytes that claim to be gigabytes.
        #expect(throws: ZipFile.Failure.damaged) { try open(ImportSamples.zip([Part(path: "a", data: Data("x".utf8), size: 4_000_000_000)])) }
        // Two names for the same bytes.
        #expect(throws: ZipFile.Failure.damaged) { try open(ImportSamples.zip([Part(path: "a", data: long), Part(path: "b", data: long, sharesOffset: true)])) }
        #expect(throws: ZipFile.Failure.damaged) { try open(ImportSamples.zip([Part(path: "a", data: long)], count: 60_000)) }
        #expect(throws: ZipFile.Failure.notZip) { try open(Data("not a zip, only text that is long enough".utf8)) }
        #expect(throws: ZipFile.Failure.notZip) { try open(Data()) }
    }

    /// Their numbers cannot be checked, so they are not used, and the rest of the archive stays readable.
    @Test func keepsTheRestWhenSomethingIsPackedDifferently() async throws {
        let huge = UInt64(Int64.max)
        let picture = ImportSamples.jpeg(9)
        let data = ImportSamples.zip([
            Part(path: "a/one.jpg", data: long, isPacked: false, largeSize: huge, method: 99, isLarge: true),
            Part(path: "a/two.jpg", data: long, isPacked: false, largeSize: .max, method: 14, isLarge: true),
            Part(path: "a/secret.mov", data: long, flags: 1), Part(path: "a/page.html", data: long, method: 12), Part(path: "a/good.jpg", data: picture),
        ])
        let zip = try open(data)
        #expect(zip.entries.map(\.path) == ["a/good.jpg"])
        #expect(zip.unreadable == ["a/one.jpg", "a/two.jpg", "a/secret.mov", "a/page.html"])
        for method: UInt16 in [0, 8] {
            #expect(throws: ZipFile.Failure.damaged) { try open(ImportSamples.zip([Part(path: "a", data: long, isPacked: method == 8, largeSize: huge, isLarge: true)])) }
        }

        let url = URL.temporaryDirectory.appending(path: "\(UUID()).zip")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let scan = try await ImportScan.make([url]) { _ in }
        #expect(scan.items.map(\.name) == ["good.jpg"] && scan.bytes == UInt64(picture.count))
        #expect(scan.unreadable == ["one.jpg", "two.jpg", "secret.mov"])
        #expect(BackupFiles.sum([huge, huge, 2]) == .max && BackupFiles.sum([huge, huge]) == .max - 1)
        #expect(!BackupFiles.hasRoom(for: .max) && !BackupFiles.hasRoom(for: huge) && BackupFiles.hasRoom(for: 1))
    }

    /// Whatever is broken, it ends with an error and not with a crash.
    @Test func survivesDamage() throws {
        let good = ImportSamples.zip([Part(path: "a.jpg", data: long.prefix(3000)), Part(path: "b.jpg", data: long.prefix(500), isPacked: false, isLarge: true)])
        var random = SystemRandomNumberGenerator()
        for round in 0..<3000 {
            var data = good
            if round.isMultiple(of: 3) { data = data.prefix(Int.random(in: 0..<data.count, using: &random)) }
            for _ in 0..<Int.random(in: 1...6, using: &random) where !data.isEmpty {
                data[Int.random(in: round.isMultiple(of: 2) ? max(0, data.count - 250)..<data.count : 0..<data.count, using: &random)] = UInt8.random(in: 0...255, using: &random)
            }
            guard let zip = try? open(data) else { continue }
            for entry in zip.entries { _ = try? zip.data(of: entry, maximum: 1 << 20) }
        }
    }
}

struct ImportMatchingTests {
    private func match(_ photo: String, _ notes: String...) -> String? {
        Sidecar.Matcher(notes.enumerated().map { ($0.element, $0.offset) }).index(for: photo).map { notes[$0] }
    }

    @Test func findsTheRightNote() {
        #expect(match("IMG_1.jpg", "IMG_2.jpg.json", "IMG_1.jpg.json") == "IMG_1.jpg.json")
        #expect(match("IMG_1.JPG", "IMG_1.jpg.supplemental-metadata.json") != nil)
        #expect(match("IMG_1.jpg", "IMG_1.jpg.supplemental-me.json") != nil)
        #expect(match("IMG_1.jpg", "IMG_1.jpg.suppl.json") != nil)
        #expect(match("IMG_1(2).jpg", "IMG_1.jpg.json", "IMG_1.jpg(1).json", "IMG_1.jpg(2).json") == "IMG_1.jpg(2).json")
        #expect(match("IMG_1(2).jpg", "IMG_1.jpg.supplemental-metadata.json", "IMG_1.jpg.supplemental-metadata(2).json") == "IMG_1.jpg.supplemental-metadata(2).json")
        #expect(match("IMG_1(2).jpg", "IMG_1(2).jpg.json") != nil)
        #expect(match("IMG_1-bearbeitet.jpg", "IMG_1.jpg.json") != nil)
        #expect(match("IMG_1-edited(1).jpg", "IMG_1.jpg.json", "IMG_1.jpg(1).json") == "IMG_1.jpg(1).json")
        #expect(match("IMG_1.MP4", "IMG_1.HEIC.supplemental-metadata.json") != nil)
        #expect(match("a very long name that google cuts off somewhere.jpg", "a very long name that google cuts off somewher.json") != nil)
        #expect(match("IMG_10.jpg", "IMG_1.jpg.json") == nil)
        #expect(match("IMG_1(1).jpg", "IMG_1.jpg.json") == nil)
        #expect(match("IMG_1.png", "IMG_1.jpg.json") == nil)
    }

    @Test func readsOnlyWhatMakesSense() throws {
        let note = try #require(Sidecar(ImportSamples.note("a.jpg", taken: 1_600_000_000, description: " Am See ", favorite: true, place: (52.5, 13.4))))
        #expect(note.taken == 1_600_000_000 && note.caption == "Am See" && note.isFavorite && note.place == .init(latitude: 52.5, longitude: 13.4))
        #expect(Sidecar(ImportSamples.note("a", place: (0, 0)))?.place == nil)
        #expect(Sidecar(ImportSamples.note("a", place: (400, 0)))?.place == nil)
        #expect(Sidecar(ImportSamples.note("a", taken: Int.max))?.taken == nil)
        #expect(Sidecar(Data("[1]".utf8)) == nil && Sidecar(Data("{".utf8)) == nil)
        #expect(ImportFacts.date("2020:05:01 10:00:00", offset: 120)?.timeIntervalSince1970 == 1_588_320_000)
        #expect(ImportFacts.date("0000:00:00 00:00:00", offset: nil) == nil)
    }

    private func write(_ files: [String: Data]) throws -> URL {
        let root = URL.temporaryDirectory.appending(path: "import-\(UUID())", directoryHint: .isDirectory)
        for (path, data) in files {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        return root
    }

    @Test func understandsTakeoutOverSeveralArchives() async throws {
        let (one, two, three) = (ImportSamples.jpeg(1), ImportSamples.jpeg(2), ImportSamples.jpeg(3))
        let base = "Takeout/Google Fotos/"
        let first = ImportSamples.zip([
            .init(path: base + "Fotos von 2020/IMG_1.jpg", data: one), .init(path: base + "Fotos von 2020/IMG_2.jpg", data: two),
            .init(path: base + "Sommer/IMG_1.jpg", data: one), .init(path: base + "Papierkorb/IMG_3.jpg", data: three),
            .init(path: base + "Fotos von 2020/liste.xyz", data: one), .init(path: "Takeout/archive_browser.html", data: Data("x".utf8)),
        ])
        // The notes are in the other archive.
        let second = ImportSamples.zip([
            .init(path: base + "Fotos von 2020/IMG_1.jpg.supplemental-metadata.json", data: ImportSamples.note("IMG_1.jpg", taken: 1_590_000_000, description: "Erster", favorite: true)),
            .init(path: base + "Fotos von 2020/IMG_2.jpg.json", data: ImportSamples.note("IMG_2.jpg", taken: 1_590_000_100, trashed: true)),
            .init(path: base + "Sommer/Metadaten.json", data: ImportSamples.note("Sommer am See")),
        ])
        let root = try write(["1.zip": first, "2.zip": second, "3.zip": Data("broken".utf8)])
        defer { try? FileManager.default.removeItem(at: root) }
        for sources in [[root], ["1.zip", "2.zip", "3.zip"].map { root.appending(path: $0) }] {
            let scan = try await ImportScan.make(sources) { _ in }
            #expect(scan.items.map(\.name) == ["IMG_1.jpg"])
            #expect(scan.items.first?.albums == ["Sommer am See"] && scan.albums == ["Sommer am See"])
            #expect(scan.items.first?.details.caption == "Erster" && scan.items.first?.details.isFavorite == true && scan.items.first?.details.taken == 1_590_000_000)
            #expect(Set(scan.trashed) == ["IMG_2.jpg", "IMG_3.jpg"])
            #expect(scan.others == ["liste.xyz"] && scan.unreadable == ["3.zip"])
        }
    }

    @Test func understandsEnteAndPlainFolders() async throws {
        let (one, two) = (ImportSamples.jpeg(1), ImportSamples.jpeg(2))
        let root = try write([
            "Urlaub_ 2021/a.jpg": one, "Urlaub_ 2021/metadata/a.jpg.json": ImportSamples.note("a.jpg", taken: 1_620_000_000, description: "Strand"),
            "Urlaub_ 2021/metadata.json": ImportSamples.note("Urlaub: 2021", kind: "album"),
            "Favorites/a.jpg": one, "Favorites/metadata/a.jpg.json": ImportSamples.note("a.jpg", taken: 1_620_000_000), "Favorites/metadata.json": ImportSamples.note("Favorites", kind: "favorites"),
            "Alt/b.jpg": two, "Alt/.meta/b.jpg.json": ImportSamples.note("b.jpg", taken: 1_620_000_500),
            "Trash/Alt/c.jpg": ImportSamples.jpeg(3), "export.json": Data("{}".utf8),
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let scan = try await ImportScan.make([root]) { _ in }
        let items = Dictionary(uniqueKeysWithValues: scan.items.map { ($0.name, $0) })
        #expect(items.keys.sorted() == ["a.jpg", "b.jpg"] && scan.trashed == ["c.jpg"])
        #expect(items["a.jpg"]?.albums == ["Urlaub: 2021"] && items["a.jpg"]?.details.isFavorite == true && items["a.jpg"]?.details.caption == "Strand")
        #expect(items["b.jpg"]?.albums == ["Alt"] && items["b.jpg"]?.details.taken == 1_620_000_500)

        let plain = try write(["Bilder/x.jpg": one, "Bilder/tief/y.jpg": two])
        defer { try? FileManager.default.removeItem(at: plain) }
        let other = try await ImportScan.make([plain]) { _ in }
        #expect(other.items.count == 2 && other.albums.isEmpty)
        await #expect(throws: ImportScan.Failure.nothingFound) { try await ImportScan.make([write(["a.txt": Data("x".utf8)])]) { _ in } }
    }

    @Test func logSurvivesACutLine() throws {
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        var log = ImportLog(url)
        try log.add(ImportEntry(id: "1", name: "a", outcome: .added))
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"id\":\"2\",\"na".utf8))
        try handle.close()
        log = ImportLog(url)
        try log.add(ImportEntry(id: "3", name: "c", outcome: .unreadable))
        #expect(Set(ImportLog(url).entries.keys) == ["1", "3"])
    }
}

extension SharedStateTests {
/// Writes into the library of the simulator and removes nothing, iOS would ask for that.
@Suite(.serialized, .enabled(if: PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized))
struct ImportLibraryTests {
    @Test(.timeLimit(.minutes(2))) func bringsDateAlbumHeartAndLivePhotoOnlyOnce() async throws {
        let run = ImportRun.shared
        run.finish()
        let (pair, title) = (UUID().uuidString, "Import \(Int.random(in: 1000...9999))")
        let root = URL.temporaryDirectory.appending(path: "import-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = "Takeout/Google Photos/\(title)/"
        let broken = Data("this is no picture".utf8)
        let picture = ImportSamples.jpeg(1)
        try ImportSamples.zip([
            .init(path: base + "metadata.json", data: ImportSamples.note(title)),
            .init(path: base + "one.jpg", data: picture), .init(path: base + "one.jpg.json", data: ImportSamples.note("one.jpg", taken: 1_500_000_000, description: "Text", favorite: true, place: (48.1, 11.6))),
            .init(path: base + "live.jpg", data: ImportSamples.jpeg(2, pair: pair)), .init(path: base + "live.jpg.json", data: ImportSamples.note("live.jpg", taken: 1_500_000_100)),
            .init(path: base + "live.MOV", data: try await ImportSamples.video(pair: pair), isPacked: false),
            .init(path: base + "own.jpg", data: ImportSamples.jpeg(3, exif: "2019:05:01 10:00:00")), .init(path: base + "own.mov", data: try await ImportSamples.video(pair: nil)),
            .init(path: base + "broken.jpg", data: broken), .init(path: base + "damaged.jpg", data: ImportSamples.jpeg(4), crc: 7),
        ]).write(to: root.appending(path: "takeout.zip"))
        let before = PhotoSource.all.fetch().count

        func waitUntil(_ phase: ImportRun.Phase) async throws {
            for _ in 0..<600 where run.phase != phase { try await Task.sleep(for: .milliseconds(100)) }
            try #require(run.phase == phase)
        }
        func go() async throws {
            run.choose([root])
            try await waitUntil(.ready)
            run.begin(.library)
            try await waitUntil(.finished)
        }
        try await go()
        let entries = try #require(run.log?.entries.values)
        func outcome(_ name: String) -> ImportEntry.Outcome? { entries.first { $0.name == name }?.outcome }
        #expect(outcome("one.jpg") == .added && outcome("live.jpg") == .added && outcome("live.MOV") == .joined && outcome("own.jpg") == .added && outcome("own.mov") == .added)
        #expect(outcome("broken.jpg") == .unsupported && outcome("damaged.jpg") == .unreadable)
        #expect(entries.first { $0.name == "one.jpg" }?.hasLostCaption == true)
        #expect(PhotoSource.all.fetch().count == before + 4)

        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "localizedTitle == %@", title)
        let album = try #require(PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: options).firstObject)
        let assets = PHAsset.fetchAssets(in: album, options: nil).allObjects
        let one = try #require(assets.first { $0.creationDate?.timeIntervalSince1970 == 1_500_000_000 })
        #expect(assets.count == 4 && one.isFavorite && abs((one.location?.coordinate.latitude ?? 0) - 48.1) < 0.01)
        #expect(PHAssetResource.assetResources(for: one).first?.originalFilename == "one.jpg")
        #expect(await Duplicates.checksum(of: one, .photo) == StreamHasher.sum(of: picture))
        #expect(assets.first { $0.creationDate?.timeIntervalSince1970 == 1_500_000_100 }?.mediaSubtypes.contains(.photoLive) == true)
        #expect(assets.contains { $0.creationDate?.timeIntervalSince1970 == 1_556_697_600 })
        run.finish()
        #expect(run.phase == .idle && ImportJob.load() == nil)

        // The same export again adds nothing.
        try await go()
        #expect(run.log?.entries.values.count { $0.outcome == .existing } == 4)
        #expect(PhotoSource.all.fetch().count == before + 4)
        run.finish()
    }

    /// The still picture of a Live Photo is already there, its film is not.
    @Test(.timeLimit(.minutes(2))) func bringsTheFilmThatIsMissing() async throws {
        let run = ImportRun.shared
        run.finish()
        let (pair, root) = (UUID().uuidString, URL.temporaryDirectory.appending(path: "import-\(UUID())", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let still = root.appending(path: "film.jpg")
        try ImportSamples.jpeg(5, exif: "2018:03:04 10:00:00", pair: pair).write(to: still)
        func go() async throws -> [String: ImportEntry.Outcome] {
            run.choose([root])
            for _ in 0..<600 where run.phase != .ready { try await Task.sleep(for: .milliseconds(100)) }
            run.begin(.library)
            for _ in 0..<600 where run.phase != .finished { try await Task.sleep(for: .milliseconds(100)) }
            defer { run.finish() }
            return Dictionary(uniqueKeysWithValues: try #require(run.log).entries.values.map { ($0.name, $0.outcome) })
        }
        #expect(try await go() == ["film.jpg": .added])
        let before = PhotoSource.all.fetch().count
        try await ImportSamples.video(pair: pair).write(to: root.appending(path: "film.mov"))
        #expect(try await go() == ["film.jpg": .existing, "film.mov": .added])
        #expect(PhotoSource.all.fetch().count == before + 1)
        #expect(try await go() == ["film.jpg": .existing, "film.mov": .existing])
        #expect(PhotoSource.all.fetch().count == before + 1)
    }
}
}
