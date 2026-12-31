import Observation
import PhotoClient
import Photos
import UIKit

/// Something about the safety of the account that is only reported once, so it stays until the person has read it.
enum AccountNotice: String {
    case newKeyIsValid, oldKeyIsValid, keyReplacedElsewhere, checkWords, historyMissing
}

/// The optional account for the backup. Without one the app only shows the photos of this device.
@Observable
final class Account {
    static let shared = Account()

    enum Phase {
        case signedOut, opening, open
        /// The server does not accept the session anymore. What is stored here stays readable.
        case ended
        /// Something on this device keeps the account from opening, see `openingProblem`. Nothing is lost.
        case failed
    }

    private(set) var phase = Phase.signedOut
    private(set) var openingProblem: (any Error)?
    private(set) var snapshot: BackupSnapshot?
    private(set) var lastSync: Date?
    private(set) var syncProblem: ClientError?
    private(set) var email = ""
    private(set) var serverURL = ""
    private(set) var isRecoveryChecked = UserDefaults.standard.bool(forKey: BackupSettings.recoveryKey)
    private(set) var notices = (UserDefaults.standard.stringArray(forKey: BackupSettings.noticesKey) ?? []).compactMap(AccountNotice.init)
    /// Own albums for which the server shows people the owner never added, or an older state.
    private(set) var tamperedAlbums: [String] = []
    /// Photos that guests of a link have sent and nobody has looked at.
    private(set) var inbox: [InboxFile] = []
    /// The trusted contact, when it has asked for access to this account.
    private(set) var accessRequest: TrustedContactInfo?
    private(set) var news = SyncNews.load()
    /// Albums whose owner has no room for more comments of this account.
    private(set) var unsentAlbums: Set<String> = []
    /// Own names for people, by account.
    private(set) var names: [String: String] = [:]
    /// Photos and albums the server had and does not send anymore, although nobody has deleted them.
    private(set) var missing: (files: Int, albums: Int) = (0, 0)
    /// Photos that were taken out of shared albums, because they could tell a place.
    private(set) var leftOutCount = UserDefaults.standard.integer(forKey: BackupSettings.leftOutKey)
    let engine = BackupEngine()

    @ObservationIgnored private(set) var session: PhotoSession?
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var isSigningIn = false
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private weak var library: PhotoLibrary?
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var asksForRecoveryKey = true
    @ObservationIgnored private var lastQuestion = Date.distantPast

    init() { engine.account = self }

    var isSignedIn: Bool { phase != .signedOut }
    /// What this device stored is damaged, trying again would not help.
    var needsNewSignIn: Bool {
        switch openingProblem as? ClientError {
        case .DatabaseDamaged, .InvalidInput: true
        default: false
        }
    }
    /// Pages that ask the server make sense.
    var isUsable: Bool { phase == .open || phase == .opening }
    /// Tells accounts apart, also on different servers.
    var owner: String? { session.map { "\($0.serverUrl()) \($0.accountId())" } }

    func connect(to library: PhotoLibrary) {
        self.library = library
        library.use(snapshot)
    }

    // MARK: Opening

    static func configuration(server: String) throws -> ClientConfig {
        try BackupFiles.prepare()
        #if DEBUG
        let allowsHTTP = true
        #else
        let allowsHTTP = false
        #endif
        let version = Bundle.main.appVersion
        return ClientConfig(
            serverUrl: server, dataDir: BackupFiles.data.path, cacheDir: BackupFiles.cache.path,
            deviceName: UIDevice.current.name, appVersion: version, allowHttp: allowsHTTP)
    }

    func start() {
        guard opening == nil, !isSigningIn, phase == .signedOut || phase == .failed else { return }
        // The keychain outlives a deleted app. A new installation starts without the old sign-in.
        guard BackupFiles.exists else { return Keychain.delete() }
        do {
            guard let secret = try Keychain.read() else { return }
            phase = .opening
            opening = Task {
                do {
                    let configuration = try Self.configuration(server: "")
                    use(try await PhotoSession.resume(config: configuration, keychainSecret: secret))
                } catch {
                    fail(error)
                }
                opening = nil
            }
        } catch {
            // Before the first unlock after a restart this is normal, and the next start of the app tries again.
            if UIApplication.shared.isProtectedDataAvailable { fail(error) }
        }
    }

    private func fail(_ error: any Error) {
        if case ClientError.Unauthorized = error { phase = .ended } else { (phase, openingProblem) = (.failed, error) }
    }

    func openSession() async -> PhotoSession? {
        if session == nil { start() }
        await opening?.value
        return session
    }

    private func use(_ session: PhotoSession, as phase: Phase = .open) {
        // Without its list and queue, what the app has noted about uploads is not true anymore.
        if !session.keptLocalData() { BackupFiles.removeNotes() }
        self.session = session
        (email, serverURL) = (session.email(), session.serverUrl())
        (self.phase, openingProblem) = (phase, nil)
        ImportRun.shared.accountChanged()
        asksForRecoveryKey = true
        engine.use(session)
        Task {
            try? await session.setCacheLimit(bytes: 512 << 20)
            await reload()
            if isActive, self.phase == .open { startLoop() }
        }
    }

    /// Takes over a new sign-in. `isRecoveryChecked` is false for a new account until the words were asked for.
    func adopt(_ session: PhotoSession, isRecoveryChecked: Bool) async throws {
        loop?.cancel()
        do { try Keychain.save(try await session.keychainSecret()) } catch {
            try? await session.close()
            throw error
        }
        // The same account goes on where it was. For any other, nothing that was remembered is true.
        if !session.keptLocalData() || !isSignedIn {
            engine.use(nil)
            reset()
            setRecoveryChecked(isRecoveryChecked)
        }
        isSigningIn = false
        use(session)
    }

    /// Both sessions would use the same files, so the old one is closed while somebody signs in again. Nothing is deleted.
    /// Afterwards either `adopt` or `reopen` follows.
    func closeForSignIn() async {
        guard !isSigningIn else { return }
        // Opening it also brings the data of older versions up to date, without that they would not be recognized.
        if session == nil { start() }
        await opening?.value
        guard isSignedIn else { return }
        isSigningIn = true
        await stopEverything()
        try? await session?.close()
        session = nil
    }

    /// Whether something is still on its way to the account so far and would not arrive with this one.
    func leavesUploads(for email: String?, server: String) async -> Bool {
        guard let session = await openSession() else { return false }
        func place(_ address: String) -> String { address.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        if let email, email.lowercased() == session.email().lowercased(), place(server) == place(session.serverUrl()) { return false }
        guard let waiting = try? await session.uploads() else { return true }
        return !waiting.isEmpty || !engine.unsaved.isEmpty
    }

    /// The sign-in did not work, so everything is as it was before.
    func reopen() async {
        guard isSigningIn else { return }
        isSigningIn = false
        guard phase != .failed else { return start() }
        do {
            guard let secret = try Keychain.read() else { return }
            use(try await PhotoSession.resume(config: try Self.configuration(server: ""), keychainSecret: secret), as: phase)
        } catch { fail(error) }
    }

    /// After a change of the password the server gives out a new token.
    func keepSession() async throws {
        guard let session else { return }
        try Keychain.save(try await session.keychainSecret())
    }

    func setRecoveryChecked(_ isChecked: Bool) {
        isRecoveryChecked = isChecked
        UserDefaults.standard.set(isChecked, forKey: BackupSettings.recoveryKey)
    }

    /// Returns whether the server knows about it. The photos in the library stay.
    @discardableResult
    func signOut() async -> Bool {
        let old = session
        await stopEverything()
        let isKnown = (try? await old?.signOut()) ?? false
        forget()
        return isKnown
    }

    func deleteAccount() async throws {
        guard let session else { throw ClientError.Unauthorized }
        try await session.deleteAccount()
        await stopEverything()
        forget()
    }

    private func stopEverything() async {
        loop?.cancel()
        await ImportRun.shared.stopForAccount()
        engine.use(nil)
        BackgroundWork.cancel()
        await BackgroundUploads.shared.cancelAll()
    }

    private func forget() {
        Keychain.delete()
        session = nil
        BackupFiles.removeAll()
        reset()
        (phase, openingProblem, isSigningIn) = (.signedOut, nil, false)
        ImportRun.shared.accountChanged()
    }

    /// Everything that is only true for one account.
    private func reset() {
        MemoryPictures.empty()
        BackupSettings.forget()
        engine.use(nil)
        (snapshot, lastSync, syncProblem, email, serverURL, isRecoveryChecked) = (nil, nil, nil, "", "", false)
        (notices, tamperedAlbums, inbox, accessRequest, leftOutCount, lastQuestion) = ([], [], [], nil, 0, .distantPast)
        (names, unsentAlbums, news) = ([:], [], SyncNews())
        missing = (0, 0)
        AutoSharing.shared.forget()
        FaceIndex.shared.forget()
        TelevisionStore.shared.forget()
        Notices.shared.forget()
        ShareIntake.shared.forgetAccount()
        library?.use(nil)
    }

    func sessionEnded() {
        loop?.cancel()
        phase = .ended
    }

    // MARK: Notices

    private func add(_ notice: AccountNotice) {
        guard !notices.contains(notice) else { return }
        notices.append(notice)
        UserDefaults.standard.set(notices.map(\.rawValue), forKey: BackupSettings.noticesKey)
    }

    func dismiss(_ notice: AccountNotice) {
        notices.removeAll { $0 == notice }
        UserDefaults.standard.set(notices.map(\.rawValue), forKey: BackupSettings.noticesKey)
    }

    /// Finds out after an interrupted change which words are valid, now or with the next sync.
    func checkRecoveryKey() {
        asksForRecoveryKey = true
        syncSoon()
    }

    func askRecoveryKeyState() async throws {
        guard let session else { throw ClientError.Unauthorized }
        let state = try await session.recoveryKeyState()
        asksForRecoveryKey = false
        switch state {
        case .settled: break
        case .newIsValid: add(.newKeyIsValid)
        case .oldIsValid: add(.oldKeyIsValid)
        case .replacedElsewhere: add(.keyReplacedElsewhere)
        case .checkWords: add(.checkWords)
        }
    }

    // MARK: Sync

    func appBecameActive() {
        guard !isActive else { return }
        isActive = true
        lastQuestion = .distantPast
        if session == nil { start() }
        Task {
            await engine.appBecameActive()
            if session != nil, phase == .open { startLoop() }
        }
    }

    func appWentToBackground() {
        guard isActive else { return }
        isActive = false
        loop?.cancel()
        BackgroundWork.schedule()
        guard session != nil else { return }
        var time = UIBackgroundTaskIdentifier.invalid
        func end() {
            UIApplication.shared.endBackgroundTask(time)
            time = .invalid
        }
        time = UIApplication.shared.beginBackgroundTask { MainActor.assumeIsolated { end() } }
        Task {
            await engine.appWentToBackground()
            end()
        }
    }

    private func startLoop() {
        loop?.cancel()
        loop = Task { [weak self] in
            var wait = 2.0
            while !Task.isCancelled {
                guard let self, let session = self.session else { return }
                await self.syncOnce()
                guard self.phase == .open else { return }
                if self.syncProblem == nil {
                    wait = 2
                    // Own uploads are changes too, so a running backup must not lead to a sync per photo.
                    try? await Task.sleep(for: .seconds(self.engine.status == .running ? 8 : 1))
                    while !Task.isCancelled {
                        guard let hasNews = try? await session.waitForChanges() else { break }
                        if hasNews { break }
                    }
                } else {
                    wait = min(wait * 2, 60)
                    if case .RateLimited(let seconds, _) = self.syncProblem { wait = max(wait, Double(min(seconds, 3600))) }
                    try? await Task.sleep(for: .seconds(wait))
                }
            }
        }
    }

    func syncSoon() {
        guard isActive, phase == .open, session != nil else { return }
        startLoop()
    }

    /// The only way to compare with the server. It says some things just once, so no result may get lost.
    @discardableResult
    func sync(_ session: PhotoSession) async throws -> SyncSummary {
        let result = try await session.sync()
        guard self.session === session else { return result }
        (lastSync, syncProblem) = (.now, nil)
        if tamperedAlbums != result.tamperedAlbumIds { tamperedAlbums = result.tamperedAlbumIds }
        if unsentAlbums != Set(result.unsentAlbumIds) { unsentAlbums = Set(result.unsentAlbumIds) }
        let gone = (Int(result.missingFiles), Int(result.missingAlbums))
        if missing != gone { missing = gone }
        if result.isHistoryMissing { add(.historyMissing) }
        if !result.leftOutFileIds.isEmpty { setLeftOut(leftOutCount + result.leftOutFileIds.count) }
        var news = news
        news.lost.add(result.lostFiles, result.lostAlbums)
        news.returned.add(result.returnedFiles, result.returnedAlbums)
        if news != self.news { setNews(news) }
        return result
    }

    /// Kept until somebody has read it, also over a restart.
    func setNews(_ new: SyncNews) {
        news = new
        new.save()
    }

    func syncOnce() async {
        guard let session else { return }
        do {
            let result = try await sync(session)
            guard self.session === session else { return }
            if asksForRecoveryKey { try? await askRecoveryKeyState() }
            if result.changed || snapshot == nil { await reload() }
            // Neither is part of the changes the server reports.
            if Date.now.timeIntervalSince(lastQuestion) > 300 { await askServer() }
            await AutoSharing.shared.run()
            _ = await EditSwaps.run(session)
            await engine.matchFavorites()
            engine.wake()
        } catch ClientError.Unauthorized {
            if self.session === session { sessionEnded() }
        } catch is CancellationError {
        } catch ClientError.Closed {
        } catch ClientError.RateLimited(_, true) {
            // Only this has to wait, the next round gets it.
        } catch {
            if self.session === session, !Task.isCancelled { syncProblem = error as? ClientError ?? .Conflict }
        }
    }

    /// After a change was cut off by a sign-out, the menu offers to sign in again.
    func checkSignIn(after error: any Error) {
        switch error {
        case ClientError.Unauthorized, ClientError.NotChangedSignedOut: syncSoon()
        default: break
        }
    }

    /// What only the server knows: photos of guests, and whether somebody wants access.
    func askServer() async {
        guard let session else { return }
        lastQuestion = .now
        if let files = try? await session.inbox(), self.session === session { inbox = files }
        if let info = try? await session.account(), self.session === session {
            accessRequest = info.trustedContact?.requestedAt == nil ? nil : info.trustedContact
        }
    }

    func dropFromInbox(_ file: InboxFile) { inbox.removeAll { $0.id == file.id } }

    func setLeftOut(_ count: Int) {
        leftOutCount = count
        UserDefaults.standard.set(count, forKey: BackupSettings.leftOutKey)
    }

    /// The person has accepted that they are gone. What is still on this device is saved again.
    func forgetMissing() async throws {
        try await signedIn().forgetMissing()
        missing = (0, 0)
        await changed()
        engine.wake()
    }

    /// New photos, edits and hearts of this device.
    func libraryChanged() {
        engine.wake()
        Task { await engine.matchFavorites() }
    }

    /// Reads the local database again and shows the result.
    func reload() async {
        guard let session, let new = try? await BackupSnapshot.load(session), self.session === session else { return }
        let names = await Self.names(session)
        guard self.session === session else { return }
        if self.names != names { self.names = names }
        snapshot = new
        library?.use(new)
    }

    nonisolated static func photos(of source: PhotoSource) async -> [BackupPhoto] {
        let scope: TimelineScope
        switch source {
        case .archive: scope = .archive
        case .trash: scope = .trash
        case .backupAlbum(let id): scope = .album(albumId: id)
        case .backupStack(let id): scope = .stack(stackId: id)
        default: return []
        }
        guard let session = await shared.session, let photos = try? await BackupSnapshot.photos(session, scope) else { return [] }
        // Sorted like the photo library, the list turns albums around itself.
        return photos.sorted { $0.date > $1.date }
    }

    // MARK: Photos

    func signedIn() throws -> PhotoSession {
        guard let session else { throw ClientError.Unauthorized }
        return session
    }

    /// The file that belongs to a photo, no matter where it is shown from. `nil` while it is not saved.
    func fileID(_ item: PhotoItem) -> String? {
        switch item {
        case .backup(let photo): photo.fileID
        case .device(let asset): snapshot?.names.saved[asset.localIdentifier]
        }
    }

    /// Everything the backup has of these photos of this device, also when only a part of one arrived.
    func files(of assets: [PHAsset]) -> [String] {
        guard let saved = snapshot?.names.saved else { return [] }
        return assets.map(\.localIdentifier).flatMap { id in ([id] + AssetPart.allCases.map { $0.name(of: id) }).compactMap { saved[$0] } }
    }

    /// Whether all files of these photos are in the backup, in the version this device has now. In doubt they are not.
    func hasEverything(of assets: [PHAsset]) async -> Bool {
        guard let session, phase == .open, let safe = (try? await session.safeToRemoveLocalIds()).map(Set.init) else { return false }
        for asset in assets { guard !Task.isCancelled, await engine.isComplete(asset, safe: safe) else { return false } }
        return true
    }

    func wholeStacks(_ files: [String]) -> [String] {
        Array(Set(files.flatMap { snapshot?.wholeStack(ofFile: $0) ?? [$0] }))
    }

    func setFavorite(_ files: [String], _ isOn: Bool) async throws {
        try await signedIn().setFavorite(fileIds: files, isFavorite: isOn)
        // Before the next sync, so that the heart is not taken for a change of another device.
        if isOn { snapshot?.favorites.formUnion(files) } else { snapshot?.favorites.subtract(files) }
        await changed()
    }

    func setArchived(_ files: [String], _ isOn: Bool) async throws {
        try await signedIn().setArchived(fileIds: wholeStacks(files), isArchived: isOn)
        await changed()
    }

    /// Into the trash of the backup, for 30 days. Nothing happens to the photo library.
    func trash(_ files: [String]) async throws {
        try await signedIn().trash(fileIds: wholeStacks(files))
        await changed()
    }

    /// Returns how many stay in the trash because the same photo was saved again meanwhile.
    func restore(_ files: [String]) async throws -> Int {
        let kept = try await signedIn().restoreFromTrash(fileIds: files)
        await changed()
        return kept.count
    }

    func deleteForever(_ files: [String]) async throws {
        try await signedIn().deleteForever(fileIds: files)
        await changed()
    }

    func emptyTrash() async throws {
        try await signedIn().emptyTrash()
        await changed()
    }

    func createAlbum(named name: String) async throws -> String {
        let id = try await signedIn().createAlbum(name: name)
        await changed()
        return id
    }

    func renameAlbum(_ id: String, to name: String) async throws {
        try await signedIn().editAlbum(id: id, edit: AlbumEdit(name: name))
        await changed()
    }

    func deleteAlbum(_ id: String) async throws {
        try await signedIn().deleteAlbum(id: id)
        await changed()
    }

    struct AddResult {
        /// `later` while the album is on hold.
        var added = Added.now
        /// Files that could tell a place. They stay out of an album that others see.
        var leftOut = 0
    }

    /// Photos that are not saved yet are saved first.
    @discardableResult
    func add(_ items: [PhotoItem], toAlbum id: String) async throws -> AddResult {
        let session = try signedIn()
        let files = items.compactMap(fileID)
        var result = AddResult(added: snapshot?.albums.first { $0.id == id }?.hold == nil ? .now : .later)
        if !files.isEmpty {
            do { result.added = try await session.addToAlbum(id: id, fileIds: files, leaveOutUnsafe: false) } catch ClientError.LocationNotRemoved(let count) {
                result.leftOut = Int(count)
                result.added = try await session.addToAlbum(id: id, fileIds: files, leaveOutUnsafe: true)
            }
        }
        let unsaved = items.filter { fileID($0) == nil }.compactMap(\.asset)
        if !unsaved.isEmpty {
            do { try await engine.saveNow(unsaved, albums: [id]) } catch ClientError.LocationNotRemoved(let count) { result.leftOut += Int(count) }
        }
        await changed()
        return result
    }

    /// Replaces what the server says about the album by what this device knows.
    func restoreAlbum(_ id: String) async throws {
        try await signedIn().restoreAlbum(albumId: id)
        await changed()
    }

    func remove(_ items: [PhotoItem], fromAlbum id: String) async throws {
        try await signedIn().removeFromAlbum(id: id, fileIds: items.compactMap(fileID))
        await changed()
    }

    func setDate(_ date: Date, of photo: BackupPhoto) async throws {
        let session = try signedIn()
        let offset = try await session.file(id: photo.fileID).tzOffsetMin
        try await session.editFiles(fileIds: [photo.fileID], edit: FileEdit(takenAt: TakenAt(takenAt: date.milliseconds, tzOffsetMin: offset)))
        await changed()
    }

    /// Saves a photo again whose backup was deleted. Only when the person asks for it.
    func restoreBackup(of asset: PHAsset) async throws {
        if let file = snapshot?.names.gone[asset.localIdentifier], snapshot?.trashed.contains(file) == true {
            _ = try await restore(wholeStacks([file]))
        } else {
            try await engine.saveNow([asset], albums: [])
            await changed()
        }
    }

    func changed() async {
        await reload()
        syncSoon()
    }
}
