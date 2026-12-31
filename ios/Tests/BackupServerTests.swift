import AVFoundation
import CoreImage
import CryptoKit
import Foundation
import PhotoClient
import Photos
import Testing
import UniformTypeIdentifiers
@testable import PhotosApp

private nonisolated let environment = ProcessInfo.processInfo.environment

/// Everything that changes the library or the one account of the app, never two at once.
@Suite(.serialized) enum SharedStateTests {}

extension SharedStateTests {
/// The whole way against a real server, see ios/README.md. Needs granted photo access.
@Suite(.serialized, .enabled(if: environment["BACKUP_SERVER"] != nil && environment["BACKUP_LOG"] != nil))
struct BackupServerTests {
    private let account = Account.shared
    private let address = environment["BACKUP_SERVER"] ?? ""
    private let password = "correct horse battery"

    private struct Timeout: Error { let what: String }

    private func wait(_ what: String, seconds: Double = 240, every pause: Duration = .milliseconds(200), until isDone: () async throws -> Bool) async throws {
        let end = Date.now + seconds
        while try await !isDone() {
            guard Date.now < end else {
                Issue.record("\(what): \(account.phase) \(account.engine.status) unsaved \(account.engine.unsaved.count) of \(account.engine.total), failures \(account.engine.failures), sync \(String(describing: account.syncProblem))")
                throw Timeout(what: what)
            }
            try await Task.sleep(for: pause)
        }
    }

    private func waitUntilSaved(_ what: String) async throws {
        try await wait(what) { account.engine.status == .done && account.engine.unsaved.isEmpty && account.engine.total > 0 }
    }

    private func server(_ folder: URL? = nil) throws -> PhotoServer {
        var configuration = try Account.configuration(server: address)
        if let folder {
            configuration = ClientConfig(
                serverUrl: address, dataDir: folder.appending(path: "data").path, cacheDir: folder.appending(path: "cache").path,
                deviceName: "Second device", appVersion: "1", allowHttp: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        return try PhotoServer(config: configuration)
    }

    private func code(for email: String) async throws -> String {
        var found: Substring?
        try await wait("code in the log", seconds: 10) {
            let log = try String(contentsOfFile: environment["BACKUP_LOG"] ?? "", encoding: .utf8)
            found = log.split(separator: "\n").last { $0.contains(email) && $0.contains("subject=") }
            return found != nil
        }
        let line = try #require(found)
        let subject = try #require(line.range(of: "subject=").map { line[$0.upperBound...] })
        return try #require(subject.split(whereSeparator: { !$0.isNumber }).first { $0.count == 6 }.map(String.init))
    }

    private func register() async throws -> (email: String, words: String) {
        if account.isSignedIn { await account.signOut() }
        let email = "\(UUID().uuidString.lowercased())@example.org"
        let server = try server()
        try await server.requestEmailCode(email: email, purpose: .register)
        let new = try await server.register(email: email, proof: .emailCode(code: try await code(for: email)), invite: nil, password: password)
        try await account.adopt(new.session, isRecoveryChecked: true)
        return (email, new.recoveryWords)
    }

    private func login(_ server: PhotoServer, _ email: String, _ password: String? = nil) async throws -> PhotoSession {
        guard case .signedIn(let session) = try await server.login(email: email, password: password ?? self.password) else { throw Timeout(what: "sign in") }
        return session
    }

    private func hash(_ url: URL) throws -> String { SHA256.hash(data: try Data(contentsOf: url)).description }

    /// Compares every file of every photo on this device with what the server gives back.
    private func expectSameBytes(_ session: PhotoSession, _ folder: URL) async throws -> Int {
        let names = try await BackupNames.load(try #require(account.session))
        let assets = PhotoSource.all.fetch().allObjects + Bursts.shots().filter { !$0.representsBurst }
        var compared = 0
        for asset in assets {
            for (part, resource) in AssetExport.resources(of: asset) {
                let name = part?.name(of: asset.localIdentifier) ?? asset.localIdentifier
                let id = try #require(names.saved[name], "\(name) \(resource.originalFilename)")
                let (here, there) = (folder.appending(path: "here"), folder.appending(path: "there"))
                for url in [here, there] { try? FileManager.default.removeItem(at: url) }
                try await PHAssetResourceManager.default().writeData(for: resource, toFile: here, options: nil)
                try await session.downloadOriginal(fileId: id, destination: there.path, withLocation: true, listener: nil)
                #expect(try hash(here) == hash(there), "\(resource.originalFilename)")
                compared += 1
            }
        }
        return compared
    }

    private func addVideo(_ path: String) async throws -> String {
        nonisolated(unsafe) var id: String?
        try await PHPhotoLibrary.shared().performChanges {
            id = PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: URL(filePath: path))?.placeholderForCreatedAsset?.localIdentifier
        }
        return try #require(id)
    }

    @Test(.timeLimit(.minutes(15))) func savesRestoresAndFollowsOtherDevices() async throws {
        let folder = URL.temporaryDirectory.appending(path: "second-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (email, words) = try await register()
        let engine = account.engine
        engine.settings.isOn = true
        try await waitUntilSaved("first backup")
        let count = PhotoSource.all.fetch().count
        // Of a burst the library lists one shot, all of them are saved and belong together.
        let shots = Bursts.shots()
        #expect(engine.total == count + shots.count { !$0.representsBurst } && engine.failures.isEmpty)
        for burst in Dictionary(grouping: shots, by: \.burstIdentifier).values {
            let saved = Set(burst.compactMap { account.snapshot?.names.saved[$0.localIdentifier] })
            #expect(account.snapshot?.stacks.values.contains { saved.isSubset(of: $0) } == true)
        }
        // The same picture twice in the library is one file on the server.
        let names = try await BackupNames.load(try #require(account.session))
        let files = Set(PhotoSource.all.fetch().allObjects.compactMap { names.saved[$0.localIdentifier] }).count
        // A copy of a photo that also lies in the library edited: until this device has compared, it cannot know both belong to one file.
        let parts = Set(names.saved.filter { AssetPart.isPart($0.key) }.values)
        let doubtful = PhotoSource.all.fetch().allObjects.count { names.saved[$0.localIdentifier].map(parts.contains) ?? false }

        // A second device sees everything, byte by byte.
        let other = try await login(server(folder), email)
        _ = try await other.sync()
        #expect(try await BackupSnapshot.photos(other, .library).count == files)
        #expect(try await expectSameBytes(other, folder) >= count)
        #expect(try await other.devices().count == 2)

        // Everything local is gone, the photos are not sent again and appear once.
        await account.signOut()
        #expect(!BackupFiles.exists && !account.isSignedIn)
        #expect(try Keychain.read() == nil)
        try await account.adopt(login(server(), email), isRecoveryChecked: true)
        try await wait("first sync") { account.snapshot?.library.count == files }
        var list = await PhotoList.load(.all, snapshot: account.snapshot)
        #expect((count...count + doubtful).contains(list.count), "before comparing")
        engine.settings.isOn = true
        try await waitUntilSaved("comparing again")
        _ = try await other.sync()
        #expect(try await BackupSnapshot.photos(other, .library).count == files)
        await account.reload()
        list = await PhotoList.load(.all, snapshot: account.snapshot)
        #expect(list.count == count && list.backup.isEmpty)

        // Deleted elsewhere: stays here, is not saved again without being asked.
        let asset = try #require(PhotoSource.all.fetch().firstObject)
        let id = asset.localIdentifier
        let file = try #require(account.snapshot?.names.saved[id])
        try await other.trash(fileIds: try #require(account.snapshot?.wholeStack(ofFile: file)))
        try await wait("deleted elsewhere", seconds: 60) { engine.leftOut.contains(id) }
        #expect(account.snapshot?.trashed.contains(file) == true)
        engine.wake()
        try await Task.sleep(for: .seconds(3))
        #expect(engine.leftOut.contains(id) && PhotoSource.items(ids: [id]).fetch().count == 1)
        try await account.restoreBackup(of: asset)
        try await wait("restored", seconds: 60) { engine.leftOut.isEmpty && engine.unsaved.isEmpty && account.snapshot?.trashed.isEmpty == true }

        // Hearts in both directions.
        let isFavorite = asset.isFavorite
        func heart() -> Bool? { PhotoSource.items(ids: [id]).fetch().firstObject?.isFavorite }
        try await wait("hearts compared", seconds: 60) { engine.ledger[id]?.favorite == isFavorite }
        _ = try await other.sync()
        try await other.setFavorite(fileIds: [file], isFavorite: !isFavorite)
        _ = try await other.sync()
        try await wait("heart arrives", seconds: 60) { heart() == !isFavorite }
        try await LibraryEdits.setFavorite(isFavorite, for: [asset])
        try await wait("heart leaves", seconds: 60) {
            _ = try await other.sync()
            return try await other.file(id: file).isFavorite == isFavorite
        }

        // A date that is changed here.
        let date = try #require(asset.creationDate)
        try await LibraryEdits.setDate(date - 86400, for: asset)
        try await wait("date leaves", seconds: 60) {
            _ = try await other.sync()
            return try await other.file(id: file).takenAt == (date - 86400).milliseconds
        }
        try await LibraryEdits.setDate(date, for: asset)
        try await wait("date returns", seconds: 60) {
            _ = try await other.sync()
            return try await other.file(id: file).takenAt == date.milliseconds
        }

        // New words. The old ones are valid until these are confirmed.
        let session = try #require(account.session)
        #expect(try await session.recoveryWords() == words)
        let newWords = try await session.prepareNewRecoveryKey()
        #expect(try await session.recoveryWords() == words)
        _ = try await session.confirm(password: password)
        try await session.confirmNewRecoveryKey(words: newWords, trustedContact: .remove)
        #expect(try await other.recoveryWords() == newWords)
        #expect(try await session.recoveryKeyState() == .settled)
        #expect(account.notices.isEmpty && account.tamperedAlbums.isEmpty)

        // A new password through the recovery key signs the other devices out.
        await account.signOut()
        await #expect(throws: ClientError.WrongRecoveryKey) { _ = try await server().recover(email: email, words: words, newPassword: "another long password") }
        try await account.adopt(server().recover(email: email, words: newWords, newPassword: "another long password"), isRecoveryChecked: true)
        await #expect(throws: ClientError.Unauthorized) { try await other.sync() }
        await account.signOut()
    }

    /// With the photos of the simulator, faces come from the test. What the app finds itself is in FaceWalkthroughTests.
    @Test(.timeLimit(.minutes(10))) func forgetsFacesOnEveryDevice() async throws {
        let folder = URL.temporaryDirectory.appending(path: "second-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (email, _) = try await register()
        account.engine.settings.isOn = true
        try await waitUntilSaved("backup")
        let session = try #require(account.session)
        let files = try await BackupSnapshot.photos(session, .library).prefix(2).map(\.fileID)
        let face = DetectedFace(area: FaceBox(x: 0.2, y: 0.2, width: 0.3, height: 0.3), score: 0.9, embedding: (0..<128).map { $0 == 0 ? 1 : 0 })
        await #expect(throws: ClientError.FaceSearchOff) { try await session.saveFaces(fileId: files[0], modelName: "test", faces: [face]) }

        try await session.setFaceSearch(isOn: true)
        for file in files { try await session.saveFaces(fileId: file, modelName: "test", faces: [face]) }
        let refs = try await session.faceVectors(modelName: "test", after: nil, limit: 10).faces.map { FaceRef(fileId: $0.fileId, faceId: $0.id) }
        #expect(refs.count == 2)
        let group = try #require(try await session.groupFaces(groupings: [FaceGrouping(personId: nil, faces: refs)]).first ?? nil)
        let people = FacePeople.shared
        let undo = try await people.change(nil) { try await $0.answerFaces(answer: FaceAnswer(groupId: group, leftOut: [], action: .new(name: "Mia"))) }
        #expect(people.named.map(\.name) == ["Mia"])
        _ = try await people.takeBack(undo)
        #expect(people.named.isEmpty)
        _ = try await people.change(nil) { try await $0.answerFaces(answer: FaceAnswer(groupId: group, leftOut: [], action: .new(name: "Mia"))) }

        let other = try await login(server(folder), email)
        try await wait("the name arrives", seconds: 60) {
            _ = try await session.sync()
            _ = try await other.sync()
            return try await other.people().map(\.name) == ["Mia"]
        }
        #expect(try await !other.isFaceSearchOn(), "Every device is asked itself")
        try await other.setFaceSearch(isOn: true)

        try await FaceIndex.shared.deleteEverything()
        #expect(people.named.isEmpty && people.groups.isEmpty && !FaceIndex.shared.isOn)
        #expect(try await session.people().isEmpty)
        try await wait("gone everywhere", seconds: 60) {
            _ = try await session.sync()
            _ = try await other.sync()
            let (people, faces) = (try await other.people(), try await other.facesInFile(fileId: files[0]))
            return people.isEmpty && faces.isEmpty
        }
        #expect(try await !other.isFaceSearchOn())
        await account.signOut()
    }

    @Test(.timeLimit(.minutes(10))) func importsStraightIntoTheBackup() async throws {
        _ = try await register()
        account.engine.settings.isOn = true
        let session = try #require(account.session)
        let run = ImportRun.shared
        run.finish()
        let folder = URL.temporaryDirectory.appending(path: "import-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (pair, picture) = (UUID().uuidString, ImportSamples.jpeg(1))
        try ImportSamples.zip([
            .init(path: "Ente/See/metadata.json", data: ImportSamples.note("See", kind: "album")),
            .init(path: "Ente/See/one.jpg", data: picture),
            .init(path: "Ente/See/metadata/one.jpg.json", data: ImportSamples.note("one.jpg", taken: 1_500_000_000, description: "Am Steg", favorite: true, place: (48.1, 11.6))),
            .init(path: "Ente/See/live.jpg", data: ImportSamples.jpeg(2, pair: pair)), .init(path: "Ente/See/live.mov", data: try await ImportSamples.video(pair: pair)),
            .init(path: "Ente/See/broken.jpg", data: Data("no picture".utf8)),
        ]).write(to: folder.appending(path: "ente.zip"))
        let library = PhotoSource.all.fetch().count

        func go() async throws {
            run.choose([folder.appending(path: "ente.zip")])
            try await wait("look", seconds: 30) { run.phase == .ready }
            run.begin(.backup)
            try await wait("import \(run.phase)", seconds: 300) { run.phase == .finished }
        }
        try await go()
        let entries = try #require(run.log?.entries.values)
        let one = try #require(entries.first { $0.name == "one.jpg" })
        let live = try #require(entries.first { $0.name == "live.jpg" })
        #expect(one.outcome == .added && live.outcome == .added && entries.first { $0.name == "live.mov" }?.outcome == .joined && entries.first { $0.name == "broken.jpg" }?.outcome == .unsupported)
        let details = try await session.file(id: try #require(one.file))
        #expect(details.caption == "Am Steg" && details.isFavorite && details.takenAt == 1_500_000_000_000 && abs((details.location?.lat ?? 0) - 48.1) < 0.0001)
        let there = folder.appending(path: "there")
        try await session.downloadOriginal(fileId: details.id, destination: there.path, withLocation: true, listener: nil)
        #expect(try Data(contentsOf: there) == picture)
        await account.reload()
        let album = try #require(account.snapshot?.albums.first { $0.title == "See" })
        #expect(album.count == 2 && details.albumIds == [album.id])
        #expect(account.snapshot?.library.first { $0.fileID == live.file }?.isLive == true)
        // Nothing of it is on this device, neither as a photo nor as a copy.
        #expect(PhotoSource.all.fetch().count == library)
        #expect(try FileManager.default.contentsOfDirectory(atPath: BackupFiles.imports.path).isEmpty)
        run.finish()
        try await go()
        #expect(run.log?.entries.values.count { $0.outcome == .existing } == 2)
        run.finish()
    }

    /// Nothing about a small version may keep an original out of the backup.
    @Test(.timeLimit(.minutes(5)), arguments: ["jpg", "mov"]) func savesOriginalsThatCannotBeShown(_ ending: String) async throws {
        _ = try await register()
        let session = try #require(account.session)
        let folder = URL.temporaryDirectory.appending(path: "odd-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (content, url) = (Data("not a picture \(UUID())".utf8), folder.appending(path: "odd.\(ending)"))
        try content.write(to: url)
        let type = try #require(UTType(filenameExtension: ending))
        await #expect(throws: (any Error).self) { try await AssetExport.describe(url, name: "odd", type: type) }
        let file = try await AssetExport.describe(url, name: "odd", type: type, needsPicture: false)
        #expect(!file.thumbnail.isEmpty && file.preview == nil)

        for (n, thumbnail) in [file.thumbnail, Data("refused".utf8), Data()].enumerated() {
            let (bytes, path) = (content + Data([UInt8(n)]), folder.appending(path: "\(n).\(ending)"))
            try bytes.write(to: path)
            let request = UploadRequest(
                path: path.path, deleteWhenDone: false, name: "odd", mime: file.mime, kind: file.isVideo ? .video : .photo, takenAt: 1_500_000_000_000,
                width: 1, height: 1, thumbnail: thumbnail, preview: n == 0 ? nil : Data("refused".utf8), albumIds: [])
            guard case .upload(let id, _) = try await session.queue(request) else { Issue.record("Already there"); continue }
            _ = try await session.runUploads(listener: nil)
            _ = try await session.sync()
            let target = folder.appending(path: "back-\(n)")
            try await session.downloadOriginal(fileId: id, destination: target.path, withLocation: true, listener: nil)
            #expect(try Data(contentsOf: target) == bytes)
        }
        await account.signOut()
    }

    /// Needs a long video of 720p and an address of the same server that answers with about 10 Mbit/s.
    @Test(.timeLimit(.minutes(10)), .enabled(if: environment["BACKUP_SLOW"] != nil && environment["BACKUP_LONG_VIDEO"] != nil))
    func playsVideosOverASlowConnection() async throws {
        let folder = URL.temporaryDirectory.appending(path: "slow-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        if account.isSignedIn { await account.signOut() }
        let email = "\(UUID().uuidString.lowercased())@example.org"
        let slow = try PhotoServer(config: try Account.configuration(server: environment["BACKUP_SLOW"] ?? ""))
        try await slow.requestEmailCode(email: email, purpose: .register)
        let session = try await slow.register(email: email, proof: .emailCode(code: try await code(for: email)), invite: nil, password: password).session
        try await account.adopt(session, isRecoveryChecked: true)
        let (video, small) = (URL(filePath: environment["BACKUP_LONG_VIDEO"] ?? ""), folder.appending(path: "small.mp4"))
        try FileManager.default.copyItem(at: video, to: small)
        let length = try await AVURLAsset(url: video).load(.duration).seconds
        guard case .upload(let id, _) = try await session.queueUpload(request: UploadRequest(
            path: video.path, deleteWhenDone: false, name: "long.mp4", mime: "video/mp4", kind: .video, takenAt: 1_500_000_000_000,
            width: 1280, height: 720, durationMs: UInt32(length * 1000), thumbnail: AssetExport.plainPicture, smallVideoPath: small.path, albumIds: [])) else { return }
        _ = try await session.runUploads(listener: nil)
        _ = try await session.sync()
        let timeline = try await session.timeline(scope: .library)
        let item = try #require(timeline.items(offset: 0, limit: 1).first)
        #expect(item.id == id)

        // The player tells the new time at once, only a picture from there and a running clock count.
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        func time(_ what: String, from start: Date, after position: Double, _ player: AVPlayer) async throws {
            var picture: Double?
            try await wait(what, seconds: 30, every: .milliseconds(20)) {
                var shown = CMTime.invalid
                if output.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: &shown) != nil, abs(shown.seconds - position) < 2, picture == nil { picture = Date.now.timeIntervalSince(start) }
                return picture != nil && player.timeControlStatus == .playing && player.currentTime().seconds > position + 0.25
            }
            let seconds = Date.now.timeIntervalSince(start) - 0.25
            print("SLOW \(what): picture \(picture ?? 0), plays \(seconds)")
            #expect(seconds < 3, "\(what)")
        }
        let begin = Date.now
        let opened = await BackupVideo(BackupPhoto(item), isSaving: true)
        let playing = try #require(opened)
        let player = playing.player
        player.currentItem?.add(output)
        player.play()
        try await time("start", from: begin, after: 0, player)
        for part in [0.8, 0.3, 0.6, 0.1] {
            // Long enough that it is loading ahead.
            try await Task.sleep(for: .seconds(3))
            let (target, start) = (length * part, Date.now)
            await player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            try await time("jump to \(part)", from: start, after: target, player)
        }
        player.pause()

        // An original that needs more than the connection gives, with a smaller version that does not.
        let heavy = folder.appending(path: "small-2.mp4")
        try FileManager.default.copyItem(at: video, to: heavy)
        guard let original = environment["BACKUP_VIDEO"], case .upload(let second, _) = try await session.queueUpload(request: UploadRequest(
            path: original, deleteWhenDone: false, name: "heavy.mov", mime: "video/quicktime", kind: .video, takenAt: 1_600_000_000_000,
            width: 1920, height: 1080, thumbnail: AssetExport.plainPicture, smallVideoPath: heavy.path, albumIds: [])) else { return }
        _ = try await session.runUploads(listener: nil)
        _ = try await session.sync()
        let items = try await session.timeline(scope: .library).items(offset: 0, limit: 2)
        let openedHeavy = await BackupVideo(BackupPhoto(try #require(items.first { $0.id == second })), isSaving: false)
        let patient = try #require(openedHeavy)
        #expect(!patient.isSmall)
        let start = Date.now
        patient.player.play()
        try await wait("smaller version", seconds: 20, every: .milliseconds(20)) { patient.isSmall && patient.player.timeControlStatus == .playing && patient.player.currentTime().seconds > 0.25 }
        print("SLOW smaller version plays after \(Date.now.timeIntervalSince(start))")
        patient.player.pause()
        await account.signOut()
    }

    @Test(.timeLimit(.minutes(10)), .enabled(if: environment["BACKUP_VIDEO"] != nil))
    func continuesAfterAnInterruption() async throws {
        let folder = URL.temporaryDirectory.appending(path: "second-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (email, _) = try await register()
        let engine = account.engine
        // The app finishes a rest below BackgroundPlan.quickBytes itself, so the film has to be longer.
        let id = try await addVideo(environment["BACKUP_VIDEO"] ?? "")
        engine.settings.isOn = true
        let session = try #require(account.session)
        try await wait("video on its way", every: .milliseconds(2)) { try await session.uploads().contains { $0.localId == id && $0.sentBytes > 0 } }
        await engine.appWentToBackground()
        let waiting = try #require(try await session.uploads().first { $0.localId == id }, "The video was already finished")
        #expect(waiting.sentBytes < waiting.totalBytes)
        #expect(await PhotoList.load(.all, snapshot: account.snapshot).count == PhotoSource.all.fetch().count)

        // Like after a restart: the session comes back from the keychain, sent parts are kept.
        await engine.appBecameActive()
        let again = try await session.uploads().first { $0.localId == id }
        if let again { #expect(again.fileId == waiting.fileId && again.sentBytes >= waiting.sentBytes) }
        try await waitUntilSaved("continued")
        let other = try await login(server(folder), email)
        _ = try await other.sync()
        let names = try await BackupNames.load(session)
        let there = folder.appending(path: "video")
        let file = try #require(names.saved[id])
        try await other.downloadOriginal(fileId: file, destination: there.path, withLocation: true, listener: nil)
        #expect(try hash(there) == hash(URL(filePath: environment["BACKUP_VIDEO"] ?? "")))
        try await wait("small version", seconds: 120) {
            _ = try await other.sync()
            return try await other.file(id: file).available.contains(.smallVideo)
        }
        #expect(await FreeSpace.candidates(account, before: .distantFuture).assets.contains { $0.localIdentifier == id })
        await account.signOut()
    }

    // MARK: Free space

    /// A Live Photo made from the files of another one, so that this app may edit it.
    private func addLivePhoto(_ folder: URL) async throws -> PHAsset {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "(mediaSubtypes & %d) != 0", PHAssetMediaSubtype.photoLive.rawValue)
        let sample = try #require(PHAsset.fetchAssets(with: .image, options: options).firstObject, "The library needs a Live Photo")
        nonisolated(unsafe) var files: [(PHAssetResourceType, URL)] = []
        for resource in PHAssetResource.assetResources(for: sample) where [.photo, .pairedVideo].contains(resource.type) {
            let url = folder.appending(path: UUID().uuidString).appendingPathExtension(URL(filePath: resource.originalFilename).pathExtension)
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: nil)
            files.append((resource.type, url))
        }
        nonisolated(unsafe) var id: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            for (type, url) in files { request.addResource(with: type, fileURL: url, options: nil) }
            id = request.placeholderForCreatedAsset?.localIdentifier
        }
        let new = try #require(id)
        return try #require(PhotoSource.items(ids: [new]).fetch().firstObject)
    }

    private func edit(_ asset: PHAsset) async throws {
        let answer = await withCheckedContinuation { (done: CheckedContinuation<PHContentEditingInput?, Never>) in
            asset.requestContentEditingInput(with: nil) { input, _ in
                nonisolated(unsafe) let input = input
                done.resume(returning: input)
            }
        }
        let input = try #require(answer)
        let output = PHContentEditingOutput(contentEditingInput: input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: "test", formatVersion: "1", data: Data(UUID().uuidString.utf8))
        // The simulator cannot render a moving edit, so this one is still. The original keeps its film.
        let picture = try #require(input.fullSizeImageURL.flatMap { CIImage(contentsOf: $0) })
        let url = try output.renderedContentURL(for: .jpeg)
        try CIContext().writeJPEGRepresentation(of: picture.applyingFilter("CIPhotoEffectMono"), to: url, colorSpace: try #require(CGColorSpace(name: CGColorSpace.sRGB)))
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: asset).contentEditingOutput = output }
    }

    private func addAlbum(_ assets: [PHAsset]) async throws -> String {
        nonisolated(unsafe) let listed = assets.filter { $0.burstIdentifier == nil || $0.representsBurst } as NSArray
        nonisolated(unsafe) var album: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "Ganz \(UUID().uuidString.prefix(4))")
            request.addAssets(listed)
            album = request.placeholderForCreatedAssetCollection.localIdentifier
        }
        return try #require(album)
    }

    /// The question before deleting must not promise a copy that is not there.
    @Test(.timeLimit(.minutes(10))) func deletionKnowsWhatIsNotSaved() async throws {
        let folder = URL.temporaryDirectory.appending(path: "deletion-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let live = try await addLivePhoto(folder)
        let shots = Bursts.shots()
        let shown = try #require(shots.first { $0.representsBurst }, "The library needs a burst")
        let burst = Bursts.shots(of: shown)
        let hidden = try #require(burst.first { !$0.representsBurst })
        _ = try await register()
        func ask(_ asset: PHAsset) async -> PhotoActions.Deletion { await .init([.device(asset)], account) {} }
        var question = await ask(live)
        #expect(question.isOnlyHere && question.hasUnsaved)

        let engine = account.engine
        engine.settings.albums = [try await addAlbum([live] + shots)]
        engine.settings.isOn = true
        defer { engine.settings.albums = nil }
        try await waitUntilSaved("everything")
        engine.settings.isOn = false
        await account.reload()
        question = await ask(live)
        #expect(!question.isOnlyHere && !question.hasUnsaved && question.files.count == 2)
        question = await ask(shown)
        #expect(question.assets.count == burst.count && !question.hasUnsaved)

        // Another shot of the burst, and the film of the Live Photo.
        for (asset, name, asked) in [(hidden, hidden.localIdentifier, shown), (live, AssetPart.video.name(of: live.localIdentifier), live)] {
            let entry = try #require(engine.ledger[asset.localIdentifier])
            engine.ledger.update([entry.id]) { $0.names.removeAll { $0 == name } }
            question = await ask(asked)
            #expect(question.hasUnsaved && !question.isOnlyHere, "\(name)")
            engine.ledger.set([entry])
            #expect(await !ask(asked).hasUnsaved)
        }

        // Only the film is left in the backup.
        let session = try #require(account.session)
        let file = try #require(account.snapshot?.names.saved[live.localIdentifier])
        try await session.trash(fileIds: [file])
        await account.reload()
        #expect(await ask(live).hasUnsaved)
        _ = try await session.restoreFromTrash(fileIds: [file])
        await account.reload()

        try await edit(live)
        #expect(await ask(live).hasUnsaved)
        await account.signOut()
    }

    /// How often the app asked to send a file.
    private func uploads() throws -> Int {
        try String(contentsOfFile: environment["BACKUP_LOG"] ?? "", encoding: .utf8).split(separator: "\n").count { $0.contains(#"method=POST route="/v1/uploads" "#) }
    }

    /// The server signs this device out. A wrong password changes nothing, the right one goes on where it was.
    @Test(.timeLimit(.minutes(10))) func signingInAgainKeepsEverything() async throws {
        let folder = URL.temporaryDirectory.appending(path: "again-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try await addLivePhoto(folder)
        let email = try await register().email
        let engine = account.engine
        let album = try await addAlbum([first])
        engine.settings.albums = [album]
        engine.settings.usesCellular = true
        engine.settings.isOn = true
        try await waitUntilSaved("first")
        await account.reload()
        let (files, number) = (Set(account.snapshot?.library.map(\.fileID) ?? []), try #require(account.session).accountId())
        let place = BackupFiles.data.appending(path: number).appending(path: "library.db")
        #expect(!files.isEmpty && FileManager.default.fileExists(atPath: place.path))

        // Another device ends this session.
        let other = try await login(try server(folder.appending(path: "other")), email)
        for device in try await other.devices() where !device.isCurrent { try await other.signOutDevice(id: device.id) }
        await account.syncOnce()
        #expect(account.phase == .ended)
        // The copy of a Live Photo would not be sent a second time.
        let picture = ImportSamples.jpeg(4)
        try await PHPhotoLibrary.shared().performChanges {
            guard let list = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album], options: nil).firstObject else { return }
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: picture, options: nil)
            if let new = request.placeholderForCreatedAsset { PHAssetCollectionChangeRequest(for: list)?.addAssets([new] as NSArray) }
        }
        func queue() async throws -> Set<String> { Set(try await account.session?.uploads().map(\.fileId) ?? []) }
        engine.wake()
        try await wait("queued", seconds: 60) { try await queue().count == 1 }
        #expect(await !account.leavesUploads(for: email.uppercased(), server: address + "/"))
        #expect(await account.leavesUploads(for: "other@example.org", server: address))
        #expect(await account.leavesUploads(for: email, server: "https://photos.example.org"))
        #expect(await account.leavesUploads(for: nil, server: address))
        let (waiting, ledger, before) = (try await queue(), engine.ledger[first.localIdentifier], try uploads())

        await account.closeForSignIn()
        #expect(account.isSignedIn && account.session == nil)
        await #expect(throws: ClientError.WrongPassword) { _ = try await login(try server(), email, "wrong wrong wrong") }
        await account.reopen()
        #expect(account.phase == .ended)
        #expect(try await queue() == waiting)
        #expect(engine.ledger[first.localIdentifier] == ledger && engine.settings.usesCellular && engine.settings.albums == [album])
        await account.reload()
        let shown = Set(account.snapshot?.library.map(\.fileID) ?? [])
        #expect(shown.isSuperset(of: files))

        await account.closeForSignIn()
        let again = try await login(try server(), email)
        #expect(again.keptLocalData())
        try await account.adopt(again, isRecoveryChecked: true)
        #expect(account.phase == .open && engine.ledger[first.localIdentifier] == ledger && engine.settings.isOn && engine.settings.albums == [album])
        #expect(try await queue().isSubset(of: waiting))
        try await waitUntilSaved("second")
        await account.reload()
        let after = Set(account.snapshot?.library.map(\.fileID) ?? [])
        #expect(after.isSuperset(of: files) && after.subtracting(files).isSubset(of: waiting))
        // The second photo with its small versions, and nothing of the first.
        let sent = try uploads() - before
        #expect((1...3).contains(sent), "\(sent)")

        // Somebody else gets nothing of it, and nothing is left behind.
        #expect(await !account.leavesUploads(for: nil, server: address))
        await account.closeForSignIn()
        let stranger = "\(UUID().uuidString.lowercased())@example.org"
        let new = try server()
        try await new.requestEmailCode(email: stranger, purpose: .register)
        let created = try await new.register(email: stranger, proof: .emailCode(code: try await code(for: stranger)), invite: nil, password: password)
        #expect(!created.session.keptLocalData())
        try await account.adopt(created.session, isRecoveryChecked: false)
        await account.reload()
        #expect(account.email == stranger && account.snapshot?.library.isEmpty == true && !account.isRecoveryChecked)
        #expect(engine.ledger[first.localIdentifier] == nil && !engine.settings.isOn && engine.settings.albums == nil && !FileManager.default.fileExists(atPath: place.path))
        await account.signOut()
    }

    /// Trouble on this device is not the fault of the server, and it can be tried again.
    @Test(.timeLimit(.minutes(2))) func saysWhyTheAccountDoesNotOpen() async throws {
        _ = try await register()
        let place = BackupFiles.data.appending(path: try #require(account.session).accountId()).appending(path: "library.db")
        let secret = try #require(try Keychain.read())
        await account.closeForSignIn()
        // Like the next start of the app.
        let next = Account()
        func start() async throws {
            next.start()
            try await wait("start", seconds: 20) { next.phase != .opening && next.phase != .signedOut }
        }
        let away = place.appendingPathExtension("away")
        try FileManager.default.moveItem(at: place, to: away)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false)
        try await start()
        #expect(next.phase == .failed && !next.needsNewSignIn && next.openingProblem != nil)
        #expect(BackupReport.make(next, next.engine).help == .openAgain)
        try FileManager.default.removeItem(at: place)
        try FileManager.default.moveItem(at: away, to: place)
        next.start()
        try await wait("open again", seconds: 20) { next.phase == .open }
        await next.closeForSignIn()

        // The list is gone, but the sign-in is not. It is loaded again and nothing that was noted counts.
        try FileManager.default.moveItem(at: place, to: away)
        try Data("{}\n".utf8).write(to: BackupFiles.ledger)
        let bare = Account()
        bare.start()
        try await wait("without a list", seconds: 20) { bare.phase == .open }
        #expect(!FileManager.default.fileExists(atPath: BackupFiles.ledger.path))
        await bare.closeForSignIn()
        for file in try FileManager.default.contentsOfDirectory(at: place.deletingLastPathComponent(), includingPropertiesForKeys: nil) where file.lastPathComponent.hasPrefix("library.db") && file != away { try FileManager.default.removeItem(at: file) }
        try FileManager.default.moveItem(at: away, to: place)

        try Keychain.save(Data("damaged".utf8))
        let last = Account()
        last.start()
        try await wait("damaged", seconds: 20) { last.phase == .failed }
        #expect(last.needsNewSignIn && BackupReport.make(last, last.engine).help == .signIn)
        try Keychain.save(secret)
        await account.reopen()
        #expect(account.phase == .open)
        await account.signOut()
    }

    /// Whoever signs in next must not get the photos of the one before.
    @Test(.timeLimit(.minutes(5))) func importBelongsToOneAccount() async throws {
        _ = try await register()
        account.engine.settings.isOn = true
        let run = ImportRun.shared
        run.finish()
        let folder = URL.temporaryDirectory.appending(path: "import-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for number in 0..<30 { try ImportSamples.jpeg(number).write(to: folder.appending(path: "\(number).jpg")) }
        func begin(_ target: ImportJob.Target) async throws {
            run.choose([folder])
            try await wait("look", seconds: 30) { run.phase == .ready }
            run.begin(target)
        }
        try await begin(.backup)
        try await wait("first photo", seconds: 30) { run.done > 0 }
        run.pause()
        try await wait("pause", seconds: 30) { !run.isBusy }
        #expect(run.phase == .paused(nil) && ImportJob.load()?.owner == account.owner)
        run.resume()
        try await wait("goes on", seconds: 30) { run.phase == .running || run.phase == .sending }
        await account.signOut()
        #expect(run.phase == .idle && ImportJob.load() == nil && run.log == nil)

        // Left behind by an older version or another account.
        for owner in [nil, "https://example.org someone"] {
            try ImportFiles.prepare()
            try ImportJob(places: [], target: .backup, owner: owner).save()
            _ = try await register()
            #expect(ImportJob.load() == nil)
        }
        // An import into the library has nothing to do with the account.
        try ImportFiles.prepare()
        try ImportJob(places: [], target: .library).save()
        await account.signOut()
        #expect(ImportJob.load() != nil)
        ImportFiles.removeAll()
    }

    /// The most important promise: nothing leaves the phone while a single file of it is not on the server.
    @Test(.timeLimit(.minutes(15)), .enabled(if: environment["BACKUP_STORAGE"] != nil)) func freesOnlyWhatIsWhole() async throws {
        let folder = URL.temporaryDirectory.appending(path: "whole-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let live = try await addLivePhoto(folder)
        let edited = try await addLivePhoto(folder)
        try await edit(edited)
        let shots = Bursts.shots()
        #expect(shots.count > 1, "The library needs a burst")
        let assets = PhotoSource.items(ids: [live, edited].map(\.localIdentifier)).fetch().allObjects + shots
        let ids = Set(assets.map(\.localIdentifier))
        let expected = Dictionary(uniqueKeysWithValues: assets.map { ($0.localIdentifier, AssetExport.names(of: $0) ?? []) })
        #expect(expected[live.localIdentifier]?.count == 2)
        #expect(expected[edited.localIdentifier]?.count == 3, "\(expected[edited.localIdentifier] ?? [])")

        _ = try await register()
        let engine = account.engine
        engine.settings.albums = [try await addAlbum(assets)]
        engine.settings.isOn = true
        defer { engine.settings.albums = nil }
        try await waitUntilSaved("everything")
        engine.settings.isOn = false
        let session = try #require(account.session)
        func confirmed() async throws -> Set<String> { Set(try await FreeSpace.confirmed(assets, account).map(\.localIdentifier)) }
        #expect(try await confirmed() == ids)

        // A burst goes as a whole or not at all.
        func lost(with asset: PHAsset) -> Set<String> { asset.burstIdentifier == nil ? [asset.localIdentifier] : Set(shots.filter { $0.burstIdentifier == asset.burstIdentifier }.map(\.localIdentifier)) }
        let names = try await BackupNames.load(session)
        let storage = URL(filePath: environment["BACKUP_STORAGE"] ?? "").appending(path: "accounts")
        for asset in assets {
            for name in expected[asset.localIdentifier] ?? [] {
                // The server has the file in its list, but not on its disk.
                let file = try #require(names.saved[name], "\(name)")
                let accounts = try FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil)
                let owner = try #require(accounts.first { FileManager.default.fileExists(atPath: $0.appending(path: "files/\(file)").path) })
                let (place, away) = (owner.appending(path: "files/\(file)"), owner.appending(path: "away-\(file)"))
                try FileManager.default.moveItem(at: place, to: away)
                // Photos with the same content share one file.
                let affected = assets.filter { other in expected[other.localIdentifier]?.contains { names.saved[$0] == file } == true }.reduce(into: Set<String>()) { $0.formUnion(lost(with: $1)) }
                #expect(affected.contains(asset.localIdentifier))
                let without = try? await confirmed()
                try FileManager.default.moveItem(at: away, to: place)
                #expect(without == ids.subtracting(affected), "\(name) is gone from the disk")

                // It never arrived, because the library did not have it yet when the photo was saved.
                let entry = try #require(engine.ledger[asset.localIdentifier])
                engine.ledger.update([entry.id]) { $0.names.removeAll { $0 == name } }
                #expect(try await confirmed() == ids.subtracting(lost(with: asset)), "\(name) was never saved")
                engine.ledger.set([entry])

                // It lies in the trash of the server, put there by another device.
                try await session.trash(fileIds: [file])
                #expect(try await confirmed().isDisjoint(with: lost(with: asset)), "\(name) is in the trash")
                #expect(await FreeSpace.candidates(account, before: .distantFuture).assets.allSatisfy { !lost(with: asset).contains($0.localIdentifier) })
                _ = try await session.restoreFromTrash(fileIds: [file])
                engine.ledger.set([entry])
            }
        }
        #expect(try await confirmed() == ids)

        // Edited again after it was saved: the new version is only here.
        try await edit(live)
        #expect(try await confirmed() == ids.subtracting([live.localIdentifier]))
        await account.signOut()
    }
}
}
