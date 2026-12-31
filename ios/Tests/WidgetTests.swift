import Foundation
import Photos
import Testing
@testable import PhotosApp

extension SharedStateTests {
@Suite(.serialized, .enabled(if: PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized))
struct WidgetTests {
    private var folder: URL { get throws { try #require(MemoryShelf.folder) } }
    private func files() throws -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()) ?? [] }

    private nonisolated func setIsOn(_ isOn: Bool?) { UserDefaults.standard.set(isOn, forKey: MemoryPictures.widgetKey) }

    private func library() async throws -> PhotoLibrary {
        let calendar = Calendar.current
        let day = try #require(calendar.date(byAdding: .year, value: -1, to: calendar.startOfDay(for: .now) + 43200))
        let range = calendar.startOfDay(for: day)..<calendar.startOfDay(for: day) + 86400
        if PhotoSource.search(SearchQuery(dates: [range])).fetch().count == 0 {
            let picture = ImportSamples.jpeg(7)
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: picture, options: nil)
                request.creationDate = day
            }
        }
        let library = PhotoLibrary()
        for _ in 0..<100 where library.timeline == nil { try await Task.sleep(for: .milliseconds(100)) }
        // The app itself looks at its library once more after a change.
        try await Task.sleep(for: .seconds(5))
        return library
    }

    @Test(.timeLimit(.minutes(2))) func forgetsPicturesAtOnce() async throws {
        let before = UserDefaults.standard.object(forKey: MemoryPictures.widgetKey) as? Bool
        defer { setIsOn(before); MemoryPictures.empty() }
        let library = try await library()
        setIsOn(true)
        MemoryPictures.empty()
        #expect(try files().isEmpty)

        func fill() async throws -> MemoryShelf.Entry {
            await MemoryPictures.refresh(library) { true }
            let shelf = try #require(MemoryShelf.load())
            let entry = try #require(shelf.entries.first)
            #expect(Calendar.current.isDateInToday(entry.day) && !shelf.isOff)
            #expect(try files().contains(entry.picture))
            return entry
        }
        // Switched off: nothing but the note about it, and it stays like that for a widget that reads it after a restart.
        _ = try await fill()
        setIsOn(false)
        MemoryPictures.empty()
        #expect(try files() == ["entries.json"] && MemoryShelf.load() == MemoryShelf(isOff: true))
        await MemoryPictures.refresh(library) { true }
        #expect(try files() == ["entries.json"] && MemoryShelf.load() == MemoryShelf(isOff: true))

        // Switched off while pictures are still being prepared.
        setIsOn(true)
        MemoryPictures.empty()
        let filling = Task { await MemoryPictures.refresh(library) { setIsOn(false); MemoryPictures.empty(); setIsOn(true); return true } }
        await filling.value
        #expect(try !files().contains { $0.hasSuffix("jpg") })

        // The widget was taken off the home screen.
        _ = try await fill()
        await MemoryPictures.refresh(library) { false }
        #expect(try files().isEmpty)

        // Deleted or archived.
        let entry = try await fill()
        let day = try #require(Calendar.current.date(byAdding: .year, value: -entry.yearsAgo, to: entry.day))
        let source = PhotoSource.search(SearchQuery(dates: [day..<day + 86400], leavesOutArchive: true))
        let photos = await library.list(source)
        #expect(photos.count > 0)
        MemoryPictures.remove(photos.items(in: 0..<photos.count))
        #expect(try !files().contains(entry.picture))
        #expect(MemoryShelf.load()?.entries.contains { $0.picture == entry.picture } == false)
        var snapshot = BackupSnapshot()
        for photo in photos.items(in: 0..<photos.count) { snapshot.names.saved[photo.id] = photo.id }
        snapshot.archived = Set(snapshot.names.saved.values)
        library.use(snapshot)
        #expect(await library.list(source).count == 0)
        try await Task.sleep(for: .seconds(1))
        await MemoryPictures.refresh(library) { true }
        #expect(MemoryShelf.load()?.entries.contains { $0.day == entry.day && $0.yearsAgo == entry.yearsAgo } == false)

        // Signing out and deleting the account end in the same place.
        library.use(BackupSnapshot())
        try await Task.sleep(for: .seconds(1))
        _ = try await fill()
        await Account.shared.signOut()
        #expect(try files().isEmpty)
    }
}
}
