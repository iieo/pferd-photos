import BackgroundTasks
import PhotoClient
import UIKit

/// Encrypted parts that the system sends while the app is not running.
nonisolated final class BackgroundUploads: NSObject, URLSessionDataDelegate, Sendable {
    static let shared = BackgroundUploads()

    @MainActor private static var onFinished: (() -> Void)?
    @MainActor private static let session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: "\(Bundle.main.bundleIdentifier ?? "app").uploads")
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        // A slow connection may need this long for one part, like in the client.
        configuration.timeoutIntervalForRequest = 15 * 60
        configuration.timeoutIntervalForResource = 48 * 60 * 60
        return URLSession(configuration: configuration, delegate: shared, delegateQueue: nil)
    }()

    /// Creating the session again connects it with what was sent before the app was ended.
    @MainActor func connect(onFinished: (() -> Void)? = nil) {
        if let onFinished { Self.onFinished = onFinished }
        _ = Self.session
    }

    @MainActor func send(_ parts: [BackgroundPart], usesCellular: Bool) {
        for part in parts {
            guard let url = URL(string: part.url) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = part.method
            request.allowsExpensiveNetworkAccess = usesCellular
            request.allowsConstrainedNetworkAccess = false
            for header in part.headers { request.setValue(header.value, forHTTPHeaderField: header.name) }
            let task = Self.session.uploadTask(with: request, fromFile: URL(filePath: part.path))
            task.taskDescription = part.partId
            task.countOfBytesClientExpectsToSend = Int64(clamping: part.size)
            task.resume()
        }
    }

    @MainActor func cancelAll() async {
        for task in await Self.session.allTasks { task.cancel() }
    }

    /// A redirect could lead the session token to another address.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let part = task.taskDescription else { return }
        let hasArrived = error == nil && (200..<300).contains((task.response as? HTTPURLResponse)?.statusCode ?? 0)
        Task { @MainActor in
            try? await Account.shared.openSession()?.reportBackgroundPart(partId: part, succeeded: hasArrived)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            _ = await Account.shared.openSession()
            await Account.shared.engine.finishParts()
            Self.onFinished?()
            Self.onFinished = nil
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BackgroundWork.register()
        BackgroundUploads.shared.connect()
        Account.shared.start()
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        BackgroundUploads.shared.connect(onFinished: completionHandler)
    }
}

enum BackgroundWork {
    private static var name: String { Bundle.main.bundleIdentifier ?? "app" }
    private static var backup: String { "\(name).backup" }
    private static var refresh: String { "\(name).refresh" }

    static func register() {
        for identifier in [backup, refresh] {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
                nonisolated(unsafe) let task = task
                MainActor.assumeIsolated { run(task) }
            }
        }
    }

    static func schedule() {
        let savesPhotos = Account.shared.isSignedIn && Account.shared.engine.settings.isOn
        guard savesPhotos || PhotoIndex.shared.isOn && !PhotoIndex.shared.isFinished else { return }
        let resumesAt = Account.shared.engine.resumesAt
        let long = BGProcessingTaskRequest(identifier: backup)
        long.requiresNetworkConnectivity = savesPhotos
        long.requiresExternalPower = true
        long.earliestBeginDate = resumesAt
        if !savesPhotos { return (try? BGTaskScheduler.shared.submit(long)) ?? () }
        let short = BGAppRefreshTaskRequest(identifier: refresh)
        short.earliestBeginDate = max(.now + 60 * 60, resumesAt ?? .distantPast)
        for request in [long, short] { try? BGTaskScheduler.shared.submit(request) }
    }

    static func cancel() { BGTaskScheduler.shared.cancelAllTaskRequests() }

    private static func run(_ task: BGTask) {
        schedule()
        let isLong = task is BGProcessingTask
        let work = Task {
            if await Account.shared.openSession() != nil {
                await Account.shared.syncOnce()
                await Account.shared.engine.runInBackground()
            }
            if isLong, !Task.isCancelled { await PhotoIndex.shared.runInBackground() }
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = {
            Task { @MainActor in
                PhotoIndex.shared.appWentToBackground()
                await Account.shared.engine.appWentToBackground()
                work.cancel()
            }
        }
    }
}
