import SwiftUI
import UIKit

extension EnvironmentValues {
    @Entry var isPanelOpen = false
}

/// What was typed or shown and is not kept anywhere. It must not get lost by a careless swipe.
struct HoldsPanel: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

extension View {
    /// Closing then needs the button.
    func holdsPanel(_ holds: Bool) -> some View { transformPreference(HoldsPanel.self) { $0 = $0 || holds } }

    /// A page over the whole screen that comes from the right, with pages of its own.
    func fullPage<Item: Identifiable>(item: Binding<Item?>, onDismiss: @escaping () -> Void = {}, @ViewBuilder content: @escaping (Item) -> some View) -> some View {
        modifier(Panel(item: item, onDismiss: onDismiss) { item in FullPage { content(item) } })
    }

    func fullPage(isPresented: Binding<Bool>, onDismiss: @escaping () -> Void = {}, @ViewBuilder content: @escaping () -> some View) -> some View {
        fullPage(item: isPresented.asItem, onDismiss: onDismiss) { _ in content() }
    }

    /// A small panel in the middle, for one short question.
    func card<Item: Identifiable>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> some View) -> some View {
        modifier(Panel(item: item, onDismiss: {}) { item in Card { content(item) } })
    }

    func card(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> some View) -> some View {
        card(item: isPresented.asItem) { _ in content() }
    }
}

struct Once: Identifiable { let id = 0 }

extension Binding {
    /// For screens where one state decides between several kinds of panels.
    func only<Item>(_ fits: @escaping (Item) -> Bool) -> Binding<Item?> where Value == Item? {
        Binding<Item?> { wrappedValue.flatMap { fits($0) ? $0 : nil } } set: { new in
            if new != nil || wrappedValue.map(fits) == true { wrappedValue = new }
        }
    }
}

private extension Binding<Bool> {
    var asItem: Binding<Once?> { Binding<Once?> { wrappedValue ? Once() : nil } set: { wrappedValue = $0 != nil } }
}

/// Puts a panel above everything. It moves on its own, so the system must not move the screen as well.
private struct Panel<Item: Identifiable, Shown: View>: ViewModifier {
    @Binding var item: Item?
    let onDismiss: () -> Void
    @ViewBuilder let panel: (Item) -> Shown
    @State private var shown: Item?
    @State private var control = PanelControl()
    @State private var then: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .environment(\.isPanelOpen, shown != nil)
            .onChange(of: item?.id, initial: true) { if let item { show(item) } else if shown != nil { control.close() } }
            .fullScreenCover(item: $shown, onDismiss: closed) { item in
                panel(item)
                    .background(ScreenBehind())
                    .accessibilityAction(.escape) { control.closeCarefully() }
                    .onPreferenceChange(HoldsPanel.self) { holds in Task { @MainActor in control.isHeld = holds } }
                    .presentationBackground(.clear)
                    .environment(control)
                    .environment(\.isPanelOpen, false)
                    .foregroundStyle(Theme.ink)
                    .tint(Theme.ink)
                    .onAppear { withAnimation(control.animation) { control.isOpen = true } }
            }
    }

    private func show(_ new: Item) {
        if shown == nil {
            control = PanelControl()
            control.remove = {
                then = control.then
                put(nil)
                // Right away, or a tap that opens it again before the system is done would get lost.
                item = nil
            }
        }
        put(new)
    }

    private func put(_ item: Item?) {
        var silent = Transaction()
        silent.disablesAnimations = true
        withTransaction(silent) { shown = item }
    }

    private func closed() {
        let next = then
        then = nil
        if shown == nil {
            control.isHeld = false
            item = nil
        }
        onDismiss()
        next?()
    }
}

/// Out of reach for VoiceOver as long as the panel is there. `accessibilityHidden` would leave parts of it hidden for good.
private struct ScreenBehind: UIViewRepresentable {
    final class Finder: UIView {
        private weak var covered: UIView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            covered?.accessibilityElementsHidden = false
            covered = nil
            guard window != nil else { return }
            var responder: UIResponder? = self
            while let current = responder {
                if let below = (current as? UIViewController)?.presentingViewController {
                    below.view.accessibilityElementsHidden = true
                    covered = below.view
                    return
                }
                responder = current.next
            }
        }
    }

    func makeUIView(context: Context) -> Finder { Finder() }
    func updateUIView(_ view: Finder, context: Context) {}
}

@Observable
final class PanelControl {
    /// Panels that must not be closed from outside, for example by a widget.
    private static var held: Set<ObjectIdentifier> = []
    static var isAnyHeld: Bool { !held.isEmpty }

    fileprivate(set) var isHeld = false {
        didSet { if isHeld { Self.held.insert(ObjectIdentifier(self)) } else { Self.held.remove(ObjectIdentifier(self)) } }
    }
    fileprivate(set) var width: CGFloat = 400
    /// Where the next page comes from.
    @ObservationIgnored fileprivate var goesBack = false
    fileprivate(set) var isOpen = false
    /// How far a finger has pulled it.
    fileprivate(set) var pulled: CGFloat = 0
    fileprivate(set) var isPulling = false
    @ObservationIgnored fileprivate var remove: () -> Void = {}
    @ObservationIgnored fileprivate var then: (() -> Void)?

    fileprivate var animation: Animation { UIAccessibility.isReduceMotionEnabled ? .easeOut(duration: 0.2) : .snappy(duration: 0.3) }

    /// `then` runs when the screen below is free again, for example for a question there.
    func close(then: (() -> Void)? = nil) {
        guard isOpen else { return }
        self.then = then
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

private struct FullPage<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(PanelControl.self) private var control
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        GeometryReader { space in
            let width = space.size.width + space.safeAreaInsets.leading + space.safeAreaInsets.trailing
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(.isModal)
                .accessibilityIdentifier("full-page")
                .background(Theme.background.ignoresSafeArea())
                .offset(x: control.isOpen || reducesMotion ? control.pulled : width)
                .opacity(control.isOpen || !reducesMotion ? 1 : 0)
                .onChange(of: width, initial: true) { control.width = width }
        }
    }
}

private struct Card<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(PanelControl.self) private var control
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        ZStack {
            Color.black
                .opacity(control.isOpen ? 0.45 : 0)
                .ignoresSafeArea()
                .onTapGesture { control.closeCarefully() }
                .accessibilityHidden(true)
            content
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(.isModal)
                .accessibilityIdentifier("card")
                .background(Theme.sheet, in: .rect(cornerRadius: 24))
                .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(Theme.line) }
                .frame(maxWidth: 400)
                .padding(12)
                .scaleEffect(control.isOpen || reducesMotion ? 1 : 0.96)
                .opacity(control.isOpen ? 1 : 0)
        }
    }
}

/// The content of a card, only as tall as needed.
struct CardPage<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var content: Content
    @Environment(PanelControl.self) private var control
    @State private var height: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: title, close: { control.close() }, escapes: !control.isHeld).padding(.top, 6)
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 16)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: height)
        }
    }
}

struct PageHeader: View {
    let title: LocalizedStringKey
    var back: (() -> Void)?
    var close: (() -> Void)?
    /// What the escape key does as well.
    var escapes = true

    var body: some View {
        HStack(spacing: 4) {
            if let back { IconButton(icon: "chevron.left", label: "Zurück", action: back).keyboardShortcut(escapes ? .cancelAction : nil).padding(.leading, -12) }
            // A long name gets two lines, together hardly taller than one.
            ViewThatFits(in: .horizontal) {
                Text(title).font(.brand(24, .bold, relativeTo: .title2)).lineLimit(1)
                Text(title).font(.brand(19, .bold, relativeTo: .title2)).lineLimit(2).minimumScaleFactor(0.7)
            }
            .tracking(-0.4)
            .multilineTextAlignment(.leading)
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let close { IconButton(icon: "xmark", label: "Schließen", action: close).keyboardShortcut(escapes ? .cancelAction : nil) }
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
    }
}

extension View {
    /// For a `fullPage` that does not use `PanelPage`: from the left edge back out of it.
    func swipesOutOfPanel() -> some View { modifier(SwipesOut()) }
}

private struct SwipesOut: ViewModifier {
    @Environment(PanelControl.self) private var control
    func body(content: Content) -> some View { content.gesture(EdgePan(control: control, back: nil)) }
}

/// One page of a `fullPage`, with a heading and the way back at the top.
struct PanelPage<Content: View>: View {
    let title: LocalizedStringKey
    /// Changes with the content, so that every page starts at its top.
    var page: AnyHashable = 0
    /// Without it the way back leads out of the panel.
    var back: (() -> Void)?
    /// Whether going back loses nothing that was typed.
    var keepsEntries = false
    @ViewBuilder var content: Content
    @Environment(PanelControl.self) private var control
    @State private var room: CGFloat = 0

    private var canSlip: Bool { !control.isHeld || keepsEntries && back != nil }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: title, back: goBack, escapes: canSlip)
            ScrollView {
                content
                    .frame(maxWidth: 640, minHeight: max(0, min(room, 820) - 8), alignment: .topLeading)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDisabled(control.isPulling)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { room = $0 }
        }
        .modifier(Arriving())
        .id(page)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .gesture(EdgePan(control: control, back: back == nil ? nil : { if canSlip { goBack() } }))
        .accessibilityAction(.escape) { if canSlip { goBack() } }
        .onChange(of: page) { AccessibilityNotification.ScreenChanged().post() }
    }

    private func goBack() {
        guard let back else { return control.close() }
        control.goesBack = true
        back()
    }
}

/// A page further in comes from the right, the one before from the left.
private struct Arriving: ViewModifier {
    @Environment(PanelControl.self) private var control
    @State private var hasArrived = false

    func body(content: Content) -> some View {
        content
            .offset(x: hasArrived || !control.isOpen || UIAccessibility.isReduceMotionEnabled ? 0 : control.goesBack ? -60 : 60)
            .opacity(hasArrived || !control.isOpen ? 1 : 0)
            .onAppear {
                withAnimation(control.isOpen ? control.animation : nil) { hasArrived = true }
                control.goesBack = false
            }
    }
}

/// From the left edge to the right, like everywhere in iOS. The first page follows the finger.
private struct EdgePan: UIGestureRecognizerRepresentable {
    let control: PanelControl
    let back: (() -> Void)?

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let way = pan.translation(in: pan.view)
            return pan.location(in: pan.view).x - way.x < 32 && way.x > abs(way.y)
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
        let (way, speed) = (pan.translation(in: pan.view).x, pan.velocity(in: pan.view).x)
        if let back {
            if pan.state == .ended, way > 60 || speed > 400 { back() }
            return
        }
        switch pan.state {
        case .began, .changed: control.pull(way)
        case .ended: control.letGo(speed: speed)
        case .cancelled, .failed: control.letGo(speed: 0)
        default: break
        }
    }
}
