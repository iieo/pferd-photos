import CryptoKit
import Foundation
import Photos
import Testing
import UIKit
@testable import PhotosApp

@Suite struct SearchTests {
    private func book(_ notes: [PhotoNote]) async -> NoteBook {
        let book = NoteBook()
        await book.add(notes)
        return book
    }

    private func find(_ words: [String], in book: NoteBook) async -> Set<String> {
        Set(await book.hits(words.map(SearchWords.patterns), meaning: "").filter { $0.kind == .all }.map(\.id))
    }

    @Test func findsMotifsInBothLanguages() async {
        let book = await book([
            PhotoNote(id: "dog", motifs: ["animal", "dog", "husky"]), PhotoNote(id: "cake", motifs: ["cake"]), PhotoNote(id: "kitchen", motifs: ["kitchen_room"]),
            PhotoNote(id: "house", motifs: ["house_single"]), PhotoNote(id: "sky", motifs: ["blue_sky"]),
        ])
        for word in ["hund", "hunde", "dog", "dogs", "husky", "tier"] { #expect(await find([word], in: book) == ["dog"], "\(word)") }
        #expect(await find(["kuchen"], in: book) == ["cake"])
        #expect(await find(["kuche"], in: book) == ["kitchen"])
        #expect(await find(["hauser"], in: book) == ["house"])
        #expect(await find(["blauer", "himmel"], in: book) == ["sky"])
        #expect(await find(["hund", "himmel"], in: book).isEmpty)
        #expect(await find(["dampflok"], in: book).isEmpty)
    }

    @Test func findsTextNamesAndPlaces() async {
        let place = Places.shared.words(latitude: 48.137, longitude: 11.575)
        let book = await book([PhotoNote(id: "note", text: "Rechnung Nr. 4711\nBrötchen", name: "IMG_1234.HEIC", place: place)])
        for word in ["rechnung", "4711", "brotchen", "1234", "munchen", "munich", "bayern", "deutschland", "germany"] { #expect(await find([word], in: book) == ["note"], "\(word)") }
    }

    @Test func placesWorkEverywhere() {
        #expect(Places.shared.words(latitude: -36.85, longitude: 174.76)?.contains("Auckland") == true)
        #expect(Places.shared.words(latitude: 21.31, longitude: -157.86)?.contains("Honolulu") == true)
        #expect(Places.shared.words(latitude: 0, longitude: -30) == nil)
        #expect(Places.shared.words(latitude: 90, longitude: 180) == nil)
    }

    @Test func exactLeavesOutWhatOnlyLooksLikeIt() throws {
        var typed = SearchQuery(kinds: [.videos], terms: [["hund"]], meaning: "hund")
        typed.others = [SearchQuery(meaning: "hund"), SearchQuery(terms: [["mund"]], meaning: "mund")]
        let exact = try #require(typed.exact)
        #expect(exact == SearchQuery(kinds: [.videos], terms: [["hund"]], others: [SearchQuery(terms: [["mund"]])]))
        #expect(SearchQuery(meaning: "hund").exact == nil)
        #expect(SearchQuery(kinds: [.videos]).exact == SearchQuery(kinds: [.videos]))
        #expect(SearchQuery(meaning: "hund", others: [SearchQuery(terms: [["hund"]])]).exact == SearchQuery(terms: [["hund"]]))
    }

    @Test func everyMotifHasAGermanWord() { #expect(SearchWords.german.count == 1303) }

    @Test func notesAreEncryptedAndSurviveACutFile() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "notes.bin"), key = Data(repeating: 7, count: 32)
        var file = NoteFile(url: url, key: key)
        try file.append([PhotoNote(id: "one", text: "Geheimnis"), PhotoNote(id: "two")])
        try file.append([PhotoNote(id: "three", name: "Geheimnis")])
        var removed = PhotoNote(id: "two")
        removed.isRemoved = true
        try file.append([removed])
        let data = try Data(contentsOf: url)
        #expect(data.range(of: Data("Geheimnis".utf8)) == nil)
        #expect(data.range(of: Data("one".utf8)) == nil)
        #expect(Set(file.load().keys) == ["one", "three"])
        var stranger = NoteFile(url: url, key: Data(repeating: 8, count: 32))
        let copy = folder.appending(path: "copy.bin")
        try data.write(to: copy)
        stranger = NoteFile(url: copy, key: Data(repeating: 8, count: 32))
        #expect(stranger.load().isEmpty)
        try data.dropLast(5).write(to: url)
        var cut = NoteFile(url: url, key: key)
        #expect(Set(cut.load().keys) == ["one", "two", "three"])
        try cut.append([PhotoNote(id: "four")])
        #expect(cut.load().count == 4)
    }

    @Test func stacksFollowTheChain() async {
        let book = await book([
            PhotoNote(id: "a", score: 0.1, older: "b"), PhotoNote(id: "b", score: 0.9, older: "c"), PhotoNote(id: "c", score: 0.2), PhotoNote(id: "d", older: "gone"), PhotoNote(id: "e"),
        ])
        var stacks = await book.stacks()
        #expect(stacks.groups == [["a", "b", "c"]])
        #expect(stacks.top(of: ["a", "b", "c"], favorites: []) == "b")
        #expect(stacks.top(of: ["a", "b", "c"], favorites: ["c"]) == "c")
        await book.choose("a", of: ["a", "b", "c"])
        stacks = await book.stacks()
        #expect(stacks.top(of: ["a", "b", "c"], favorites: ["c"]) == "a")
        let best = await book.dissolve(["a", "b", "c"])
        #expect(await book.stacks().groups.isEmpty)
        await book.join(["a", "b", "c"], best: best)
        #expect(await book.stacks() == stacks)
    }

    @Test(.enabled(if: PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized)) func burstsAreWhole() async throws {
        let shots = Bursts.shots()
        guard let first = shots.first(where: \.representsBurst) else { return }
        let all = Bursts.shots(of: first)
        #expect(all.count == 4)
        #expect(Bursts.onlyWhole(all).count == 4)
        #expect(Bursts.onlyWhole(Array(all.dropLast())).isEmpty)
        #expect(PhotoSource.items(ids: all.map(\.localIdentifier)).fetch().count == 4)
        let ledger = BackupLedger(url: URL.temporaryDirectory.appending(path: UUID().uuidString))
        let plan = await BackupPlan.make(settings: BackupSettings(), ledger: ledger, names: BackupNames())
        #expect(Set(all.map(\.localIdentifier)).isSubset(of: plan.todo))
    }

    @Test(.enabled(if: PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized)) func readsTextInAPicture() async throws {
        let size = CGSize(width: 1200, height: 500)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            ("Straßenfest am Rathaus" as NSString).draw(at: CGPoint(x: 60, y: 180), withAttributes: [.font: UIFont.systemFont(ofSize: 90)])
        }
        #expect(try PhotoAnalyzer.text(in: #require(image.cgImage)).contains("Straßenfest"))
    }
}
