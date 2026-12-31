import AVFoundation
import ImageIO
import Observation
import PhotoClient
import Photos
import SwiftUI
import UniformTypeIdentifiers

/// Takes over what was shared from other apps: into the photo library, from there into the backup like every new photo,
/// and into the chosen album.
@Observable
final class ShareIntake {
    static let shared = ShareIntake()

    struct Report: Equatable {
        var added = 0
        /// Already in the library, not added a second time.
        var existing = 0
        var refused = 0
        /// Its album is gone or takes nothing from here anymore. The photos are in the library.
        var missingAlbums: Set<String> = []
        /// What waits for room or for access to the photos.
        var isStuck: Obstacle?
        /// Of the files for a shared album, because they could tell a place.
        var leftOut = 0
        enum Obstacle { case deviceFull, noAccess }
        var isEmpty: Bool { self == Report() }
        var hasProblem: Bool { refused > 0 || !missingAlbums.isEmpty || isStuck != nil || leftOut > 0 }
    }

    private(set) var report: Report?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let box: ShareBox?

    init(box: ShareBox? = ShareBox()) { self.box = box }

    func seen() { report = nil }

    func run() async {
        if let task { return await task.value }
        guard let box else { return }
        let new = Task {
            let time = UIApplication.shared.beginBackgroundTask()
            await takeOver(box)
            UIApplication.shared.endBackgroundTask(time)
        }
        task = new
        await new.value
        task = nil
    }

    private func takeOver(_ box: ShareBox) async {
        let waiting = await Self.waiting(box)
        guard !waiting.isEmpty else { return }
        var report = report ?? Report()
        report.isStuck = nil
        defer { self.report = report.isEmpty ? nil : report }
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard access == .authorized || access == .limited else { return report.isStuck = .noAccess }
        for (folder, waitingJob) in waiting {
            var job = waitingJob
            for index in job.files.indices where job.files[index].asset == nil {
                do {
                    switch try await SharedFile.add(job.files[index], in: folder) {
                    case .added(let id): job.files[index].asset = id; report.added += 1
                    case .existing(let id): job.files[index].asset = id; report.existing += 1
                    }
                    // Written down at once, or a crash would bring the photo a second time.
                    try box.save(job, in: folder)
                    if let url = ShareBox.url(of: job.files[index], in: folder) { try? FileManager.default.removeItem(at: url) }
                } catch SharedFile.Failure.unusable {
                    report.refused += 1
                    if let url = ShareBox.url(of: job.files[index], in: folder) { try? FileManager.default.removeItem(at: url) }
                } catch {
                    // The next file would fail as well. Everything stays where it is until the next time.
                    let code = (error as? PHPhotosError)?.code
                    report.isStuck = code == .accessUserDenied || code == .accessRestricted ? .noAccess : .deviceFull
                    return
                }
            }
            if await finish(job, &report) { box.remove(folder) }
        }
    }

    /// Returns `false` when the album has to be tried again later.
    private func finish(_ job: ShareBox.Job, _ report: inout Report) async -> Bool {
        let assets = PhotoSource.items(ids: job.files.compactMap(\.asset)).fetch().allObjects
        guard let album = job.album, !assets.isEmpty else { return true }
        do {
            if album.isBackup {
                guard Account.shared.isSignedIn else { throw LibraryError.albumMissing }
                guard await Account.shared.openSession() != nil else { return false }
                if Account.shared.snapshot == nil { await Account.shared.reload() }
                guard let snapshot = Account.shared.snapshot else { return false }
                guard snapshot.albums.contains(where: { $0.id == album.id && $0.canAdd }) else { throw LibraryError.albumMissing }
                report.leftOut += try await Account.shared.add(assets.map(PhotoItem.device), toAlbum: album.id).leftOut
            } else { try await LibraryEdits.add(assets, toAlbum: album.id) }
            return true
        } catch ClientError.Network, ClientError.RateLimited, ClientError.Unauthorized, ClientError.Closed {
            return false
        } catch {
            report.missingAlbums.insert(album.title)
            return true
        }
    }

    @concurrent
    private nonisolated static func waiting(_ box: ShareBox) async -> [(folder: URL, job: ShareBox.Job)] { box.waiting() }

    // MARK: Albums for the extension

    /// Names of locked albums never leave the app, and with the app lock no name at all does.
    func offer(_ albums: [Album]) {
        guard let box else { return }
        if AppLock.shared.isOn { return (try? box.save(ShareBox.Choices(areHidden: true))) ?? () }
        let open = albums.filter { $0.canAdd && $0.hold == nil && !LockedAlbums.shared.isLocked($0.id) }
        try? box.save(ShareBox.Choices(albums: open.map { .init(id: $0.id, title: $0.title, isBackup: $0.isBackup, isShared: $0.isShared) }))
    }

    /// After signing out nothing here may name an album of the account. Files that still wait go to "Fotos".
    func forgetAccount() {
        guard let box else { return }
        box.removeChoices()
        for (folder, waitingJob) in box.waiting() where waitingJob.album?.isBackup == true {
            var job = waitingJob
            job.album = nil
            try? box.save(job, in: folder)
        }
        SharedSums.forget()
    }
}

/// One file from another app. Only its content decides what it is.
nonisolated enum SharedFile {
    enum Added: Equatable { case added(String), existing(String) }
    enum Failure: Error { case unusable }

    struct Kind: Equatable {
        let isVideo: Bool
        let type: UTType
    }

    /// More would not fit into the memory of a phone when somebody opens it.
    private static let maximumPixels = 400_000_000

    @concurrent
    static func add(_ file: ShareBox.Job.File, in folder: URL) async throws -> Added {
        guard let url = ShareBox.url(of: file, in: folder), let kind = await kind(of: url) else { throw Failure.unusable }
        let importKind = kind.isVideo ? ImportKind.video : .photo
        let facts = await ImportFacts.read(url, importKind)
        guard let sum = try? ImportWorker.checksum(url) else { throw Failure.unusable }
        if let known = SharedSums.asset(for: sum), PhotoSource.items(ids: [known]).fetch().count == 1 { return .existing(known) }
        if let asset = try await ImportWorker.existing(url, importKind, [facts.date].compactMap(\.self)) { return .existing(asset.localIdentifier) }
        let name = name(file.name, kind.type)
        let created = Created()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = name
                options.uniformTypeIdentifier = kind.type.identifier
                request.addResource(with: kind.isVideo ? .video : .photo, fileURL: url, options: options)
                // The library reads neither from every format.
                if let date = facts.date { request.creationDate = date }
                if let place = facts.place { request.location = CLLocation(latitude: place.latitude, longitude: place.longitude) }
                created.id = request.placeholderForCreatedAsset?.localIdentifier
            }
        } catch let error as PHPhotosError where [.notEnoughSpace, .accessUserDenied, .accessRestricted].contains(error.code) {
            throw error
        } catch { throw Failure.unusable }
        guard let id = created.id else { throw Failure.unusable }
        SharedSums.remember(sum, id)
        return .added(id)
    }

    /// Written once in the change block, read after it has ended.
    private final class Created: @unchecked Sendable { var id: String? }

    /// Really decodes something, a name or a header can claim anything.
    static func kind(of url: URL) async -> Kind? {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil), let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String), type.conforms(to: .image) {
            let index = CGImageSourceGetPrimaryImageIndex(source)
            guard let fields = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = fields[kCGImagePropertyPixelWidth] as? Int, let height = fields[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0, width <= maximumPixels / height,
                  CGImageSourceCreateThumbnailAtIndex(source, index, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary) != nil,
                  CGImageSourceGetStatusAtIndex(source, index) == .statusComplete else { return nil }
            return Kind(isVideo: false, type: type)
        }
        // References to other files or addresses in a film are not followed.
        let film = AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        guard let track = try? await film.loadTracks(withMediaType: .video).first, let size = try? await track.load(.naturalSize), size.width > 0, size.height > 0,
              (try? await film.load(.isPlayable)) == true else { return nil }
        let named = UTType(filenameExtension: url.pathExtension)
        return Kind(isVideo: true, type: named?.conforms(to: .movie) == true ? named! : .mpeg4Movie)
    }

    /// With an ending that fits the content.
    static func name(_ name: String, _ type: UTType) -> String {
        let clean = ShareBox.clean(name)
        if let named = UTType(filenameExtension: (clean as NSString).pathExtension), named == type || named.conforms(to: type) || type.conforms(to: named) { return clean }
        let stem = UTType(filenameExtension: (clean as NSString).pathExtension)?.isDeclared == true ? (clean as NSString).deletingPathExtension : clean
        return type.preferredFilenameExtension.map { "\(stem).\($0)" } ?? stem
    }
}

/// Checksums of files that came this way, for those without a date the library could be asked for.
nonisolated enum SharedSums {
    private static let url = URL.applicationSupportDirectory.appending(path: "shared-files.json")
    private static let maximum = 2000

    private struct Entry: Codable {
        let sum: String
        let asset: String
    }

    private static func load() -> [Entry] { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? [] }

    static func asset(for sum: String) -> String? { load().last { $0.sum == sum }?.asset }

    static func remember(_ sum: String, _ asset: String) {
        let entries = (load() + [Entry(sum: sum, asset: asset)]).suffix(maximum)
        guard let data = try? JSONEncoder().encode(Array(entries)) else { return }
        try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
    }

    static func forget() { try? FileManager.default.removeItem(at: url) }
}

/// Runs the intake whenever the app is opened and says what came of it.
private struct SharedFiles: ViewModifier {
    @Environment(PhotoLibrary.self) private var library
    @Environment(\.scenePhase) private var scenePhase
    @State private var intake = ShareIntake.shared
    @State private var actions = PhotoActions()
    @State private var problem: ShareIntake.Report?

    func body(content: Content) -> some View {
        content
            .task(id: "\(scenePhase == .active) \(library.canRead)") {
                guard scenePhase == .active else { return }
                await intake.run()
            }
            .task(id: "\(library.revision) \(AppLock.shared.isOn) \(LockedAlbums.shared.photos.count)") {
                guard library.timeline != nil else { return }
                await LockedAlbums.shared.ready()
                if !Task.isCancelled { intake.offer(library.albums) }
            }
            .task(id: ReportKey(report: intake.report, isActive: scenePhase == .active)) { await show() }
            .alert("Aus anderen Apps", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }), presenting: problem) { _ in Button("OK", role: .cancel) {} } message: { Text(Self.text($0)) }
            .photoActions(actions)
    }

    private struct ReportKey: Equatable {
        let report: ShareIntake.Report?
        let isActive: Bool
    }

    private func show() async {
        guard let report = intake.report, scenePhase == .active else { return }
        await AppLock.shared.whenOpen()
        guard !Task.isCancelled else { return }
        intake.seen()
        if report.hasProblem { return problem = report }
        actions.show(report.added > 0 ? String(localized: "\(report.added) geteilte Dateien gesichert") : String(localized: "Diese Dateien waren schon da"))
    }

    static func text(_ report: ShareIntake.Report) -> String {
        var lines: [String] = []
        if report.added > 0 { lines.append(String(localized: "\(report.added) Dateien sind jetzt unter „Fotos“.")) }
        if report.refused > 0 { lines.append(String(localized: "\(report.refused) Dateien waren beschädigt oder kein Foto und kein Video. Sie wurden nicht gesichert.")) }
        if !report.missingAlbums.isEmpty { lines.append(String(localized: "In „\(report.missingAlbums.sorted().formatted())“ ließ sich nichts legen. Die Dateien sind unter „Fotos“.")) }
        if report.leftOut > 0 { lines.append(String(localized: "Bei \(report.leftOut) Dateien ließ sich der Aufnahmeort nicht sicher entfernen. Sie kommen nicht in das geteilte Album.")) }
        switch report.isStuck {
        case .deviceFull: lines.append(String(localized: "Der Rest wartet, weil auf diesem Gerät zu wenig Speicher frei ist."))
        case .noAccess: lines.append(String(localized: "Geteilte Dateien warten, bis du der App in den Einstellungen Zugriff auf deine Fotos gibst."))
        case nil: break
        }
        return lines.joined(separator: "\n")
    }
}

extension View {
    func takesSharedFiles() -> some View { modifier(SharedFiles()) }
}
