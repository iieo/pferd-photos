import SwiftUI

@main
struct PhotosApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var library = PhotoLibrary()

    /// A widget can be added while the app is in the background, so coming back counts too.
    private struct WidgetReason: Hashable {
        let revision: Int
        let phase: ScenePhase
    }

    init() { AppLock.shared.watch() }

    var body: some Scene {
        WindowGroup {
            // What runs besides the screens, such as the backup, does not wait for the key.
            Group { if AppLock.shared.wasOpened { RootView() } else { Theme.background.ignoresSafeArea() } }
                .environment(library)
                .environment(Account.shared)
                .environment(Account.shared.engine)
                .tint(Theme.ink)
                .foregroundStyle(Theme.ink)
                .environment(PhotoIndex.shared)
                .task { Account.shared.connect(to: library); PhotoIndex.shared.connect(to: library); FaceIndex.shared.connect(to: library) }
                .onChange(of: library.revision) { Account.shared.libraryChanged(); PhotoIndex.shared.wake(); FaceIndex.shared.wake() }
                .task(id: WidgetReason(revision: library.revision, phase: scenePhase)) {
                    guard scenePhase != .inactive else { return }
                    if scenePhase == .active { try? await Task.sleep(for: .seconds(3)) }
                    if !Task.isCancelled { await MemoryPictures.refresh(library) }
                }
        }
        .onChange(of: scenePhase, initial: true) {
            switch scenePhase {
            case .active: Account.shared.appBecameActive(); PhotoIndex.shared.appBecameActive(); FaceIndex.shared.appBecameActive(); Task { await Notices.shared.appWasUsed() }
            case .background: Account.shared.appWentToBackground(); PhotoIndex.shared.appWentToBackground(); FaceIndex.shared.appWentToBackground(); Task { await Notices.shared.appWasUsed() }
            default: break
            }
        }
    }
}
