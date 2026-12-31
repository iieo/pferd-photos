import SwiftUI
import UIKit

/// A window of its own, because only that is also above alerts, players and the sheets of the system.
final class LockCurtain {
    private let window: UIWindow
    private weak var former: UIWindow?
    private weak var scene: UIWindowScene?
    private var covered: [UIWindow] = []

    init(_ scene: UIWindowScene) {
        self.scene = scene
        window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = UIColor(Theme.background)
        let screen = UIHostingController(rootView: LockScreen())
        screen.view.backgroundColor = UIColor(Theme.background)
        screen.view.accessibilityViewIsModal = true
        window.rootViewController = screen
        window.isHidden = true
    }

    func fall(isClosed: Bool) {
        let others = (scene?.windows ?? []).filter { $0 !== window }
        if window.isHidden {
            window.isHidden = false
            window.layoutIfNeeded()
        }
        guard isClosed, !window.isKeyWindow else { return }
        former = others.first(where: \.isKeyWindow) ?? former
        former?.endEditing(true)
        for other in others where !other.accessibilityElementsHidden {
            other.accessibilityElementsHidden = true
            covered.append(other)
        }
        window.makeKey()
        UIAccessibility.post(notification: .screenChanged, argument: window)
    }

    func lift() {
        guard !window.isHidden else { return }
        window.isHidden = true
        covered.forEach { $0.accessibilityElementsHidden = false }
        covered = []
        guard let former else { return }
        former.makeKey()
        self.former = nil
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }
}

private struct LockScreen: View {
    private var lock: AppLock { .shared }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "lock").font(.system(size: 30, weight: .medium)).accessibilityHidden(true)
                if lock.needsKey {
                    Text(lock.isLocked ? "Gesperrt" : "Album gesperrt").font(.brand(26, .bold, relativeTo: .title)).accessibilityAddTraits(.isHeader)
                    if lock.hasLostLocks {
                        Text("Welche Alben gesperrt waren, lässt sich auf diesem Gerät nicht mehr lesen. Das kommt vor, wenn es aus einem Backup wiederhergestellt wurde. Öffnest du die App, sind die Fotos aus diesen Alben wieder überall zu sehen. Du kannst die Alben danach neu sperren.")
                            .font(.brand(16)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                            .accessibilityIdentifier("lost-locks")
                    }
                    if let problem = lock.problem {
                        Text(problem).font(.brand(16)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                    }
                    Button(lock.hasLostLocks ? "Ohne diese Sperren öffnen" : "Entsperren") { Task { await lock.open() } }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(lock.isAsking)
                        .accessibilityIdentifier("unlock")
                    if !lock.isLocked {
                        Button { Task { await lock.leaveAlbums() } } label: { Text("Album schließen").font(.brand(16, .semibold)).frame(minWidth: 88, minHeight: 44).contentShape(.rect) }
                            .buttonStyle(.plain)
                            .disabled(lock.isAsking)
                            .accessibilityIdentifier("leave-album")
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 420)
            .frame(maxWidth: .infinity)
            .containerRelativeFrame(.vertical, alignment: .center)
        }
        .defaultScrollAnchor(.center)
        .scrollBounceBehavior(.basedOnSize)
        .background(Theme.background.ignoresSafeArea())
        .foregroundStyle(Theme.ink)
        .tint(Theme.ink)
    }
}
