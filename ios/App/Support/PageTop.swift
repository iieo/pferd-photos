import SwiftUI

extension View {
    /// The same heading as on the pages of a panel, for a screen in a navigation. The bar of the system stays away.
    /// While selecting, the photos show their own line in its place, as tall as `height` says.
    func pageTop(_ title: LocalizedStringKey, isSelecting: Bool = false, height: Binding<CGFloat> = .constant(0), back: (() -> Void)? = nil, @ViewBuilder buttons: () -> some View = { EmptyView() }) -> some View {
        modifier(PageTop(title: title, isSelecting: isSelecting, height: height, back: back, buttons: buttons()))
    }
}

private struct PageTop<Buttons: View>: ViewModifier {
    let title: LocalizedStringKey
    let isSelecting: Bool
    @Binding var height: CGFloat
    let back: (() -> Void)?
    let buttons: Buttons
    @Environment(\.dismiss) private var dismiss
    /// When the screen is the first one of a panel.
    @Environment(PanelControl.self) private var panel: PanelControl?

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            if !isSelecting {
                HStack(spacing: 0) {
                    PageHeader(title: title, back: goBack)
                    buttons
                }
                .buttonStyle(.plain)
                .padding(.trailing, 4)
                .frame(minHeight: 60)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("page-top")
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .toolbar(.hidden, for: .navigationBar)
        .background(SwipeBack(isHeld: isSelecting))
        .accessibilityAction(.escape) { if !isSelecting { goBack() } }
    }

    private func goBack() { if let back { back() } else if let panel { panel.close() } else { dismiss() } }
}

/// Without its bar the system also takes away the swipe from the left edge.
private struct SwipeBack: UIViewRepresentable {
    let isHeld: Bool

    final class Gate: NSObject, UIGestureRecognizerDelegate {
        weak var navigation: UINavigationController?
        var isHeld = false

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let navigation else { return false }
            return !isHeld && navigation.viewControllers.count > 1 && navigation.transitionCoordinator == nil
        }

        /// Otherwise a list or the map would already have started to move.
        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { other is UIPanGestureRecognizer }
    }

    final class Finder: UIView {
        /// Lives as long as the navigation, the gesture itself does not keep it.
        private static var key: UInt8 = 0
        var isHeld = false { didSet { if isHeld != oldValue { attach() } } }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }

        private func attach() {
            guard window != nil, let navigation else { return }
            let gate = objc_getAssociatedObject(navigation, &Self.key) as? Gate ?? Gate()
            objc_setAssociatedObject(navigation, &Self.key, gate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            (gate.navigation, gate.isHeld) = (navigation, isHeld)
            navigation.interactivePopGestureRecognizer?.delegate = gate
            navigation.interactivePopGestureRecognizer?.isEnabled = true
            if #available(iOS 26, *) { navigation.interactiveContentPopGestureRecognizer?.isEnabled = !isHeld }
        }

        private var navigation: UINavigationController? {
            var responder: UIResponder? = self
            while let current = responder {
                if let found = (current as? UIViewController)?.navigationController { return found }
                responder = current.next
            }
            return nil
        }
    }

    func makeUIView(context: Context) -> Finder {
        let view = Finder()
        view.isUserInteractionEnabled = false
        view.isHeld = isHeld
        return view
    }

    func updateUIView(_ view: Finder, context: Context) { view.isHeld = isHeld }
}
