import AVFoundation
import ImageIO
import Foundation
import PhotoClient
import Photos
import Testing
@testable import PhotosApp

private nonisolated let environment = ProcessInfo.processInfo.environment

extension SharedStateTests {
/// Two accounts on a real server. The app is one of them, a plain session in a folder of its own the other.
@Suite(.serialized, .enabled(if: environment["BACKUP_SERVER"] != nil && environment["BACKUP_LOG"] != nil))
struct SharingTests {
    private let account = Account.shared
    private let address = environment["BACKUP_SERVER"] ?? ""
    private let password = "correct horse battery"

    private struct Timeout: Error { let what: String }

    private func wait(_ what: String, seconds: Double = 60, until isDone: () async throws -> Bool) async throws {
        let end = Date.now + seconds
        while try await !isDone() {
            guard Date.now < end else { throw Timeout(what: what) }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private func code(for email: String) async throws -> String {
        var found: Substring?
        try await wait("code in the log", seconds: 10) {
            found = try String(contentsOfFile: environment["BACKUP_LOG"] ?? "", encoding: .utf8).split(separator: "\n").last { $0.contains(email) && $0.contains("subject=") }
            return found != nil
        }
        let subject = try #require(found.flatMap { line in line.range(of: "subject=").map { line[$0.upperBound...] } })
        return try #require(subject.split(whereSeparator: { !$0.isNumber }).first { $0.count == 6 }.map(String.init))
    }

    private struct Person {
        let session: PhotoSession
        let email: String
        let words: String
        var id: String { session.accountId() }
    }

    private func register(_ configuration: ClientConfig) async throws -> Person {
        let email = "\(UUID().uuidString.lowercased())@example.org"
        let server = try PhotoServer(config: configuration)
        try await server.requestEmailCode(email: email, purpose: .register)
        let new = try await server.register(email: email, proof: .emailCode(code: try await code(for: email)), invite: nil, password: password)
        return Person(session: new.session, email: email, words: new.recoveryWords)
    }

    /// The account of the app.
    private func anna() async throws -> Person {
        if account.isSignedIn { await account.signOut() }
        let person = try await register(try Account.configuration(server: address))
        try await account.adopt(person.session, isRecoveryChecked: true)
        return person
    }

    private func other(_ folder: URL) async throws -> Person {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try await register(ClientConfig(
            serverUrl: address, dataDir: folder.appending(path: "data").path, cacheDir: folder.appending(path: "cache").path, deviceName: "Other phone", appVersion: "1", allowHttp: true))
    }

    private func folder() -> URL { URL.temporaryDirectory.appending(path: "sharing-\(UUID())") }

    /// A photo with a place in the file and next to it.
    private func upload(_ session: PhotoSession, _ folder: URL, seed: Int, name: String = "place.jpg", data: Data? = nil) async throws -> String {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "\(UUID()).jpg")
        try (data ?? Self.picture(seed)).write(to: file)
        guard case .upload(let id, _) = try await session.queueUpload(request: UploadRequest(
            path: file.path, deleteWhenDone: true, name: name, mime: "image/jpeg", kind: .photo, takenAt: 1_600_000_000_000 + Int64(seed) * 1000, width: 320, height: 240,
            location: Location(lat: 48.1, lon: 11.6, alt: nil, place: nil), thumbnail: AssetExport.plainPicture, albumIds: [])) else { throw Timeout(what: "upload") }
        _ = try await session.runUploads(listener: nil)
        _ = try await session.sync()
        return id
    }

    private static func picture(_ seed: Int) -> Data {
        let plain = ImportSamples.jpeg(seed) as CFData
        let result = NSMutableData()
        guard let source = CGImageSourceCreateWithData(plain, nil), let target = CGImageDestinationCreateWithData(result, "public.jpeg" as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImageFromSource(target, source, 0, [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 48.1, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 11.6, kCGImagePropertyGPSLongitudeRef: "E"]] as CFDictionary)
        CGImageDestinationFinalize(target)
        return result as Data
    }

    private func hasPlace(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return true }
        return facts[kCGImagePropertyGPSDictionary] != nil
    }

    private func files(_ session: PhotoSession, _ album: String) async throws -> [String] {
        _ = try await session.sync()
        return try await session.timeline(scope: .album(albumId: album)).items(offset: 0, limit: 100).map(\.id)
    }

    @Test(.timeLimit(.minutes(5))) func sharesWithAPersonAndStops() async throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (anna, ben) = (try await anna(), try await other(folder))
        await #expect(throws: Account.NoAccount.self) { try await account.findPerson("nobody-\(UUID())@example.org") }
        await #expect(throws: Account.OwnAddress.self) { try await account.findPerson(" \(anna.email.uppercased())") }

        // Both see the same code.
        let contact = try await account.findPerson(ben.email)
        #expect(contact.trust == .unverified)
        #expect(try await ben.session.findContact(email: anna.email).safetyCode == contact.safetyCode)
        await #expect(throws: (any Error).self) { try await account.verify(contact.accountId, "00000 11111") }
        try await account.verify(contact.accountId, contact.safetyCode)
        #expect(try await anna.session.contact(accountId: ben.id).trust == .verified)

        let first = try await upload(anna.session, folder, seed: 1)
        #expect(try await anna.session.file(id: first).location != nil)
        let album = try await account.createAlbum(named: "See")
        await account.reload()
        _ = try await anna.session.addToAlbum(id: album, fileIds: [first], leaveOutUnsafe: false)
        try await account.invite(ben.id, to: album, .viewer, leaveOutUnsafe: false)
        #expect(account.snapshot?.albums.first { $0.id == album }?.people.map(\.email) == [ben.email])

        // An own name, only here and only in the encrypted settings.
        try await account.setName("  Ben   Berg ", of: ben.id)
        #expect(account.name(of: ben.id, ben.email) == "Ben Berg")
        #expect(account.fullName(of: ben.id, ben.email) == "Ben Berg (\(ben.email))")
        #expect(try await ben.session.settings().isEmpty)
        try await account.setName("", of: ben.id)
        #expect(account.name(of: ben.id, ben.email) == ben.email)

        // Ben sees the photo and no place anywhere, neither next to it nor in the file.
        #expect(try await files(ben.session, album) == [first])
        #expect(try await ben.session.file(id: first).location == nil)
        #expect(try await ben.session.locations().isEmpty)
        let copy = folder.appending(path: "copy.jpg")
        try await ben.session.downloadOriginal(fileId: first, destination: copy.path, withLocation: true, listener: nil)
        #expect(!hasPlace(copy))
        try await anna.session.downloadOriginal(fileId: first, destination: copy.path, withLocation: true, listener: nil)
        #expect(hasPlace(copy))
        let seen = try await BackupSnapshot.load(ben.session)
        let shown = try #require(seen.albums.first)
        #expect(shown.title == "See" && !shown.isOwn && !shown.canAdd && !shown.canEdit && shown.people.first?.email == anna.email)
        #expect(try await BackupSnapshot.photos(ben.session, .album(albumId: album)).allSatisfy { !$0.isOwn })
        #expect(seen.library.isEmpty)

        // Allowed to add, and the own place stays at home as well.
        try await account.invite(ben.id, to: album, .contributor, leaveOutUnsafe: false)
        _ = try await ben.session.sync()
        let second = try await upload(ben.session, folder, seed: 2)
        _ = try await ben.session.addToAlbum(id: album, fileIds: [second], leaveOutUnsafe: false)
        #expect(Set(try await files(anna.session, album)) == [first, second])
        #expect(try await anna.session.file(id: second).location == nil)

        // A file that nobody can clean is counted and stays out, the others get in.
        let odd = try await upload(anna.session, folder, seed: 3, name: "odd.jpg", data: Data("not a picture \(UUID())".utf8))
        let third = try await upload(anna.session, folder, seed: 4)
        let photos = try await BackupSnapshot.photos(anna.session, .library).filter { [odd, third].contains($0.fileID) }
        #expect(photos.count == 2)
        await account.reload()
        let result = try await account.add(photos.map(PhotoItem.backup), toAlbum: album)
        #expect(result.leftOut == 1 && result.added == .now)
        #expect(Set(try await files(ben.session, album)) == [first, second, third])

        // After removing nothing new arrives.
        try await account.remove(ben.id, fromAlbum: album, withComments: false)
        #expect(account.snapshot?.albums.first { $0.id == album }?.people.isEmpty == true)
        let fourth = try await upload(anna.session, folder, seed: 5)
        try await account.add(try await BackupSnapshot.photos(anna.session, .library).filter { $0.fileID == fourth }.map(PhotoItem.backup), toAlbum: album)
        #expect(try await files(anna.session, album).contains(fourth))
        _ = try await ben.session.sync()
        #expect(try await ben.session.albums().isEmpty)
        await #expect(throws: (any Error).self) { try await ben.session.file(id: fourth) }
        await #expect(throws: (any Error).self) { try await ben.session.downloadOriginal(fileId: fourth, destination: copy.path, withLocation: false, listener: nil) }

        // Leaving by oneself.
        try await account.invite(ben.id, to: album, .viewer, leaveOutUnsafe: false)
        // The photos of somebody who was removed left with them.
        #expect(Set(try await files(ben.session, album)) == [first, third, fourth])
        try await ben.session.leaveAlbum(albumId: album)
        try await wait("left") { await account.syncOnce(); return account.snapshot?.albums.first { $0.id == album }?.people.isEmpty == true }
        await account.signOut()
    }

    /// What the page of a link asks first.
    private func status(_ link: SharedLink) async throws -> Int {
        let url = try #require(URL(string: "\(address)/v1/public/links/\(link.id)"))
        return (try await URLSession.shared.data(from: url).1 as? HTTPURLResponse)?.statusCode ?? 0
    }

    @Test(.timeLimit(.minutes(5))) func createsAndEndsLinks() async throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let anna = try await anna()
        let photo = try await upload(anna.session, folder, seed: 1)
        let odd = try await upload(anna.session, folder, seed: 3, name: "odd.jpg", data: Data("not a picture \(UUID())".utf8))
        let album = try await account.createAlbum(named: "Fest")
        _ = try await anna.session.addToAlbum(id: album, fileIds: [photo, odd], leaveOutUnsafe: false)
        let end = (Date.now + 86400).milliseconds
        func new(_ label: String, _ password: String? = nil) -> NewLink { NewLink(label: label, password: password, expiresAt: end, allowUpload: true, uploadLimit: 10) }
        await #expect(throws: ClientError.LocationNotRemoved(count: 1)) { try await account.createLink(new("Oma"), for: album, leaveOutUnsafe: false) }
        let grandma = try await account.createLink(new("Oma"), for: album, leaveOutUnsafe: true)
        let uncle = try await account.createLink(new("Onkel", "geheim"), for: album, leaveOutUnsafe: true)
        #expect(try await files(anna.session, album) == [photo])
        #expect(grandma.url.hasPrefix("\(address)/s/\(grandma.id)#") && grandma.url != uncle.url)
        let links = try await anna.session.links()
        #expect(Set(links.map(\.label)) == ["Oma", "Onkel"] && links.allSatisfy { $0.expiresAt == end && $0.allowUpload && $0.uploadLimit == 10 && !$0.isTampered && !$0.isRevoked })
        #expect(try await status(grandma) == 200)
        try await account.endLink(grandma.id)
        #expect(try await anna.session.links().map(\.label) == ["Onkel"])
        #expect(try await status(grandma) == 404)
        #expect(try await status(uncle) == 200)
        await account.signOut()
    }

    // MARK: With a browser

    /// A browser on this computer that the test asks for things, see ios/README.md.
    private func browser(_ action: String...) async throws -> String {
        let folder = URL(filePath: environment["SHARING_FOLDER"] ?? "")
        let name = UUID().uuidString
        try action.joined(separator: "\n").write(to: folder.appending(path: "\(name).part"), atomically: true, encoding: .utf8)
        try FileManager.default.moveItem(at: folder.appending(path: "\(name).part"), to: folder.appending(path: "\(name).cmd"))
        try await wait("browser: \(action[0])", seconds: 70) { FileManager.default.fileExists(atPath: folder.appending(path: "\(name).out").path) }
        return try String(contentsOf: folder.appending(path: "\(name).out"), encoding: .utf8)
    }

    @Test(.timeLimit(.minutes(5)), .enabled(if: environment["SHARING_FOLDER"] != nil)) func takesPhotosOfGuests() async throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let anna = try await anna()
        let first = try await upload(anna.session, folder, seed: 1)
        let album = try await account.createAlbum(named: "Fest")
        _ = try await anna.session.addToAlbum(id: album, fileIds: [first], leaveOutUnsafe: false)
        let link = try await account.createLink(NewLink(label: "Verein", password: "sommer 24", expiresAt: nil, allowUpload: true, uploadLimit: 5), for: album, leaveOutUnsafe: false)
        #expect(try await browser("open", link.url) == "password")
        #expect(try await browser("open", link.url, "sommer 24") == "1 photos")
        try await wait("a view", seconds: 10) { try await anna.session.links().first?.views ?? 0 > 0 }
        #expect(try await browser("upload", link.url, "sommer 24").hasPrefix("2 Dateien hochgeladen"))
        await account.askServer()
        #expect(account.inbox.count == 2 && account.inbox.allSatisfy { $0.albumId == album })
        #expect(try await files(anna.session, album) == [first])
        try #require(account.inbox.count == 2)
        let (one, two) = (account.inbox[0], account.inbox[1])
        #expect(await BackupMedia.guestImage(one.id, pixels: 480) != nil)
        try await account.reject(two)
        #expect(try await account.accept(one))
        #expect(account.inbox.isEmpty)
        await account.askServer()
        #expect(account.inbox.isEmpty)
        let now = try await files(anna.session, album)
        #expect(now.count == 2 && now.contains(first))
        #expect(try await browser("open", link.url, "sommer 24") == "2 photos")
        try await account.endLink(link.id)
        #expect(try await browser("open", link.url) == "gone")
        await account.signOut()
    }

    @Test(.timeLimit(.minutes(5)), .enabled(if: environment["SHARING_FOLDER"] != nil)) func showsOnATelevision() async throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let anna = try await anna()
        let photo = try await upload(anna.session, folder, seed: 1)
        let odd = try await upload(anna.session, folder, seed: 3, name: "odd.jpg", data: Data("not a picture \(UUID())".utf8))
        let album = try await account.createAlbum(named: "Fernsehabend")
        _ = try await anna.session.addToAlbum(id: album, fileIds: [photo, odd], leaveOutUnsafe: false)
        let shown = try await browser("tv", address).split(separator: "|").map(String.init)
        try #require(shown.count == 2)
        let television = try await anna.session.findTelevision(input: shown[0])
        #expect(television.safetyCode == shown[1])
        let number = shown[1].filter(\.isNumber)
        await #expect(throws: ClientError.TvCodeMismatch) { try await anna.session.findTelevision(input: "\(address)/tv#\(shown[0].replacing(" ", with: "")).\(String(number.reversed()))") }
        await #expect(throws: ClientError.LocationNotRemoved(count: 1)) { try await TelevisionStore.shared.show(album, on: television) }
        #expect(TelevisionStore.shared.running(for: album).isEmpty)
        try await account.removeUnsafe(from: album)
        #expect(try await files(anna.session, album) == [photo])
        try await TelevisionStore.shared.show(album, on: television)
        #expect(try await browser("playing") == "playing")
        let running = try #require(TelevisionStore.shared.running(for: album).first)
        try await TelevisionStore.shared.stop(running)
        #expect(TelevisionStore.shared.all.isEmpty)
        #expect(try await browser("ended") == "ended")
        await account.signOut()
    }

    // MARK: Comments

    @Test(.timeLimit(.minutes(5))) func talksAboutAPhoto() async throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (anna, ben) = (try await anna(), try await other(folder))
        let photo = try await upload(anna.session, folder, seed: 1)
        let album = try await account.createAlbum(named: "See")
        _ = try await anna.session.addToAlbum(id: album, fileIds: [photo], leaveOutUnsafe: false)
        try await account.invite(try await account.findPerson(ben.email).accountId, to: album, .viewer, leaveOutUnsafe: false)
        try await account.addComment("Schön!", to: photo, in: album)
        try await account.setLike(true, photo, in: album)
        try await wait("comment sent") { await account.syncOnce(); _ = try await ben.session.sync(); return try await ben.session.comments(albumId: album, fileId: photo).count == 1 }
        #expect(try await ben.session.likes(albumId: album, fileId: photo).first?.authorEmail == anna.email)
        let mine = try #require(try await ben.session.comments(albumId: album, fileId: photo).first)
        await #expect(throws: ClientError.Forbidden) { try await ben.session.deleteComment(albumId: album, commentId: mine.id) }
        _ = try await ben.session.addComment(albumId: album, fileId: photo, text: "Wo war das?", replyTo: nil)
        _ = try await ben.session.sync()
        _ = try await anna.session.sync()
        let all = try await anna.session.comments(albumId: album, fileId: photo)
        #expect(all.map(\.text) == ["Schön!", "Wo war das?"] && all.map(\.isOwn) == [true, false])
        // The owner of the album can tidy up.
        try await account.deleteComment(all[1].id, in: album)
        try await account.editComment(all[0].id, "Sehr schön!", in: album)
        #expect(try await anna.session.comments(albumId: album, fileId: photo).map(\.text) == ["Sehr schön!"])

        // Whoever has to leave takes the comments along, if the owner wants that.
        _ = try await ben.session.addComment(albumId: album, fileId: photo, text: "Noch da", replyTo: nil)
        _ = try await ben.session.sync()
        _ = try await anna.session.sync()
        #expect(try await anna.session.comments(albumId: album, fileId: photo).count == 2)
        try await account.remove(ben.id, fromAlbum: album, withComments: true)
        _ = try await anna.session.sync()
        #expect(try await anna.session.comments(albumId: album, fileId: photo).map(\.text) == ["Sehr schön!"])
        await account.signOut()
    }

    // MARK: Trusted contact

    @Test(.timeLimit(.minutes(5))) func trustedContactHasToWait() async throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (anna, ben) = (try await anna(), try await other(folder))
        let person = try await account.findPerson(ben.email)
        _ = try await anna.session.confirm(password: password)
        await #expect(throws: ClientError.NotVerified(accountId: person.accountId)) { try await anna.session.setTrustedContact(accountId: person.accountId, waitDays: 7) }
        try await account.verify(person.accountId, person.safetyCode)
        try await anna.session.setTrustedContact(accountId: person.accountId, waitDays: 7)

        // Nothing before asking, and nothing before the time is over.
        _ = try await ben.session.confirm(password: password)
        await #expect(throws: (any Error).self) { try await ben.session.claimTrustedAccess(accountId: anna.id) }
        #expect(try await ben.session.trustedAccounts().map(\.email) == [anna.email])
        try await ben.session.requestTrustedAccess(accountId: anna.id)
        await #expect(throws: ClientError.Forbidden) { try await ben.session.claimTrustedAccess(accountId: anna.id) }
        let waiting = try #require(try await ben.session.trustedAccounts().first)
        let days = (Double(waiting.availableAt ?? 0) / 1000 - Date.now.timeIntervalSince1970) / 86400
        #expect(days > 6.9 && days <= 7.01)

        // Anna sees it and says no.
        await account.askServer()
        #expect(account.accessRequest?.email == ben.email)
        try await anna.session.rejectTrustedContact()
        await account.askServer()
        #expect(account.accessRequest == nil)
        await #expect(throws: (any Error).self) { try await ben.session.claimTrustedAccess(accountId: anna.id) }
        await #expect(throws: ClientError.Conflict) { try await ben.session.requestTrustedAccess(accountId: anna.id) }

        // A new key without this person takes it away for good.
        let words = try await anna.session.prepareNewRecoveryKey()
        try await anna.session.confirmNewRecoveryKey(words: words, trustedContact: .remove)
        #expect(try await anna.session.account().trustedContact == nil)
        #expect(try await ben.session.trustedAccounts().isEmpty)
        await #expect(throws: (any Error).self) { try await ben.session.claimTrustedAccess(accountId: anna.id) }
        await account.signOut()
    }

    @Test(.timeLimit(.minutes(5)), .enabled(if: environment["SHARING_FOLDER"] != nil)) func trustedContactGetsInAfterTheWaitingTime() async throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (anna, ben) = (try await anna(), try await other(folder))
        let carlaFolder = folder.appending(path: "carla")
        let carla = try await other(carlaFolder)
        for person in [ben, carla] {
            let contact = try await account.findPerson(person.email)
            try await account.verify(contact.accountId, contact.safetyCode)
        }
        _ = try await anna.session.confirm(password: password)
        try await anna.session.setTrustedContact(accountId: ben.id, waitDays: 7)
        // Somebody else means a new key, and only the new one gets it.
        let words = try await anna.session.prepareNewRecoveryKey()
        try await anna.session.confirmNewRecoveryKey(words: words, trustedContact: .replace(accountId: carla.id, waitDays: 7))
        #expect(try await ben.session.trustedAccounts().isEmpty)
        #expect(try await carla.session.trustedAccounts().map(\.email) == [anna.email])
        try await carla.session.requestTrustedAccess(accountId: anna.id)
        _ = try await carla.session.confirm(password: password)
        await #expect(throws: ClientError.Forbidden) { try await carla.session.claimTrustedAccess(accountId: anna.id) }
        #expect(try await browser("elapse", anna.id) == "1")
        #expect(try await carla.session.claimTrustedAccess(accountId: anna.id).recoveryWords == words)

        // The owner learns that it is too late to decline, and a new key locks the contact out.
        await account.askServer()
        #expect(account.accessRequest?.claimedAt != nil)
        await #expect(throws: ClientError.AlreadyClaimed) { try await anna.session.rejectTrustedContact() }
        _ = try await anna.session.confirm(password: password)
        let newWords = try await anna.session.prepareNewRecoveryKey()
        try await anna.session.confirmNewRecoveryKey(words: newWords, trustedContact: .remove)
        await account.askServer()
        #expect(account.accessRequest == nil && newWords != words)
        #expect(try await carla.session.trustedAccounts().isEmpty)

        // The contact can stop as well.
        try await anna.session.setTrustedContact(accountId: carla.id, waitDays: 7)
        #expect(try await carla.session.trustedAccounts().count == 1)
        try await carla.session.resignTrustedAccess(accountId: anna.id)
        #expect(try await anna.session.account().trustedContact == nil)
        await account.signOut()
    }

    // MARK: Sharing by itself

    @Test(.timeLimit(.minutes(5))) func sharesNewPhotosOfAFolder() async throws {
        let folder = folder()
        let title = "Teilen \(UUID().uuidString.prefix(6))"
        func add(_ seeds: [Int]) async throws -> [String] {
            let pictures = seeds.map { ImportSamples.jpeg($0) }
            nonisolated(unsafe) var ids: [String] = []
            try await PHPhotoLibrary.shared().performChanges {
                let found = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
                var change: PHAssetCollectionChangeRequest?
                found.enumerateObjects { collection, _, _ in if collection.localizedTitle == title { change = PHAssetCollectionChangeRequest(for: collection) } }
                let target = change ?? PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                for picture in pictures {
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, data: picture, options: nil)
                    if let asset = request.placeholderForCreatedAsset {
                        ids.append(asset.localIdentifier)
                        target.addAssets([asset] as NSArray)
                    }
                }
            }
            return ids
        }
        let anna = try await anna()
        let old = try await add([901])
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title == %@", title)
        let source = try #require(PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options).firstObject).localIdentifier
        let album = try await account.createAlbum(named: "Von selbst")
        let sharing = AutoSharing.shared
        try await sharing.turnOn(.folders([source]), for: album, withExisting: false)
        func save(_ ids: [String]) async throws {
            for index in 0..<ids.count { try await account.engine.saveNow([try #require(PHAsset.fetchAssets(withLocalIdentifiers: [ids[index]], options: nil).firstObject)], albums: []) }
            await account.reload()
        }
        try await save(old)
        await sharing.run()
        #expect(try await files(anna.session, album).isEmpty)

        let new = try await add([902, 903])
        await sharing.run()
        #expect(try await files(anna.session, album).isEmpty, "not saved yet")
        try await save(new)
        await sharing.run()
        #expect(try await files(anna.session, album).count == 2)

        // What somebody takes out stays out, also after a restart.
        let first = try #require(account.snapshot?.names.saved[new[0]])
        try await anna.session.removeFromAlbum(id: album, fileIds: [first])
        #expect(AutoSharing().rules == sharing.rules)
        await sharing.run()
        #expect(try await files(anna.session, album).count == 1)

        try sharing.turnOff(album)
        #expect(AutoSharing().rules.isEmpty)
        try await save(try await add([904]))
        await sharing.run()
        #expect(try await files(anna.session, album).count == 1)
        try await sharing.turnOn(.folders([source]), for: album, withExisting: true)
        #expect(try await files(anna.session, album).count == 4)
        await account.signOut()
        #expect(sharing.rules.isEmpty && AutoSharing().rules.isEmpty)
        try? FileManager.default.removeItem(at: folder)
    }
}
}
