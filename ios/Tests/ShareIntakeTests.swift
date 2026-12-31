import Foundation
import Photos
@testable import PhotosApp
import Testing
import UIKit

@Suite struct ShareBoxTests {
    private let place = URL.temporaryDirectory.appending(path: "sharebox-\(UUID().uuidString)", directoryHint: .isDirectory)

    private func file(_ data: Data, _ name: String = "bild.jpg") throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name)
        try data.write(to: url)
        return url
    }

    private func picture() throws -> Data {
        try #require(UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48)).image { UIColor.systemTeal.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 64, height: 48)) }.jpegData(compressionQuality: 0.9))
    }

    @Test func thereAndBack() throws {
        let box = ShareBox(folder: place)
        defer { box.removeAll() }
        let folder = try box.begin()
        let one = try box.add(file(Data([1, 2, 3])), called: "../../Böse/../Urlaub.JPG", to: folder)
        #expect(one.name == "Urlaub.JPG")
        #expect(box.waiting().isEmpty)
        let job = ShareBox.Job(album: .init(id: "a", title: "Album", isBackup: true), files: [one])
        try box.save(job, in: folder)
        let waiting = try #require(box.waiting().first)
        #expect(waiting.job.files == [one] && waiting.job.album == job.album)
        #expect(try Data(contentsOf: #require(ShareBox.url(of: one, in: waiting.folder))) == Data([1, 2, 3]))
        #expect(try place.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        box.remove(waiting.folder)
        #expect(box.waiting().isEmpty && box.waitingBytes == 0)
    }

    @Test func unfinishedOnesGoAfterAnHour() throws {
        let box = ShareBox(folder: place)
        defer { box.removeAll() }
        let folder = try box.begin()
        #expect(box.waiting().isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(box.waiting(now: .now.addingTimeInterval(3700)).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func nothingOutsideTheFolderIsRead() throws {
        let box = ShareBox(folder: place)
        defer { box.removeAll() }
        let folder = try box.begin(), secret = try file(Data([9]), "secret")
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "link.jpg"), withDestinationURL: secret)
        for name in ["../../secret", "/etc/hosts", "link.jpg", "", ".", "..", "fehlt.jpg"] { #expect(ShareBox.url(of: .init(file: name, name: "x"), in: folder) == nil, "\(name)") }
        #expect(throws: ShareBox.Failure.self) { try box.add(folder, called: nil, to: folder) }
        #expect(throws: ShareBox.Failure.self) { try box.add(file(Data()), called: nil, to: folder) }
    }

    @Test(arguments: [("a/b/c.jpg", "c.jpg"), ("..", "Foto"), ("", "Foto"), ("a\u{202E}gpj.exe", "agpj.exe"), ("zeile\n1.png", "zeile1.png"), ("C:\\x\\y.heic", "y.heic"), (".hidden.jpg", "hidden.jpg")])
    func namesAreCleaned(_ name: String, _ clean: String) { #expect(ShareBox.clean(name) == clean) }

    @Test func longNamesAreCut() {
        let name = ShareBox.clean(String(repeating: "ä", count: 500) + ".jpg")
        #expect(name.utf8.count <= 200 && name.hasSuffix(".jpg"))
    }

    @Test func choicesComeAndGo() throws {
        let box = ShareBox(folder: place)
        defer { box.removeAll() }
        let choices = ShareBox.Choices(albums: [.init(id: "1", title: "Urlaub", isBackup: false)])
        try box.save(choices)
        #expect(box.loadChoices() == choices)
        try box.save(ShareBox.Choices())
        #expect(box.loadChoices() == ShareBox.Choices())
        #expect(!FileManager.default.fileExists(atPath: place.appending(path: "albums.json").path))
    }

    @Test func onlyTheContentCounts() async throws {
        #expect(await SharedFile.kind(of: try file(picture(), "film.mov")) == .init(isVideo: false, type: .jpeg))
        #expect(await SharedFile.kind(of: try file(Data("<html>".utf8))) == nil)
        #expect(await SharedFile.kind(of: try file(Data((0..<5000).map { UInt8($0 % 251) }), "film.mp4")) == nil)
        #expect(await SharedFile.kind(of: try file(Data(picture().prefix(300)))) == nil)
        #expect(SharedFile.name("film.mov", .jpeg) == "film.jpeg")
        #expect(SharedFile.name("Bild 1.5", .jpeg) == "Bild 1.5.jpeg")
        #expect(SharedFile.name("bild.JPG", .jpeg) == "bild.JPG")
    }
}

extension SharedStateTests {
    @Suite struct ShareIntakeTests {
        @Test(.enabled(if: PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized)) func takesOverOnceAndRefusesTheBroken() async throws {
            let box = ShareBox(folder: URL.temporaryDirectory.appending(path: "intake-\(UUID().uuidString)", directoryHint: .isDirectory))
            defer { box.removeAll() }
            // A picture nobody has yet, otherwise a second run would find it.
            let image = UIGraphicsImageRenderer(size: CGSize(width: 90, height: 60)).image { context in
                for column in 0..<9 { UIColor(hue: .random(in: 0...1), saturation: 1, brightness: 1, alpha: 1).setFill(); context.fill(CGRect(x: column * 10, y: 0, width: 10, height: 60)) }
            }
            let source = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).jpg")
            try #require(image.jpegData(compressionQuality: 0.95)).write(to: source)
            let broken = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).jpg")
            try Data("kein Bild".utf8).write(to: broken)

            func share() throws {
                let folder = try box.begin()
                try box.save(ShareBox.Job(files: [box.add(source, called: "Geteilt.jpg", to: folder), box.add(broken, called: nil, to: folder)]), in: folder)
            }
            let intake = ShareIntake(box: box)
            try share()
            await intake.run()
            #expect(intake.report == .init(added: 1, refused: 1))
            #expect(box.waiting().isEmpty && box.waitingBytes == 0)
            intake.seen()
            try share()
            await intake.run()
            #expect(intake.report == .init(existing: 1, refused: 1))
        }

        @Test func signingOutKeepsTheFilesButNotTheAlbum() throws {
            let box = ShareBox(folder: URL.temporaryDirectory.appending(path: "intake-\(UUID().uuidString)", directoryHint: .isDirectory))
            defer { box.removeAll() }
            let folder = try box.begin()
            try box.save(ShareBox.Job(album: .init(id: "1", title: "Geheim", isBackup: true), files: [.init(file: "a.jpg", name: "a.jpg")]), in: folder)
            try box.save(ShareBox.Choices(albums: [.init(id: "1", title: "Geheim", isBackup: true)]))
            ShareIntake(box: box).forgetAccount()
            #expect(box.loadChoices().albums.isEmpty)
            let job = try #require(box.waiting().first?.job)
            #expect(job.album == nil && job.files.count == 1)
        }
    }
}
