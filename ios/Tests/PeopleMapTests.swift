import SwiftUI
import Testing
import UIKit
@testable import PhotosApp

/// One after the other, because one of them measures the time.
@Suite(.serialized)
struct PeopleLayoutTests {
    private func distance(_ layout: PeopleLayout, _ one: String, _ other: String) -> CGFloat {
        let (one, other) = (layout.nodes.first { $0.id == one }!.center, layout.nodes.first { $0.id == other }!.center)
        return hypot(one.x - other.x, one.y - other.y)
    }

    private func covers(_ layout: PeopleLayout) -> Bool {
        layout.nodes.enumerated().contains { place, one in
            layout.nodes.dropFirst(place + 1).contains { hypot(one.center.x - $0.center.x, one.center.y - $0.center.y) < one.radius + $0.radius }
        }
    }

    @Test func samePeopleGiveTheSameMap() throws {
        let network = PeopleMapSamples.circles([5, 4, 6], lonely: 4)
        let mixed = PeopleNetwork(people: network.people.reversed(), pairs: network.pairs.reversed().map { .init(one: $0.other, other: $0.one, photos: $0.photos) })
        #expect(mixed == network)
        let options = PeopleMapOptions(hidesLonely: false)
        let first = try PeopleLayout.arrange(network, options), second = try PeopleLayout.arrange(mixed, options)
        #expect(first.nodes.map(\.center) == second.nodes.map(\.center))
        #expect(first.circles == second.circles)
        var other = options
        other.arrangement = 1
        #expect(try PeopleLayout.arrange(network, other).nodes.map(\.center) != first.nodes.map(\.center))
    }

    @Test func nobodyIsCovered() throws {
        for sizes in [[2], [12], [5, 4, 6], [40], [3, 3, 3, 3, 3, 3]] {
            for closeness in PeopleMapOptions.Closeness.allCases {
                let layout = try PeopleLayout.arrange(PeopleMapSamples.circles(sizes, lonely: 9), PeopleMapOptions(closeness: closeness, hidesLonely: false))
                #expect(!covers(layout), "\(sizes) \(closeness)")
                #expect(layout.nodes.count == sizes.reduce(9, +))
                #expect(layout.nodes.allSatisfy { CGRect(origin: .zero, size: layout.size).contains(CGRect(x: $0.center.x - $0.radius, y: $0.center.y - $0.radius, width: $0.radius * 2, height: $0.radius * 2)) })
            }
        }
    }

    @Test func friendsStandCloser() throws {
        let people = (0..<6).map { PeopleNetwork.Person(id: "\($0)", name: "\($0)", photos: 100) }
        let pairs = [(0, 1, 80), (1, 2, 60), (0, 2, 60), (3, 4, 80), (4, 5, 60), (3, 5, 60), (2, 3, 3)].map { PeopleNetwork.Pair(one: "\($0)", other: "\($1)", photos: $2) }
        let layout = try PeopleLayout.arrange(PeopleNetwork(people: people, pairs: pairs), PeopleMapOptions())
        let close = [("0", "1"), ("1", "2"), ("3", "4"), ("4", "5")].map { distance(layout, $0, $1) }.max()!
        let far = [("0", "4"), ("0", "5"), ("1", "4"), ("1", "5"), ("2", "3")].map { distance(layout, $0, $1) }.min()!
        #expect(close < far)
        #expect(layout.circles == [["0", "1", "2"], ["3", "4", "5"]])
    }

    private func pairs(_ count: Int) -> PeopleNetwork {
        PeopleNetwork(
            people: (0..<count * 2).map { .init(id: String(format: "%03d", $0), name: "\($0)", photos: 20 + $0 % 7) },
            pairs: (0..<count).map { .init(one: String(format: "%03d", $0 * 2), other: String(format: "%03d", $0 * 2 + 1), photos: 10) })
    }

    /// Groups without a shared photo once stood at opposite ends of an empty map.
    @Test func separateGroupsStandTogether() throws {
        for arrangement in 0..<5 {
            let layout = try PeopleLayout.arrange(pairs(2), PeopleMapOptions(arrangement: arrangement))
            #expect(!covers(layout))
            let inside = max(distance(layout, "000", "001"), distance(layout, "002", "003"))
            let between = ["000", "001"].flatMap { one in ["002", "003"].map { distance(layout, one, $0) } }.min()!
            #expect(between < inside * 2, "\(between) \(inside)")
            #expect(layout.size.width < 402 / 1.4 && layout.size.height < 640 / 1.4, "Too large to show big faces")
        }
        for network in [pairs(3), pairs(12), pairs(60), PeopleMapSamples.circles([5, 4, 6, 3, 2, 2], bridges: false)] {
            let layout = try PeopleLayout.arrange(network, PeopleMapOptions())
            #expect(!covers(layout))
            let faces = layout.nodes.reduce(0) { $0 + .pi * $1.radius * $1.radius }
            #expect(faces / (layout.size.width * layout.size.height) > 0.06, "Mostly empty")
        }
    }

    @Test func groupsStayInTheMiddle() throws {
        let layout = try PeopleLayout.arrange(pairs(2), PeopleMapOptions())
        let left = layout.nodes.map { $0.center.x - $0.radius }.min()!, right = layout.nodes.map { $0.center.x + $0.radius }.max()!
        #expect(abs(left - (layout.size.width - right)) < 0.01)
    }

    // MARK: Names

    private static let screens = [CGSize(width: 402, height: 642), CGSize(width: 375, height: 590), CGSize(width: 440, height: 720)]

    /// The faces and names as they are shown when the page opens, or closer.
    private func shown(_ layout: PeopleLayout, _ screen: CGSize, closer: Double = 1, labels: PeopleLabels = .usual) -> (faces: [PeopleMapNames.Face], places: [Int: PeopleMapNames.Place]) {
        let whole = min(2.2, screen.width / layout.size.width, screen.height / layout.size.height), zoom = whole * closer
        let scale = zoom > max(1, whole) ? max(1, whole) * (zoom / max(1, whole)).squareRoot() : zoom
        let names = labels.names(layout.nodes.map(\.name))
        let faces = zip(layout.nodes, names).map { PeopleMapNames.Face(center: CGPoint(x: $0.center.x * zoom, y: $0.center.y * zoom), radius: $0.radius * scale, full: $1.fullSize, short: $1.shortSize) }
        return (faces, PeopleMapNames(faces).places(order: faces.indices.sorted { faces[$0].radius > faces[$1].radius }, size: CGSize(width: layout.size.width * zoom, height: layout.size.height * zoom)))
    }

    private func isClear(_ faces: [PeopleMapNames.Face], _ places: [Int: PeopleMapNames.Place]) -> Bool {
        let frames = places.sorted { $0.key < $1.key }.map(\.value.frame)
        for (number, frame) in frames.enumerated() {
            if frames.dropFirst(number + 1).contains(where: { $0.intersects(frame) }) { return false }
            for face in faces where hypot(face.center.x - min(max(face.center.x, frame.minX), frame.maxX), face.center.y - min(max(face.center.y, frame.minY), frame.maxY)) < face.radius { return false }
        }
        return true
    }

    @Test func everybodyHasAReadableName() throws {
        let networks = [PeopleMapSamples.chain(), PeopleMapSamples.circles([12]), PeopleMapSamples.circles([5, 4], bridges: false), PeopleMapSamples.circles([2]), PeopleMapSamples.circles([5, 4, 6, 5]), PeopleMapSamples.circles([5, 4, 6, 3], lonely: 2)]
        for (number, network) in networks.enumerated() {
            for arrangement in 0..<3 {
                let layout = try PeopleLayout.arrange(network, PeopleMapOptions(hidesLonely: false, arrangement: arrangement))
                #expect(!covers(layout), "\(number)")
                for screen in Self.screens {
                    let (faces, places) = shown(layout, screen)
                    #expect(places.count == network.people.count, "\(number) \(arrangement) \(screen)")
                    #expect(isClear(faces, places), "\(number) \(arrangement) \(screen)")
                }
            }
        }
    }

    @Test func largeNamesStillFit() throws {
        let labels = PeopleLabels { CGSize(width: Double($0.count) * 11, height: 24) }
        let layout = try PeopleLayout.arrange(PeopleMapSamples.chain(), PeopleMapOptions(), labels)
        let (faces, places) = shown(layout, Self.screens[0], labels: labels)
        #expect(places.count == 13 && isClear(faces, places))
    }

    @Test func manyPeopleGetTheirNamesCloser() throws {
        let layout = try PeopleLayout.arrange(PeopleMapSamples.circles(Array(repeating: 15, count: 20)), PeopleMapOptions())
        var before = 0
        for closer in [1.0, 3, 12] {
            let (faces, places) = shown(layout, Self.screens[0], closer: closer)
            #expect(isClear(faces, places))
            #expect(places.count > before)
            before = places.count
        }
        #expect(before == 300)
    }

    /// The chain once stood as a thin line in the middle of the screen.
    @Test func theScreenIsFilled() throws {
        for network in [PeopleMapSamples.chain(), PeopleMapSamples.circles([12]), PeopleMapSamples.circles([5, 4], bridges: false), PeopleMapSamples.circles([5, 4, 6, 5]), PeopleMapSamples.circles(Array(repeating: 15, count: 20))] {
            for arrangement in 0..<3 {
                let layout = try PeopleLayout.arrange(network, PeopleMapOptions(arrangement: arrangement)), screen = Self.screens[0]
                let zoom = min(2.2, screen.width / layout.size.width, screen.height / layout.size.height)
                #expect(layout.size.width * zoom > screen.width * 0.8 && layout.size.height * zoom > screen.height * 0.8, "\(network.people.count) \(arrangement) \(layout.size)")
                // On both sides of the middle, above and below it.
                let left = layout.nodes.filter { $0.center.x < layout.size.width / 2 }.count, above = layout.nodes.filter { $0.center.y < layout.size.height / 2 }.count
                #expect(min(left, layout.nodes.count - left) * 5 >= layout.nodes.count)
                #expect(min(above, layout.nodes.count - above) * 5 >= layout.nodes.count)
            }
        }
    }

    @Test func circlesStandApart() throws {
        let layout = try PeopleLayout.arrange(PeopleMapSamples.circles([5, 4, 6, 5]), PeopleMapOptions())
        for node in layout.nodes {
            func away(_ circle: Int) -> CGFloat {
                let members = layout.nodes.filter { $0.circle == circle }, count = CGFloat(members.count)
                return hypot(members.reduce(0) { $0 + $1.center.x } / count - node.center.x, members.reduce(0) { $0 + $1.center.y } / count - node.center.y)
            }
            #expect(layout.circles.indices.min { away($0) < away($1) } == node.circle)
        }
        for (one, two) in [(0, 1), (0, 2), (0, 3), (1, 2), (1, 3), (2, 3)] {
            let between = layout.nodes.filter { $0.circle == one }.flatMap { first in layout.nodes.filter { $0.circle == two }.map { hypot($0.center.x - first.center.x, $0.center.y - first.center.y) - $0.radius - first.radius } }.min()!
            #expect(between > PeopleBlocks.circleGap)
        }
    }

    /// Who links two circles stands between them, but still with the own one.
    @Test func bridgesStayWithTheirCircle() throws {
        for arrangement in 0..<3 {
            let layout = try PeopleLayout.arrange(PeopleMapSamples.chain(), PeopleMapOptions(arrangement: arrangement))
            #expect(layout.circles.count == 4)
            for circle in layout.circles {
                for one in circle { for other in circle { #expect(distance(layout, one, other) < layout.size.height / 2, "\(arrangement) \(one) \(other)") } }
            }
        }
    }

    /// Otherwise two people seem to be together who are not.
    @Test func nobodyStandsOnALineOfOthers() throws {
        for arrangement in 0..<3 {
            let layout = try PeopleLayout.arrange(PeopleMapSamples.chain(), PeopleMapOptions(arrangement: arrangement))
            for line in layout.lines {
                let (one, other) = (layout.nodes[line.one].center, layout.nodes[line.other].center)
                for (place, node) in layout.nodes.enumerated() where place != line.one && place != line.other {
                    #expect(PeopleBlocks.away(SIMD2(node.center.x, node.center.y), from: SIMD2(one.x, one.y), to: SIMD2(other.x, other.y)) > node.radius, "\(arrangement) \(node.name)")
                }
            }
        }
    }

    @Test func oneMorePhotoLeavesTheMapAlone() throws {
        let network = PeopleMapSamples.chain()
        let more = PeopleNetwork(people: network.people.map { .init(id: $0.id, name: $0.name, photos: $0.photos + ($0.id == "p000" ? 1 : 0)) }, pairs: network.pairs)
        #expect(try PeopleLayout.arrange(more, PeopleMapOptions()).nodes.map(\.center) == PeopleLayout.arrange(network, PeopleMapOptions()).nodes.map(\.center))
    }

    @Test func firstNamesStayDistinct() {
        #expect(PeopleLabels.usual.names(["Anna Berger", "Anna Koch", "Ben Hansen", "Oma", "Ben 2"]).map(\.short) == ["Anna B.", "Anna K.", "Ben H.", "Oma", "Ben 2"])
        // Cut off names say less than a first name.
        #expect(PeopleLabels.usual.names(["Maximiliane Schwarzenberger-Hohenfels"])[0].full == "Maximiliane")
    }

    @Test func somebodyStaysInView() {
        let window = PeopleMapWindow(area: CGRect(x: 0, y: 60, width: 400, height: 600))
        let faces = [PeopleMapWindow.Face(center: CGPoint(x: 200, y: 100), radius: 40), PeopleMapWindow.Face(center: CGPoint(x: 200, y: 2000), radius: 40)]
        func isSeen(_ offset: CGPoint) -> Bool {
            faces.contains { window.area.offsetBy(dx: offset.x, dy: offset.y).contains(CGRect(x: $0.center.x - $0.radius, y: $0.center.y - $0.radius, width: $0.radius * 2, height: $0.radius * 2)) }
        }
        for y in stride(from: -900.0, through: 3000, by: 50) {
            for x in [-700.0, 0, 700] {
                let kept = window.keepingSomebody(CGPoint(x: x, y: y), faces)
                #expect(isSeen(kept))
                if isSeen(CGPoint(x: x, y: y + PeopleMapWindow.name)), isSeen(CGPoint(x: x, y: y)), x == 0 { #expect(kept.x == CGFloat(x)) }
            }
        }
        let fine = CGPoint(x: 0, y: -100)
        #expect(window.keepingSomebody(fine, faces) == fine)
        #expect(window.keepingSomebody(fine, []) == fine)
        #expect(window.nearest(CGPoint(x: 0, y: 1500), faces) == 1)
        // Larger than the screen, then it stands in the middle.
        #expect(window.keepingSomebody(.zero, [.init(center: CGPoint(x: 500, y: 500), radius: 900)]).x == 300)
    }

    @Test func circlesOfTheSamples() throws {
        let layout = try PeopleLayout.arrange(PeopleMapSamples.circles([5, 4, 6]), PeopleMapOptions())
        #expect(layout.circles.map(\.count) == [6, 5, 4])
        #expect(Set(layout.circles[0]) == Set((9..<15).map { String(format: "p%03d", $0) }))
    }

    /// Shared photos compared with how often both are photographed, or simply their number.
    @Test func closenessCanMeanTwoThings() throws {
        let people = [("a", 1000), ("b", 1000), ("c", 10), ("d", 10)].map { PeopleNetwork.Person(id: $0, name: $0, photos: $1) }
        let network = PeopleNetwork(people: people, pairs: [.init(one: "a", other: "b", photos: 50), .init(one: "c", other: "d", photos: 9)])
        func strongest(_ closeness: PeopleMapOptions.Closeness) throws -> String {
            let layout = try PeopleLayout.arrange(network, PeopleMapOptions(closeness: closeness))
            return layout.nodes[layout.lines.max { $0.strength < $1.strength }!.one].id
        }
        #expect(try strongest(.rarelyApart) == "c")
        #expect(try strongest(.manyPhotos) == "a")
    }

    @Test func peopleWithoutALine() throws {
        let network = PeopleMapSamples.circles([4], lonely: 3)
        #expect(try PeopleLayout.arrange(network, PeopleMapOptions()).nodes.count == 4)
        let kept = try PeopleLayout.arrange(network, PeopleMapOptions(kept: "p005"))
        #expect(kept.nodes.map(\.id) == ["p000", "p001", "p002", "p003", "p005"])
        // The map above stays as it is.
        #expect(kept.nodes.prefix(4).map(\.center) == (try PeopleLayout.arrange(network, PeopleMapOptions())).nodes.map(\.center))
        // With such a high limit nobody would be left.
        #expect(try PeopleLayout.arrange(network, PeopleMapOptions(fewestShared: 1000)).nodes.count == 7)
        #expect(try PeopleLayout.arrange(.empty, PeopleMapOptions()).nodes.isEmpty)
    }

    @Test func wrongPairsAreLeftOut() {
        let people = ["a", "b"].map { PeopleNetwork.Person(id: $0, name: $0, photos: 5) }
        let network = PeopleNetwork(people: people, pairs: [.init(one: "b", other: "a", photos: 2), .init(one: "a", other: "b", photos: 2), .init(one: "a", other: "a", photos: 5), .init(one: "a", other: "x", photos: 1), .init(one: "a", other: "b", photos: 0)])
        #expect(network.pairs == [.init(one: "a", other: "b", photos: 2)])
    }

    @Test func threeHundredPeople() async throws {
        let network = PeopleMapSamples.circles(Array(repeating: 15, count: 20))
        var layout = PeopleLayout.empty
        let time = try await ContinuousClock().measure { layout = try await PeopleLayout.make(network, PeopleMapOptions()) }
        print("PeopleMap: 300 Menschen, \(layout.lines.count) Linien, \(time)")
        #expect(layout.nodes.count == 300 && !covers(layout))
        // Without optimizations. The released app takes a small part of this.
        #expect(time < .seconds(60))
    }

    @Test func canBeCancelled() async {
        let work = Task { try await PeopleLayout.make(PeopleMapSamples.circles(Array(repeating: 15, count: 20)), PeopleMapOptions()) }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    @Test func colorsCanBeSeen() {
        for color in PeopleMapColors.light { #expect(Brand.contrast(color, 0xFFFFFF) >= 3) }
        for color in PeopleMapColors.dark { #expect(Brand.contrast(color, 0x0E0F12) >= 3) }
    }

    @MainActor @Test func tapsChooseOneThenTwo() {
        let network = PeopleMapSamples.circles([3])
        func next(_ choice: PeopleMapChoice?, _ tapped: PeopleMapChoice?) -> PeopleMapChoice? { PeopleMapView.next(after: choice, tapped: tapped, in: network) }
        #expect(next(nil, .person("p000")) == .person("p000"))
        #expect(next(.person("p000"), .person("p001")) == .pair("p000", "p001"))
        #expect(next(.person("p000"), .person("p000")) == nil)
        #expect(next(.pair("p000", "p001"), .person("p002")) == .person("p002"))
        #expect(next(.person("p000"), .pair("p000", "p002")) == .pair("p000", "p002"))
        #expect(next(.pair("p000", "p001"), nil) == nil)
    }
}

/// Draws the map with made-up people. The pictures land in the folder PEOPLE_MAP_PICTURES, if there is one.
@MainActor @Suite(.serialized)
struct PeopleMapPictureTests {
    private static let phone = CGSize(width: 402, height: 780), pad = CGSize(width: 1032, height: 1200)

    private func source(_ network: PeopleNetwork) -> PeopleMapSource {
        PeopleMapSource(revision: { 0 }, network: { network }, image: { id, pixels in
            let number = Double(Int(id.dropFirst()) ?? 0)
            return UIGraphicsImageRenderer(size: CGSize(width: pixels, height: pixels)).image { context in
                let side = Double(pixels)
                UIColor(hue: (number * 0.13).truncatingRemainder(dividingBy: 1), saturation: 0.18, brightness: 0.8, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: side, height: side))
                UIColor(hue: 0.07, saturation: 0.35, brightness: 0.45 + (number * 0.11).truncatingRemainder(dividingBy: 0.45), alpha: 1).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: side * 0.3, y: side * 0.2, width: side * 0.4, height: side * 0.45))
                context.cgContext.fillEllipse(in: CGRect(x: side * 0.12, y: side * 0.68, width: side * 0.76, height: side * 0.7))
            }
        }, photos: { _ in [] }, personPage: { _ in AnyView(EmptyView()) })
    }

    private func draw(_ name: String, _ view: some View, size: CGSize = phone, dark: Bool = false, text: DynamicTypeSize = .large) async throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = UIHostingController(rootView: view.dynamicTypeSize(text).foregroundStyle(Theme.ink).tint(Theme.ink).environment(PanelControl()))
        window.rootViewController?.traitOverrides.preferredContentSizeCategory = UIContentSizeCategory(text)
        window.isHidden = false
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(100))
            if stage(in: window)?.accessibilityLabel != nil { break }
        }
        try await Task.sleep(for: .milliseconds(900))
        if let folder = ProcessInfo.processInfo.environment["PEOPLE_MAP_PICTURES"] {
            let picture = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            try picture.pngData()?.write(to: URL(filePath: folder).appending(path: "\(name).png"))
        }
        return window
    }

    private func stage(in view: UIView) -> PeopleMapStage? { view as? PeopleMapStage ?? view.subviews.lazy.compactMap { stage(in: $0) }.first }

    @Test func looks() async throws {
        let small = PeopleMapSamples.circles([5, 4, 6, 3], lonely: 4)
        let window = try await draw("1-hell", PeopleMapView(source: source(small)))
        let stage = try #require(stage(in: window))
        #expect(stage.accessibilityLabel?.contains("18") == true)
        #expect(stage.zoomScale == stage.minimumZoomScale)
        _ = try await draw("2-dunkel", PeopleMapView(source: source(small)), dark: true)
        _ = try await draw("3-person", PeopleMapView(source: source(small), choice: .person("p010")))
        _ = try await draw("4-paar", PeopleMapView(source: source(small), choice: .pair("p010", "p011")), dark: true)
        _ = try await draw("5-grosse-schrift", PeopleMapView(source: source(small), choice: .person("p010")), text: .accessibility3)
        _ = try await draw("6-ipad", PeopleMapView(source: source(PeopleMapSamples.circles([12, 9, 14, 7, 11, 5, 8])), choice: nil), size: Self.pad)
        _ = try await draw("7-dreihundert", PeopleMapView(source: source(PeopleMapSamples.circles(Array(repeating: 15, count: 20)))))
        _ = try await draw("8-liste", PeopleTogetherPage(network: small, circles: try PeopleLayout.arrange(small, PeopleMapOptions()).circles, source: source(small)))
        _ = try await draw("9-optionen", PeopleMapOptionsPage(closeness: .constant(.rarelyApart), fewestShared: .constant(2), hidesLonely: .constant(true)) {})
        let two = PeopleNetwork(people: ["Mia", "Ada", "Ben", "Tom"].enumerated().map { .init(id: "p\($0)", name: $1, photos: 20 - $0) }, pairs: [.init(one: "p0", other: "p1", photos: 9), .init(one: "p2", other: "p3", photos: 9)])
        _ = try await draw("11-zwei-paare", PeopleMapView(source: source(two)))
        _ = try await draw("12-getrennt", PeopleMapView(source: source(PeopleMapSamples.circles([5, 4, 6, 3, 2, 2], bridges: false))))
        _ = try await draw("13-kette", PeopleMapView(source: source(PeopleMapSamples.chain())))
        _ = try await draw("14-kette-gross", PeopleMapView(source: source(PeopleMapSamples.chain())), dark: true, text: .accessibility3)
        _ = try await draw("10-leer", PeopleMapView(source: source(.empty)))
    }

    /// Dark and light, a moment after the page has opened.
    @Test func loadingShowsAnOutline() async throws {
        let waiting = PeopleMapSource(revision: { 0 }, network: { try await Task.sleep(for: .seconds(60)); return .empty }, image: { _, _ in nil }, photos: { _ in [] }, personPage: { _ in AnyView(EmptyView()) })
        let window = try await draw("15-laedt", PeopleMapView(source: waiting))
        var pictures: Set<Data> = []
        for moment in 1...4 {
            try await Task.sleep(for: .milliseconds(450))
            let picture = try #require(UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }.pngData())
            pictures.insert(picture)
            if let folder = ProcessInfo.processInfo.environment["PEOPLE_MAP_PICTURES"] { try picture.write(to: URL(filePath: folder).appending(path: "15-laedt-\(moment).png")) }
        }
        #expect(pictures.count > 1 || UIAccessibility.isReduceMotionEnabled, "The outline does not move")
        _ = try await draw("16-laedt-dunkel", PeopleMapView(source: waiting), dark: true)
    }

    @Test func sameMapIsNotArrangedAgain() async throws {
        let cache = PeopleMapCache(), network = PeopleMapSamples.circles([4, 3])
        let key = PeopleMapCache.Key(network: network, options: PeopleMapOptions(), typeSize: .large)
        let first = try await cache.layout(key)
        #expect(try await cache.layout(key).version == first.version)
        #expect(try await cache.layout(.init(network: network, options: PeopleMapOptions(arrangement: 1), typeSize: .large)).version != first.version)
        cache.forget()
        #expect(try await cache.layout(key).version != first.version)
    }

    @Test func fingersFindFacesAndLines() throws {
        let layout = try PeopleLayout.arrange(PeopleMapSamples.circles([2], lonely: 1), PeopleMapOptions())
        let stage = PeopleMapStage { _, _ in nil }
        stage.frame = CGRect(x: 0, y: 0, width: 400, height: 700)
        stage.show(layout)
        stage.layoutIfNeeded()
        let zoom = stage.zoomScale
        let (one, other) = (layout.nodes[0].center, layout.nodes[1].center)
        #expect(stage.hit(CGPoint(x: one.x * zoom, y: one.y * zoom)) == .person("p000"))
        stage.zoomScale = stage.maximumZoomScale
        let middle = CGPoint(x: (one.x + other.x) / 2 * stage.zoomScale, y: (one.y + other.y) / 2 * stage.zoomScale)
        #expect(stage.hit(middle) == .pair("p000", "p001"))
        #expect(stage.hit(CGPoint(x: middle.x + 200, y: middle.y + 200)) == nil)
    }

    /// The middle between two groups is empty, zooming in there must still show somebody.
    @Test func zoomingInFindsSomebody() throws {
        let network = PeopleNetwork(
            people: ["a", "b", "c", "d"].map { .init(id: $0, name: $0, photos: 20) },
            pairs: [.init(one: "a", other: "b", photos: 9), .init(one: "c", other: "d", photos: 9)])
        let stage = PeopleMapStage { _, _ in nil }
        stage.reducesMotion = true
        stage.frame = CGRect(x: 0, y: 0, width: 400, height: 700)
        stage.show(try PeopleLayout.arrange(network, PeopleMapOptions()))
        stage.layoutIfNeeded()
        #expect(stage.zoomScale > 1.2)
        func isSomebodySeen() -> Bool {
            let faces = stage.subviews.flatMap(\.subviews).compactMap { $0 as? UIImageView }
            return faces.contains { stage.bounds.contains($0.frame) }
        }
        #expect(isSomebodySeen())
        let before = stage.zoomScale
        #expect(stage.zoomToNearest() && stage.zoomScale > before && isSomebodySeen())
        // As after two fingers on an empty spot.
        stage.zoomScale = stage.maximumZoomScale
        stage.contentOffset = CGPoint(x: 0, y: -stage.contentInset.top)
        stage.scrollViewDidEndZooming(stage, with: nil, atScale: stage.zoomScale)
        #expect(isSomebodySeen())
    }

    /// Also the whole map can be pushed to every side, and always comes back to the middle.
    @Test func wholeMapCanBePushed() throws {
        let stage = PeopleMapStage { _, _ in nil }
        stage.reducesMotion = true
        stage.frame = CGRect(x: 0, y: 0, width: 400, height: 700)
        stage.show(try PeopleLayout.arrange(PeopleMapSamples.circles([5, 4]), PeopleMapOptions()))
        stage.layoutIfNeeded()
        let (home, zoom) = (stage.contentOffset, stage.zoomScale)
        #expect(stage.maximumZoomScale >= zoom * 4)
        for way in [CGPoint(x: 90, y: 0), CGPoint(x: -90, y: 0), CGPoint(x: 0, y: 120), CGPoint(x: 0, y: -120)] {
            var target = CGPoint(x: home.x + way.x, y: home.y + way.y)
            let wanted = target
            stage.scrollViewWillBeginDragging(stage)
            stage.scrollViewWillEndDragging(stage, withVelocity: .zero, targetContentOffset: &target)
            #expect(target == wanted)
        }
        stage.contentOffset.x += 90
        stage.scrollViewDidEndZooming(stage, with: nil, atScale: zoom)
        #expect(stage.contentOffset == home && stage.zoomScale == zoom)
    }

    @Test func zoomingStaysFluid() throws {
        let layout = try PeopleLayout.arrange(PeopleMapSamples.circles(Array(repeating: 15, count: 20)), PeopleMapOptions())
        let stage = PeopleMapStage { _, _ in nil }
        stage.frame = CGRect(x: 0, y: 0, width: 400, height: 700)
        stage.show(layout)
        stage.layoutIfNeeded()
        let time = ContinuousClock().measure { for step in 0..<60 { stage.zoomScale = stage.minimumZoomScale + CGFloat(step) / 60 } }
        print("PeopleMap: 60 Zoomschritte mit 300 Menschen, \(time)")
        #expect(time < .seconds(3))
    }
}
