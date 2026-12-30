import SwiftUI
import UIKit

extension EnvironmentValues {
    @Entry var isSidebarOpen = false
}

/// What was typed or shown and is not kept anywhere. It must not get lost by a careless swipe.
struct HoldsSidebar: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

extension View {
    /// Closing then needs the button.
    func holdsSidebar(_ holds: Bool) -> some View { transformPreference(HoldsSidebar.self) { $0 = $0 || holds } }

    /// A panel from the right edge over the whole height. The rest stays visible, but dimmed.
    func sidebar(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> some View) -> some View {
        accessibilityHidden(isPresented.wrappedValue)
            .fullScreenCover(isPresented: isPresented) { Sidebar(isPresented: isPresented, content: content) }
            // The panel moves on its own, not the whole screen.
            .transaction(value: isPresented.wrappedValue) { $0.disablesAnimations = true }
            .environment(\.isSidebarOpen, isPresented.wrappedValue)
    }
}

@Observable
final class SidebarControl {
    fileprivate(set) var isHeld = false
    fileprivate(set) var width: CGFloat = 380
    fileprivate(set) var isOpen = false
    /// How far a finger has pulled it.
    fileprivate(set) var pulled: CGFloat = 0
    fileprivate(set) var isPulling = false
    @ObservationIgnored fileprivate var remove: () -> Void = {}

    fileprivate var animation: Animation { UIAccessibility.isReduceMotionEnabled ? .easeOut(duration: 0.2) : .snappy(duration: 0.3) }

    func close() {
        guard isOpen else { return }
        withAnimation(animation, completionCriteria: .logicallyComplete) { isOpen = false } completion: { self.remove() }
    }

    fileprivate func closeCarefully() { if !isHeld { close() } }

    fileprivate func pull(_ distance: CGFloat) {
        isPulling = true
        pulled = isHeld ? min(24, max(0, distance) * 0.15) : max(0, distance)
    }

    fileprivate func letGo(speed: CGFloat) {
        isPulling = false
        if !isHeld, pulled > width * 0.35 || speed > 600 { close() } else { withAnimation(animation) { pulled = 0 } }
    }
}

private struct Sidebar<Content: View>: View {
    @Binding var isPresented: Bool
    @ViewBuilder let content: () -> Content
    @State private var control = SidebarControl()
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        GeometryReader { space in
            let whole = space.size.width + space.safeAreaInsets.leading + space.safeAreaInsets.trailing
            let width = typeSize.isAccessibilitySize ? whole : min(380, whole * 0.86)
            let away = control.isOpen ? control.pulled : reducesMotion ? control.pulled : width
            ZStack(alignment: .trailing) {
                Color.black
                    .opacity(control.isOpen ? 0.45 * (1 - min(1, control.pulled / width)) : 0)
                    .ignoresSafeArea()
                    .onTapGesture { control.closeCarefully() }
                    .accessibilityHidden(true)
                content()
                    .frame(width: min(space.size.width, width - space.safeAreaInsets.trailing))
                    .frame(maxHeight: .infinity, alignment: .top)
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isModal)
                    .accessibilityIdentifier("sidebar")
                    .background {
                        Theme.background
                            .overlay(alignment: .leading) { Theme.line.frame(width: 1) }
                            .ignoresSafeArea()
                    }
                    .offset(x: away)
                    .opacity(control.isOpen || !reducesMotion ? 1 : 0)
            }
            .onChange(of: width, initial: true) { control.width = width }
        }
        .background { EscapeKey { control.closeCarefully() } }
        .accessibilityAction(.escape) { control.closeCarefully() }
        .onPreferenceChange(HoldsSidebar.self) { holds in Task { @MainActor in control.isHeld = holds } }
        .interactiveDismissDisabled(control.isHeld)
        .presentationBackground(.clear)
        .environment(control)
        .foregroundStyle(Theme.ink)
        .tint(Theme.ink)
        .onAppear {
            control.remove = {
                var silent = Transaction()
                silent.disablesAnimations = true
                withTransaction(silent) { isPresented = false }
            }
            withAnimation(control.animation) { control.isOpen = true }
        }
    }
}

/// One page of the panel, with a heading and always from the top to the bottom.
struct SidebarPage<Content: View>: View {
    let title: LocalizedStringKey
    /// Changes with the content, so that every page starts at its top.
    let page: AnyHashable
    var back: (() -> Void)?
    /// Whether going back loses nothing that was typed.
    var keepsEntries = false
    @ViewBuilder var content: Content
    @Environment(SidebarControl.self) private var control
    @State private var room: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: title, back: back) { control.close() }
            ScrollView {
                content
                    .frame(maxWidth: .infinity, minHeight: max(0, room - 8), alignment: .topLeading)
                    .padding(.bottom, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDisabled(control.isPulling)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { room = $0 }
            .id(page)
        }
        .contentShape(.rect)
        .gesture(SidebarPan(control: control, back: back, keepsEntries: keepsEntries))
        .onChange(of: page) { AccessibilityNotification.ScreenChanged().post() }
    }
}

/// To the right: closes the panel, or goes back when it starts at the left edge of a page further in.
private struct SidebarPan: UIGestureRecognizerRepresentable {
    let control: SidebarControl
    let back: (() -> Void)?
    let keepsEntries: Bool

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var goesBack = false

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let way = pan.translation(in: pan.view)
            return way.x > 0 && way.x > abs(way.y) * 1.3
        }

        /// Switches, fields and choices keep their own movements.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view {
                if current is UIControl || current is UITextView { return false }
                view = current.superview
            }
            return true
        }

        /// Otherwise a list would already have started to scroll.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { other.view is UIScrollView }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        guard let view = pan.view else { return }
        let way = pan.translation(in: view).x
        switch pan.state {
        case .began:
            let start = pan.location(in: view).x - way - (view.bounds.width - control.width)
            context.coordinator.goesBack = back != nil && start < 32
            if !context.coordinator.goesBack { control.pull(way) }
        case .changed:
            if !context.coordinator.goesBack { control.pull(way) }
        case .ended:
            let speed = pan.velocity(in: view).x
            if !context.coordinator.goesBack { control.letGo(speed: speed) } else if keepsEntries || !control.isHeld, way > 60 || speed > 400 { back?() }
        case .cancelled, .failed:
            if !context.coordinator.goesBack { control.letGo(speed: 0) }
        default: break
        }
    }
}

/// Shortcuts of SwiftUI only arrive while something has the focus, and here nothing has.
private struct EscapeKey: UIViewRepresentable {
    let action: () -> Void

    final class Listener: UIView {
        var action: () -> Void = {}
        override var canBecomeFirstResponder: Bool { true }
        override var keyCommands: [UIKeyCommand]? { [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escape))] }
        @objc private func escape() { action() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            becomeFirstResponder()
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardLeft), name: UIResponder.keyboardDidHideNotification, object: nil)
        }

        @objc private func keyboardLeft() { if window != nil { becomeFirstResponder() } }
    }

    func makeUIView(context: Context) -> Listener { Listener() }
    func updateUIView(_ view: Listener, context: Context) { view.action = action }
}
