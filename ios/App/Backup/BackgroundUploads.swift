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

    @MainActor var isSending: Bool { get async { await !Self.session.allTasks.isEmpty } }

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
            await Account.shared.engine.saveInBackground(until: .now + .seconds(22))
            BackgroundWork.schedule()
            Self.onFinished?()
            Self.onFinished = nil
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BackgroundWork.register()
        BackgroundUploads.shared.connect()
        Notices.shared.listen()
        Account.shared.start()
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        BackgroundUploads.shared.connect(onFinished: completionHandler)
    }
}

/// Asks the system to start the app from time to time. When that happens is up to the system.
enum BackgroundWork {
    private static var name: String { Bundle.main.bundleIdentifier ?? "app" }
    /// Minutes, but only while charging.
    private static var backup: String { "\(name).backup" }
    /// Minutes, also on battery. The system rarely agrees to that.
    private static var catchUp: String { "\(name).catchup" }
    /// About half a minute, at times when the person usually opens the app.
    private static var refresh: String { "\(name).refresh" }

    static func register() {
        for identifier in [backup, catchUp, refresh] {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
                nonisolated(unsafe) let task = task
                MainActor.assumeIsolated { run(task) }
            }
        }
    }

    static func schedule() {
        let savesPhotos = Account.shared.isSignedIn && Account.shared.engine.settings.isOn
        let looksForNews = Notices.shared.isOn
        guard savesPhotos || looksForNews || PhotoIndex.shared.isOn && !PhotoIndex.shared.isFinished else { return }
        // Before that the server takes nothing.
        let resumesAt = Account.shared.engine.resumesAt ?? .distantPast
        let long = BGProcessingTaskRequest(identifier: backup)
        long.requiresNetworkConnectivity = savesPhotos
        long.requiresExternalPower = true
        long.earliestBeginDate = resumesAt
        var requests: [BGTaskRequest] = [long]
        if savesPhotos {
            let onBattery = BGProcessingTaskRequest(identifier: catchUp)
            onBattery.requiresNetworkConnectivity = true
            onBattery.earliestBeginDate = max(.now + 2 * 60 * 60, resumesAt)
            let short = BGAppRefreshTaskRequest(identifier: refresh)
            short.earliestBeginDate = max(.now + 15 * 60, resumesAt)
            requests += [onBattery, short]
        }
        if looksForNews, !savesPhotos {
            let short = BGAppRefreshTaskRequest(identifier: refresh)
            short.earliestBeginDate = .now + 60 * 60
            requests.append(short)
        }
        for request in requests { try? BGTaskScheduler.shared.submit(request) }
    }

    static func cancel() { BGTaskScheduler.shared.cancelAllTaskRequests() }

    private final class Time { var isOver = false }

    private static func run(_ task: BGTask) {
        let end = task is BGAppRefreshTask ? ContinuousClock.now + .seconds(25) : nil
        let isCharging = task.identifier == backup
        let time = Time()
        schedule()
        task.expirationHandler = {
            Task { @MainActor in
                time.isOver = true
                PhotoIndex.shared.appWentToBackground()
                FaceIndex.shared.appWentToBackground()
                Account.shared.engine.stopInBackground()
            }
        }
        Task {
            if end == nil { await ShareIntake.shared.run() }
            if await Account.shared.openSession() != nil {
                await limited(to: .seconds(end == nil ? 60 : 6)) { await Account.shared.syncOnce() }
                if !time.isOver { await limited(to: .seconds(end == nil ? 60 : 4)) { await Notices.shared.look() } }
                if !time.isOver { await Account.shared.engine.saveInBackground(until: end) }
                if !time.isOver { await Notices.shared.backupChanged() }
            }
            if isCharging, !time.isOver { await PhotoIndex.shared.runInBackground() }
            if isCharging, !time.isOver { await FaceIndex.shared.runInBackground() }
            task.setTaskCompleted(success: !time.isOver)
        }
    }

    /// A slow server must not use up the time for the photos. The work itself goes on.
    private static func limited(to time: Duration, _ work: @escaping @MainActor () async -> Void) async {
        let limit = Task { try? await Task.sleep(for: time) }
        Task { await work(); limit.cancel() }
        await limit.value
    }
}
