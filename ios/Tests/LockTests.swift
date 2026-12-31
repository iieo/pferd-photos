import Foundation
import Testing
@testable import PhotosApp

struct LockTests {
    @Test func staysClosedWhenTheFileCannotBeRead() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let place = folder.appending(path: "Lock.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(LockFile.load(from: place) == LockFile())

        let file = LockFile(isOn: true, minutes: 5, albums: ["a": .init(title: "Privat", isBackup: true, photos: ["backup:1"])])
        try file.save(to: place)
        #expect(LockFile.load(from: place) == file)

        try Data("kaputt".utf8).write(to: place)
        let broken = LockFile.load(from: place)
        #expect(broken.isOn && broken.isUnreadable)
    }

    @Test func hidesAPhotoOnThisDeviceAndInTheBackup() {
        var snapshot = BackupSnapshot()
        snapshot.names.saved = ["here": "1", "here#video": "2", "other": "3"]
        snapshot.stacks = ["s": ["1", "4"], "t": ["3", "5"]]
        #expect(LockedPhotos.both(files: ["4"], snapshot) == ["backup:1", "backup:4", "here"])
        #expect(LockedPhotos.both(files: ["2"], snapshot) == ["backup:2", "here"])
    }

    @Test @MainActor func anOldScreenDoesNotCloseTheAlbumForANewOne() async {
        let id = UUID().uuidString
        #expect(!LockedAlbums.shared.hasOpen)
        var first: OpenAlbum? = OpenAlbum(id)
        LockedAlbums.shared.closeAll()
        #expect(!LockedAlbums.shared.hasOpen)
        var second: OpenAlbum? = OpenAlbum(id)
        withExtendedLifetime(first) {}
        first = nil
        #expect(LockedAlbums.shared.hasOpen)
        LockedAlbums.shared.wasLeft()
        #expect(AppLock.shared.needsKey)
        withExtendedLifetime(second) {}
        second = nil
        #expect(!LockedAlbums.shared.hasOpen && !AppLock.shared.needsKey)
    }
}
