import SwiftUI
import UniformTypeIdentifiers

/// Opened by the share menu of another app. Knows neither account nor keys, it only puts the files where the app finds them.
@objc(ShareController)
final class ShareController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        let model = ShareModel(providers: providers) { [weak self] isDone in
            guard let context = self?.extensionContext else { return }
            if isDone { context.completeRequest(returningItems: nil) } else { context.cancelRequest(withError: CocoaError(.userCancelled)) }
        }
        let host = UIHostingController(rootView: ShareView(model: model))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        // Swiping it away in the middle of copying would leave half of the files behind.
        isModalInPresentation = true
    }
}

@Observable
final class ShareModel {
    enum Phase: Equatable { case choosing, copying(Int), done(saved: Int, refused: Int), failed(Problem) }
    enum Problem { case full, nothing, notAvailable }

    private(set) var phase = Phase.choosing
    private(set) var choices = ShareBox.Choices()
    private(set) var hasTooMany = false
    let photos: Int
    let videos: Int
    var album: ShareBox.Job.Album?
    @ObservationIgnored private let providers: [NSItemProvider]
    @ObservationIgnored private let close: (Bool) -> Void
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let box = ShareBox()

    init(providers: [NSItemProvider], close: @escaping (Bool) -> Void) {
        let usable = providers.filter { Self.type(of: $0) != nil }
        self.providers = Array(usable.prefix(ShareBox.maximumFiles))
        self.close = close
        hasTooMany = usable.count > ShareBox.maximumFiles
        videos = self.providers.count { Self.type(of: $0)?.conforms(to: .movie) == true }
        photos = self.providers.count - videos
        choices = box?.loadChoices() ?? .init()
        if box == nil { phase = .failed(.notAvailable) } else if self.providers.isEmpty { phase = .failed(.nothing) }
    }

    /// The most original form that is offered.
    private static func type(of provider: NSItemProvider) -> UTType? {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        return types.first { $0.conforms(to: .movie) } ?? types.first { $0.conforms(to: .image) && $0 != .svg }
    }

    func save() {
        guard phase == .choosing, let box else { return }
        phase = .copying(0)
        task = Task {
            var folder: URL?
            var problem: Problem?
            do {
                let place = try box.begin()
                folder = place
                var files: [ShareBox.Job.File] = []
                var refused = 0
                // One after the other, an extension has little memory.
                for (index, provider) in providers.enumerated() {
                    try Task.checkCancellation()
                    do { files.append(try await copy(provider, into: place, box)) } catch ShareBox.Failure.full {
                        throw ShareBox.Failure.full
                    } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
                        throw ShareBox.Failure.full
                    } catch { refused += 1 }
                    phase = .copying(index + 1)
                }
                try Task.checkCancellation()
                guard !files.isEmpty else { throw ShareBox.Failure.unsupported }
                try box.save(ShareBox.Job(album: album, files: files), in: place)
                return phase = .done(saved: files.count, refused: refused)
            } catch is CancellationError {
            } catch ShareBox.Failure.full { problem = .full } catch ShareBox.Failure.unsupported { problem = .nothing } catch { problem = .notAvailable }
            if let folder { box.remove(folder) }
            if let problem { phase = .failed(problem) } else { close(false) }
        }
    }

    private func copy(_ provider: NSItemProvider, into folder: URL, _ box: ShareBox) async throws -> ShareBox.Job.File {
        guard let type = Self.type(of: provider) else { throw ShareBox.Failure.unsupported }
        let name = provider.suggestedName
        return try await withCheckedThrowingContinuation { continuation in
            // The file is gone when this block ends.
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { @Sendable url, error in
                continuation.resume(with: Result {
                    guard let url else { throw error ?? ShareBox.Failure.unsupported }
                    let ending = url.pathExtension.isEmpty ? type.preferredFilenameExtension ?? "" : url.pathExtension
                    return try box.add(url, called: name.map { ($0 as NSString).pathExtension.isEmpty && !ending.isEmpty ? "\($0).\(ending)" : $0 }, to: folder)
                })
            }
        }
    }

    func cancel() {
        if case .copying = phase { task?.cancel() } else { close(false) }
    }

    func finish() { close(true) }
}
