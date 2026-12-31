import CoreGraphics
import Foundation
import PhotoClient
import Photos
import Testing
import UIKit
@testable import PhotosApp

struct BackupUnitTests {
    private func picture(_ width: Int, _ height: Int) -> CGImage {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        }.cgImage!
    }

    private func color(_ image: CGImage, _ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
    }

    @Test func accountNumberSurvivesBeingWrittenDown() {
        let number = "a9817080f9c0967ac00bf04fdb07712f"
        #expect(AccountNumber.grouped(number) == "a981 7080 f9c0 967a c00b f04f db07 712f")
        #expect(AccountNumber.plain(" \(AccountNumber.grouped(number).uppercased())\n") == number)
    }

    @Test(arguments: [(400, 300), (300, 400), (256, 256), (2000, 200)])
    func tinyPictureKeepsColorsAndShape(width: Int, height: Int) throws {
        let hash = try #require(ThumbHash.encode(picture(width, height)))
        #expect(hash.count <= 64)
        let decoded = try #require(ThumbHash.decode(hash, ratio: Double(width) / Double(height)))
        #expect((decoded.width > decoded.height) == (width > height))
        let left = color(decoded, decoded.width / 8, decoded.height / 2), right = color(decoded, decoded.width * 7 / 8, decoded.height / 2)
        #expect(left.b > left.r + 100)
        #expect(right.r > right.b + 100)
    }

    @Test func brokenTinyPictureIsIgnored() {
        #expect(ThumbHash.decode(Data(), ratio: 1) == nil)
        #expect(ThumbHash.decode(Data([1, 2, 3]), ratio: 1) == nil)
        #expect(ThumbHash.decode(Data(repeating: 255, count: 20), ratio: 1) == nil)
        #expect(ThumbHash.decode(Data(repeating: 9, count: 8), ratio: .nan) == nil)
        #expect(ThumbHash.decode(Data([10, 20, 30, 4, 5]), ratio: 1) != nil)
    }

    @Test func mergesNewestFirstAndSkipsArchived() {
        func day(_ number: Double) -> Date { Date(timeIntervalSince1970: number * 86400) }
        let (order, dates) = Merge.order(device: [day(9), day(5), day(3), nil], hidden: [1], backup: [day(10), day(5), day(1)])
        #expect(order == [~0, 0, ~1, 2, ~2, 3])
        #expect(dates == [day(10), day(9), day(5), day(3), day(1), nil])
    }

    @Test func namesOfParts() {
        let name = AssetPart.originalVideo.name(of: "AB-12/L0/001")
        #expect(AssetPart.isPart(name) && !AssetPart.isPart("AB-12/L0/001"))
        #expect(AssetPart.photo(of: name) == "AB-12/L0/001")
        #expect(AssetPart.part(of: name) == .originalVideo && AssetPart.part(of: "AB-12/L0/001") == nil)
    }

    @Test func onlyConfirmedFilesCountAsSaved() {
        let names = BackupNames([
            LocalFile(localId: "a", fileId: "1", state: .saved), LocalFile(localId: "b", fileId: "2", state: .waiting), LocalFile(localId: "c", fileId: "3", state: .gone),
        ])
        #expect(names.hasAll(["a"]) && !names.hasAll(["a", "b"]) && !names.hasAll(["c"]))
        #expect(names.waiting == ["b"] && names.gone == ["c": "3"])
    }

    /// A heart that changes while a video is made smaller must not come back.
    @Test func ledgerChangesOnlyTheGivenFields() {
        var ledger = BackupLedger(url: URL.temporaryDirectory.appending(path: UUID().uuidString))
        ledger.set([BackupLedger.Entry(id: "a", signature: "", modified: nil, names: ["a"])])
        ledger.update(["a"]) { $0.favorite = true }
        ledger.update(["a", "unknown"]) { $0.hasSmallVideo = true }
        #expect(ledger["a"]?.favorite == true && ledger["a"]?.hasSmallVideo == true && ledger.entries.count == 1)
    }

    @Test func ledgerSurvivesABrokenLine() throws {
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        var ledger = BackupLedger(url: url)
        var entry = BackupLedger.Entry(id: "a", signature: "", modified: Date(timeIntervalSince1970: 12.345), names: ["a"])
        ledger.set([entry])
        entry.isSettled = true
        ledger.set([entry])
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"id":"b","sig"#.utf8))
        try handle.close()
        let again = BackupLedger(url: url)
        #expect(again.entries == ["a": entry])
    }

    @Test func readsTimeZones() {
        #expect(AssetExport.offset("+02:00") == 120)
        #expect(AssetExport.offset("-0330") == -210)
        #expect(AssetExport.offset("Z") == 0)
        #expect(AssetExport.offset("+99:00") == nil && AssetExport.offset("") == nil && AssetExport.offset("noon") == nil)
    }

    @Test func passkeyMessages() throws {
        let request = try PasskeyJSON.signInRequest(#"{"publicKey":{"challenge":"-_8","rpId":"example.org","allowCredentials":[{"type":"public-key","id":"AQID"}],"userVerification":"required"}}"#)
        #expect(request.challenge == Data([0xFB, 0xFF]) && request.allowedCredentials.first?.credentialID == Data([1, 2, 3]))
        #expect(request.userVerificationPreference == .required)
        let created = try PasskeyJSON.creationRequest(#"{"publicKey":{"challenge":"AQ","rp":{"id":"example.org","name":"x"},"user":{"id":"Ag","name":"a@example.org","displayName":"a"},"pubKeyCredParams":[],"excludeCredentials":[{"type":"public-key","id":"Aw"}]}}"#)
        #expect(created.userID == Data([2]) && created.name == "a@example.org" && created.excludedCredentials?.count == 1)
        let answer = try PasskeyJSON.assertion(id: Data([0xFB, 0xFF]), client: Data([1]), authenticator: Data([2]), signature: Data([3]), user: Data([4]))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(answer.utf8)) as? [String: Any])
        #expect(object["rawId"] as? String == "-_8" && (object["response"] as? [String: String])?["userHandle"] == "BA")
        #expect(throws: (any Error).self) { try PasskeyJSON.signInRequest("{}") }
    }

    @Test func completesAddresses() {
        #expect(SetupView.complete(" photos.example.org ") == "https://photos.example.org")
        #expect(SetupView.complete("http://photos.example.org") == "http://photos.example.org")
        #expect(SetupView.complete("localhost:8090") == "http://localhost:8090")
    }

    @Test func keychainRoundTrip() throws {
        guard !Account.shared.isSignedIn else { return }
        try Keychain.save(Data([1, 2, 3]))
        try Keychain.save(Data([4]))
        #expect(try Keychain.read() == Data([4]))
        Keychain.delete()
        #expect(try Keychain.read() == nil)
    }
}

/// The client reports these numbers a single time, so they have to add up and survive a restart.
@Test func newsOfTheServerIsKeptUntilRead() throws {
    var news = SyncNews()
    #expect(news.lost.isEmpty && news.returned.isEmpty)
    news.returned.add(2, 1)
    news.returned.add(3, 0)
    news.lost.add(1, 0)
    let kept = try JSONDecoder().decode(SyncNews.self, from: JSONEncoder().encode(news))
    #expect(kept == news && kept.returned.files == 5 && kept.returned.albums == 1 && kept.lost.files == 1)
}

struct BackupScopeTests {
    private func ledger(_ entries: [BackupLedger.Entry] = []) -> BackupLedger {
        var ledger = BackupLedger(url: URL.temporaryDirectory.appending(path: UUID().uuidString))
        ledger.set(entries)
        return ledger
    }

    private func names(saved: [String] = [], waiting: [String] = []) -> BackupNames {
        BackupNames(saved.map { LocalFile(localId: $0, fileId: "file-\($0)", state: .saved) } + waiting.map { LocalFile(localId: $0, fileId: "file-\($0)", state: .waiting) })
    }

    @Test func noAlbumMeansNothing() {
        var settings = BackupSettings()
        #expect(!settings.savesNothing && settings.savesEveryKind)
        settings.albums = []
        #expect(settings.savesNothing)
        settings.albums = ["a"]
        #expect(!settings.savesNothing)
        (settings.photos, settings.videos) = (false, false)
        #expect(!settings.savesNothing && !settings.savesEveryKind)
        settings.screenshots = false
        #expect(settings.savesNothing)
    }

    @Test func goingBackToAlbumsKeepsTheChoice() {
        var settings = BackupSettings()
        settings.saveAlbumsOnly(true)
        #expect(settings.albums == [])
        settings.albums = ["a", "b"]
        settings.saveAlbumsOnly(false)
        #expect(settings.albums == nil)
        settings.saveAlbumsOnly(true)
        #expect(settings.albums == ["a", "b"])
    }

    @Test func knowsWhenLessIsWanted() {
        let all = BackupSettings()
        var some = all
        some.albums = ["a", "b"]
        var fewer = some
        fewer.albums = ["a"]
        var noVideos = all
        noVideos.videos = false
        #expect(some.leavesOutMore(than: all) && fewer.leavesOutMore(than: some) && noVideos.leavesOutMore(than: all))
        #expect(!all.leavesOutMore(than: some) && !some.leavesOutMore(than: fewer) && !all.leavesOutMore(than: noVideos) && !some.leavesOutMore(than: some))
    }

    /// Settings of a version before must not be lost, or everything would be saved again without being asked.
    @Test func readsOlderSettings() throws {
        let old = Data(#"{"isOn":true,"albums":["a"],"photos":true,"videos":false,"screenshots":true,"usesCellular":true}"#.utf8)
        let settings = try JSONDecoder().decode(BackupSettings.self, from: old)
        #expect(settings.isOn && settings.albums == ["a"] && !settings.videos && settings.usesCellular && settings.formerAlbums == nil)
        let line = Data(#"{"id":"x","signature":"s","names":["x"],"isSettled":true,"isTrashed":false,"isExcluded":false,"hasSmallVideo":false}"#.utf8)
        #expect(try JSONDecoder().decode(BackupLedger.Entry.self, from: line).isKept == nil)
    }

    @Test func onlyUntouchedPhotosLeaveTheQueue() {
        let entry = BackupLedger.Entry(id: "x", signature: "s", names: ["x", "x#video"])
        let waiting = names(waiting: ["x", "x#video"])
        #expect(BackupPlan.mayDrop("x", ledger: ledger(), names: waiting))
        #expect(BackupPlan.mayDrop("x", ledger: ledger([entry]), names: waiting))
        // Asked for by hand, right now or before.
        #expect(!BackupPlan.mayDrop("x", ledger: ledger(), names: waiting, asked: ["x"]))
        var kept = entry
        kept.isKept = true
        #expect(!BackupPlan.mayDrop("x", ledger: ledger([kept]), names: waiting))
        // Half of a Live Photo has arrived, and a newer version of a saved photo.
        #expect(!BackupPlan.mayDrop("x", ledger: ledger([entry]), names: names(saved: ["x"], waiting: ["x#video"])))
        var settled = entry
        settled.isSettled = true
        #expect(!BackupPlan.mayDrop("x", ledger: ledger([settled]), names: waiting))
    }

    @Test(.enabled(if: PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized)) func plansOnlyChosenAlbums() async throws {
        let asset = try #require(PhotoSource.all.fetch().firstObject)
        let id = asset.localIdentifier
        var settings = BackupSettings(albums: [])
        var plan = await BackupPlan.make(settings: settings, ledger: ledger(), names: names(waiting: [id, "gone"]))
        #expect(plan.total == 0 && plan.todo.isEmpty && plan.dropped == [id] && plan.missingAlbums.isEmpty)
        plan = await BackupPlan.make(settings: settings, ledger: ledger(), names: names(waiting: [id]), asked: [id])
        #expect(plan.total == 1 && plan.unsaved == [id] && plan.dropped.isEmpty && plan.todo.isEmpty)
        settings.albums = ["not there"]
        plan = await BackupPlan.make(settings: settings, ledger: ledger(), names: names())
        #expect(plan.total == 0 && plan.missingAlbums == ["not there"])
        plan = await BackupPlan.make(settings: BackupSettings(), ledger: ledger(), names: names(waiting: [id]))
        #expect(plan.total > 0 && plan.dropped.isEmpty)
        settings.albums = [BackupSettings.favorites]
        plan = await BackupPlan.make(settings: settings, ledger: ledger(), names: names())
        #expect(plan.missingAlbums.isEmpty && plan.total <= PhotoSource.all.fetch().count)
    }
}
