import Foundation
import UniformTypeIdentifiers
import zlib

nonisolated enum ImportKind: Sendable {
    case photo, video

    init?(name: String) {
        let ending = (name as NSString).pathExtension.lowercased()
        guard !ending.isEmpty, let type = UTType(filenameExtension: ending) else { return nil }
        if type.conforms(to: .image), type != .svg, type != .pdf { self = .photo } else if type.conforms(to: .movie) { self = .video } else { return nil }
    }
}

/// One photo or video of the import, however many albums or archives it is in.
nonisolated struct ImportItem: Sendable, Identifiable {
    enum Location: Sendable {
        case file(URL)
        case archive(Int, ZipFile.Entry)
    }

    /// Size and checksum. The same at the next start, so that finished ones are recognized.
    let id: String
    let location: Location
    let name: String
    let kind: ImportKind
    let size: UInt64
    var details = Sidecar()
    var hasSidecar = false
    var albums: [String] = []
    /// A video with the same name next to this photo, maybe its Live Photo.
    var partner: String?
}

/// Everything that was found, and what does not come along.
nonisolated struct ImportScan: Sendable {
    enum Failure: Error { case nothingFound, tooMany, unreadable }

    /// Photos before videos, so that Live Photos find their second half.
    private(set) var items: [ImportItem] = []
    private(set) var albums: [String] = []
    private(set) var bytes: UInt64 = 0
    /// In the trash of the old app.
    private(set) var trashed: [String] = []
    /// Neither photo nor video.
    private(set) var others: [String] = []
    /// Archives and descriptions that could not be read.
    private(set) var unreadable: [String] = []
    private(set) var archives: [ZipFile] = []

    private struct File {
        let folder: String
        let name: String
        let size: UInt64
        var crc: UInt32?
        let location: ImportItem.Location
    }

    private struct Folder {
        var media: [File] = []
        var notes: [File] = []
        var album: File?
        var isEnte = false
    }

    /// The addresses must already be opened with `startAccessingSecurityScopedResource`.
    @concurrent
    static func make(_ sources: [URL], onProgress: @Sendable (Int) -> Void) async throws -> ImportScan {
        var scan = ImportScan()
        var files: [File] = []
        func add(_ url: URL) throws {
            do {
                let archive = try ZipFile(url)
                let index = scan.archives.count
                scan.archives.append(archive)
                if archive.refused > 0 { scan.unreadable.append("\(url.lastPathComponent) (\(archive.refused))") }
                for path in archive.unreadable {
                    let parts = path.split(separator: "/").map(String.init)
                    guard let name = parts.last, !name.hasPrefix("._"), parts.first != "__MACOSX" else { continue }
                    if ImportKind(name: name) != nil || name.lowercased().hasSuffix(".json") { scan.unreadable.append(name) }
                }
                for entry in archive.entries {
                    let path = entry.path.split(separator: "/").map(String.init)
                    files.append(File(folder: path.dropLast().joined(separator: "/"), name: path.last ?? "", size: entry.size, crc: entry.crc, location: .archive(index, entry)))
                }
            } catch is ZipFile.Failure {
                scan.unreadable.append(url.lastPathComponent)
            }
            guard files.count <= ZipFile.maximumEntries else { throw Failure.tooMany }
        }
        for source in sources {
            try Task.checkCancellation()
            let values = try source.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else { try add(source); continue }
            let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            guard let found = FileManager.default.enumerator(at: source, includingPropertiesForKeys: keys, options: []) else { throw Failure.unreadable }
            let base = source.standardizedFileURL.pathComponents.count
            // The chosen folder may itself be the album.
            while let url = found.nextObject() as? URL {
                try Task.checkCancellation()
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true, values.isRegularFile == true else { continue }
                if url.pathExtension.lowercased() == "zip" { try add(url); continue }
                let path = ([source.lastPathComponent] + url.standardizedFileURL.pathComponents.dropFirst(base)).map(\.precomposedStringWithCanonicalMapping)
                files.append(File(folder: path.dropLast().joined(separator: "/"), name: path.last ?? "", size: UInt64(values.fileSize ?? 0), location: .file(url)))
                guard files.count <= ZipFile.maximumEntries else { throw Failure.tooMany }
                if files.count.isMultiple(of: 100) { onProgress(files.count) }
            }
        }
        onProgress(files.count)
        try scan.arrange(files)
        guard !scan.items.isEmpty || !scan.trashed.isEmpty || !scan.unreadable.isEmpty else { throw Failure.nothingFound }
        return scan
    }

    private mutating func arrange(_ files: [File]) throws {
        var folders: [String: Folder] = [:]
        for file in files {
            if file.name.hasPrefix("._") || file.name == ".DS_Store" || file.folder.hasPrefix("__MACOSX") { continue }
            let ending = (file.name as NSString).pathExtension.lowercased()
            let parent = file.folder.split(separator: "/").map(String.init)
            if ending == "json" {
                if let last = parent.last, last == "metadata" || last == ".meta" {
                    let folder = parent.dropLast().joined(separator: "/")
                    folders[folder, default: Folder()].isEnte = true
                    folders[folder, default: Folder()].notes.append(file)
                } else if ["metadata.json", "metadaten.json"].contains(file.name.lowercased()) || file.name.range(of: #"^(metadata|metadaten)\(\d+\)\.json$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                    folders[file.folder, default: Folder()].album = file
                } else {
                    folders[file.folder, default: Folder()].notes.append(file)
                }
            } else if ImportKind(name: file.name) != nil {
                folders[file.folder, default: Folder()].media.append(file)
            } else if file.size > 0, !["html", "htm", "csv", "txt", "db", "ini"].contains(ending), !file.name.hasPrefix(".") {
                others.append(file.name)
            }
        }

        let shared = Dictionary(grouping: files.filter { ImportKind(name: $0.name) != nil }, by: \.size).filter { $0.value.count > 1 }
        var found: [String: ImportItem] = [:]
        var order: [String] = []
        for path in folders.keys.sorted() {
            guard let folder = folders[path], !folder.media.isEmpty else { continue }
            try Task.checkCancellation()
            let about = folder.album.flatMap(sidecar)
            let album = Self.album(path, folder, about)
            let isTrash = Self.isTrash(path)
            let matcher = Sidecar.Matcher(folder.notes.enumerated().map { ($0.element.name, $0.offset) })
            var read: [Int: Sidecar] = [:]
            var ids: [String: String] = [:]
            for file in folder.media {
                guard let kind = ImportKind(name: file.name) else { continue }
                var details: Sidecar?
                if let index = matcher.index(for: file.name) {
                    details = read[index] ?? sidecar(folder.notes[index])
                    if let details { read[index] = details } else { unreadable.append(folder.notes[index].name) }
                }
                if isTrash || details?.isTrashed == true {
                    trashed.append(file.name)
                    continue
                }
                var file = file
                if file.crc == nil, shared[file.size] != nil { file.crc = Self.checksum(file.location) }
                let id = "\(file.size)-\(file.crc.map { String($0, radix: 16) } ?? "alone")"
                ids[file.name.lowercased()] = id
                var item = found[id] ?? ImportItem(id: id, location: file.location, name: Self.name(file.name, details?.title), kind: kind, size: file.size)
                if found[id] == nil { order.append(id) }
                if let details {
                    item.hasSidecar = true
                    item.details.taken = item.details.taken ?? details.taken
                    item.details.caption = item.details.caption ?? details.caption
                    item.details.place = item.details.place ?? details.place
                    item.details.isFavorite = item.details.isFavorite || details.isFavorite
                    item.details.isArchived = item.details.isArchived || details.isArchived
                }
                if about?.kind == "favorites" { item.details.isFavorite = true }
                if let album, !item.albums.contains(album) { item.albums.append(album) }
                found[id] = item
            }
            for file in folder.media where ImportKind(name: file.name) == .photo {
                let stem = Sidecar.Matcher.split(file.name.lowercased()).stem
                guard let id = ids[file.name.lowercased()], found[id]?.partner == nil else { continue }
                found[id]?.partner = [".mov", ".mp4"].lazy.compactMap { ids[stem + $0] }.first
            }
        }
        let all = order.compactMap { found[$0] }
        items = all.filter { $0.kind == .photo } + all.filter { $0.kind == .video }
        albums = Set(items.flatMap(\.albums)).sorted()
        bytes = BackupFiles.sum(items.map(\.size))
    }

    private func sidecar(_ file: File) -> Sidecar? {
        guard file.size <= UInt64(Sidecar.maximumBytes) else { return nil }
        switch file.location {
        case .file(let url): return (try? ImportFiles.read(url)).flatMap(Sidecar.init)
        case .archive(let index, let entry): return (try? archives[index].data(of: entry, maximum: Sidecar.maximumBytes)).flatMap(Sidecar.init)
        }
    }

    /// The folders Google makes for every year are not albums, nor are the ones for everything left over.
    private static func album(_ path: String, _ folder: Folder, _ about: Sidecar?) -> String? {
        guard folder.album != nil || folder.isEnte || !folder.notes.isEmpty, let name = path.split(separator: "/").last.map(String.init) else { return nil }
        if name.range(of: #"^(photos from|fotos von|fotos aus|fotos de|photos de|foto dal|foto's uit) \d{4}$"#, options: [.regularExpression, .caseInsensitive]) != nil { return nil }
        if ["archive", "archiv", "failed videos"].contains(name.lowercased()) { return nil }
        if let kind = about?.kind, ["favorites", "uncategorized"].contains(kind) { return nil }
        // Google gives albums without a name folders like "Untitled(3)".
        return about.map(\.title) ?? name
    }

    private static func isTrash(_ path: String) -> Bool {
        path.lowercased().split(separator: "/").contains { ["trash", "papierkorb", "bin"].contains($0) }
    }

    /// Google shortens file names. The full one is in the description.
    private static func name(_ file: String, _ title: String?) -> String {
        guard let title, ZipFile.isSafe(title), !title.contains("/"), title.utf8.count <= 250 else { return file }
        let (one, other) = (Sidecar.Matcher.split(file), Sidecar.Matcher.split(title))
        return one.ending.lowercased() == other.ending.lowercased() && one.stem.count >= 40 && other.stem.hasPrefix(one.stem.prefix(40)) ? title : file
    }

    private static func checksum(_ location: ImportItem.Location) -> UInt32? {
        guard case .file(let url) = location, let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        var sum = crc32(0, nil, 0)
        while let data = try? file.read(upToCount: 1 << 20), !data.isEmpty {
            sum = data.withUnsafeBytes { crc32(sum, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }
        }
        return UInt32(sum)
    }
}
