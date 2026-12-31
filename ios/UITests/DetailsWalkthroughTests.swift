import XCTest

/// Everything about a photo, and lifting something out of it. Needs the photos that come with the simulator and leaves nothing behind.
final class DetailsWalkthroughTests: XCTestCase {
    @MainActor private lazy var app = XCUIApplication()
    @MainActor private var grid: XCUIElement { app.collectionViews["photoGrid"].firstMatch }

    override func setUp() { continueAfterFailure = false }

    @MainActor private func snap(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor private func openPhoto() {
        app.launchArguments = ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]
        app.launch()
        let next = app.buttons["Weiter"].firstMatch
        if next.waitForExistence(timeout: 3) { next.tap() }
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        sleep(2)
        let photo = grid.cells.matching(NSPredicate(format: "label BEGINSWITH 'Foto'")).allElementsBoundByIndex.first { $0.isHittable }
        photo?.tap()
        XCTAssert(app.buttons["share"].waitForExistence(timeout: 5))
        sleep(1)
    }

    @MainActor private func point(_ x: Double, _ y: Double) -> XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }

    @MainActor private func any(_ label: String) -> XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch }

    @MainActor func testEverythingAboutAPhoto() {
        openPhoto()
        point(0.5, 0.55).press(forDuration: 0.05, thenDragTo: point(0.5, 0.3))
        let all = app.buttons["info-all"].firstMatch
        XCTAssert(all.waitForExistence(timeout: 8))
        let list = app.scrollViews.containing(.button, identifier: "info-all").firstMatch
        if all.value as? String == "Ausgeklappt" { reach(all, in: list); all.tap() }
        XCTAssert(any("Dateiformat").waitForNonExistence(timeout: 3))
        sleep(1)
        snap("fotoinfo")
        reach(all, in: list)
        all.tap()
        XCTAssertEqual(all.value as? String, "Ausgeklappt")
        XCTAssert(any("Dateiformat").waitForExistence(timeout: 3))
        XCTAssert(any("Speicherort").exists)
        sleep(1)
        snap("fotoinfo-alles")
        list.swipeUp()
        sleep(1)
        snap("fotoinfo-alles-unten")
        // It stays as it was chosen, for the next photo too.
        point(0.8, 0.25).press(forDuration: 0.05, thenDragTo: point(0.1, 0.25))
        XCTAssert(all.waitForExistence(timeout: 8))
        XCTAssertEqual(all.value as? String, "Ausgeklappt")
        reach(all, in: list)
        all.tap()
        XCTAssertEqual(all.value as? String, "Eingeklappt")
    }

    @MainActor private func reach(_ button: XCUIElement, in list: XCUIElement) {
        for _ in 0..<4 where !button.isHittable { list.swipeUp(velocity: .slow) }
        for _ in 0..<6 where !button.isHittable { list.swipeDown(velocity: .slow) }
    }

    /// Where the device cannot find subjects, nothing at all may happen.
    @MainActor func testHoldingAPhotoLiftsItsSubject() {
        openPhoto()
        point(0.5, 0.45).press(forDuration: 1)
        let copy = app.menuItems["Kopieren"].firstMatch
        if copy.waitForExistence(timeout: 6) {
            snap("motiv")
            copy.tap()
            XCTAssert(copy.waitForNonExistence(timeout: 5))
        }
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssert(app.buttons["share"].isHittable)
        sleep(1)
        // Tapping, zooming and turning pages still work.
        point(0.5, 0.45).tap()
        XCTAssert(app.buttons["share"].waitForNonExistence(timeout: 5))
        point(0.5, 0.45).tap()
        XCTAssert(app.buttons["share"].waitForExistence(timeout: 5))
        app.swipeLeft()
        XCTAssert(app.buttons["share"].isHittable)
    }
}
