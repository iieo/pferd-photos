import Photos
import Synchronization
import UIKit
import WidgetKit

/// Fills the shelf of the widget for the coming days, or empties it.
nonisolated enum MemoryPictures {
    static let widgetKey = "memoriesInWidget"
    static let overviewKey = "memoriesInOverview"
    private static let days = 14
    @MainActor private static var last: Task<Void, Never>?
    /// Guards the folder. It counts up with every emptying, so that pictures still being prepared stay out.
    private static let turn = Mutex(0)

    /// Everybody sees the home screen, so with a locked app there is nothing on it.
    static var isOn: Bool { (UserDefaults.standard.object(forKey: widgetKey) as? Bool ?? true) && !LockFile.current.isOn }

    static func isOnHomeScreen() async -> Bool {
        await withCheckedContinuation { continuation in
            WidgetCenter.shared.getCurrentConfigurations { result in continuation.resume(returning: (try? result.get())?.isEmpty == false) }
        }
    }

    /// One after the other, two at once would remove each other's pictures.
    @MainActor static func refresh(_ library: PhotoLibrary, isInstalled: @escaping @Sendable () async -> Bool = isOnHomeScreen) async {
        let previous = last
        let task = Task {
            await previous?.value
            await fill(library, isInstalled)
        }
        last = task
        let time = UIApplication.shared.beginBackgroundTask()
        await task.value
        UIApplication.shared.endBackgroundTask(time)
    }

    /// Only when the widget is somewhere on the home screen, nothing is copied just in case.
    private static func fill(_ library: PhotoLibrary, _ isInstalled: () async -> Bool) async {
        let started = turn.withLock { $0 }
        guard isOn, await isInstalled(), await library.timeline != nil else { return empty() }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        var shelf = MemoryShelf()
        shelf.end = calendar.date(byAdding: .day, value: days, to: today) ?? today
        var chosen: [String: PhotoItem] = [:]
        for offset in 0..<days {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
            for (years, range) in Memories.ranges(today: day, years: await library.years(until: day), calendar: calendar) {
                let list = await library.list(.search(SearchQuery(dates: [range], leavesOutArchive: true)))
                let photos = list.items(in: 0..<min(list.count, 200)).filter { !$0.isVideo }
                guard let photo = photos.first(where: \.isFavorite) ?? photos.first else { continue }
                let name = name(of: photo)
                shelf.entries.append(.init(day: day, yearsAgo: years, picture: name))
                chosen[name] = photo
                break
            }
        }
        await write(shelf, chosen, started)
    }

    /// The identifier is not a file name, and nobody else needs to know it.
    private static func start(of id: String) -> String { String(StreamHasher.sum(of: Data(id.utf8)).prefix(32)) }

    private static func name(of photo: PhotoItem) -> String { "\(start(of: photo.id))-\(photo.asset?.modificationDate?.milliseconds ?? 0).jpg" }

    @concurrent
    private static func write(_ shelf: MemoryShelf, _ photos: [String: PhotoItem], _ started: Int) async {
        guard let folder = MemoryShelf.folder else { return }
        let files = FileManager.default
        /// Returns `false` once the folder was emptied in the meantime.
        func change(_ work: () throws -> Void) throws -> Bool {
            try turn.withLock { now in
                if now == started { try work() }
                return now == started
            }
        }
        let before = MemoryShelf.load()
        let kept = Set((try? files.contentsOfDirectory(atPath: folder.path)) ?? [])
        if before == shelf, photos.keys.allSatisfy(kept.contains) { return }
        do {
            guard try change({
                try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                var place = folder
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try place.setResourceValues(values)
            }) else { return }
            var finished = shelf
            for (name, photo) in photos where !kept.contains(name) {
                let side = CGFloat(MemoryShelf.pixels)
                guard let image = await ImageLoader.image(for: photo, pixels: CGSize(width: side, height: side), fill: false), let data = small(image).jpegData(compressionQuality: 0.8) else {
                    finished.entries.removeAll { $0.picture == name }
                    continue
                }
                // Redrawn, so neither place nor camera are in it.
                guard try change({ try data.write(to: folder.appending(path: name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }) else { return }
            }
            guard try change({
                for name in kept where photos[name] == nil && name != "entries.json" { try? files.removeItem(at: folder.appending(path: name)) }
                try save(finished, in: folder)
            }) else { return }
        } catch {
            return empty()
        }
        WidgetCenter.shared.reloadAllTimelines()
    }

    private static func save(_ shelf: MemoryShelf, in folder: URL) throws {
        try JSONEncoder().encode(shelf).write(to: folder.appending(path: "entries.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Takes every picture away at once. The widget then says that it is switched off, or that the app has to be opened.
    static func empty() {
        guard let folder = MemoryShelf.folder else { return }
        let hasChanged = turn.withLock { now in
            now += 1
            let files = FileManager.default
            let content = (try? files.contentsOfDirectory(atPath: folder.path)) ?? []
            if isOn ? content.isEmpty : content == ["entries.json"] && MemoryShelf.load()?.isOff == true { return false }
            try? files.removeItem(at: folder)
            if !isOn {
                try? files.createDirectory(at: folder, withIntermediateDirectories: true)
                try? save(MemoryShelf(isOff: true), in: folder)
            }
            return true
        }
        if hasChanged { WidgetCenter.shared.reloadAllTimelines() }
    }

    /// Photos that were deleted or archived a moment ago. What takes their place comes with the next `refresh`.
    static func remove(_ photos: [PhotoItem]) { remove(ids: photos.map(\.id)) }

    static func remove(ids: some Sequence<String>) {
        guard let folder = MemoryShelf.folder, var shelf = MemoryShelf.load(), !shelf.entries.isEmpty else { return }
        let gone = Set(ids.map(start))
        func isGone(_ name: String) -> Bool { gone.contains(String(name.prefix(32))) }
        let hasChanged = turn.withLock { now in
            guard shelf.entries.contains(where: { isGone($0.picture) }) else { return false }
            now += 1
            shelf.entries.removeAll { isGone($0.picture) }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where isGone(name) { try? FileManager.default.removeItem(at: folder.appending(path: name)) }
            try? save(shelf, in: folder)
            return true
        }
        if hasChanged { WidgetCenter.shared.reloadAllTimelines() }
    }

    private static func small(_ image: UIImage) -> UIImage {
        let scale = min(1, CGFloat(MemoryShelf.pixels) / max(image.size.width * image.scale, image.size.height * image.scale))
        let size = CGSize(width: image.size.width * image.scale * scale, height: image.size.height * image.scale * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }
}
