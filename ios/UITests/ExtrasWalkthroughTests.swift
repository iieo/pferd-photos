import XCTest

/// Clean up, trip albums, saving from other apps, comparing. Needs the photos described in ios/README.md.
final class ExtrasWalkthroughTests: XCTestCase {
    @MainActor private lazy var app = XCUIApplication()

    override func setUp() { continueAfterFailure = false }

    @MainActor private func snap(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor private func launch(_ more: [String] = []) {
        app.launchArguments = ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"] + more
        app.launch()
        let next = app.buttons["Weiter"]
        if next.waitForExistence(timeout: 2) { next.tap() }
        XCTAssert(app.collectionViews["photoGrid"].firstMatch.waitForExistence(timeout: 15))
    }

    /// Needs a screenshot older than 30 days or a video from 50 MB. Deletes nothing.
    @MainActor func testCleanup() throws {
        launch()
        app.buttons["tab-albums"].tap()
        app.buttons["cleanup"].firstMatch.tap()
        XCTAssert(pageTop(app, "Aufräumen").waitForExistence(timeout: 5))
        sleep(3)
        snap("aufraeumen")
        for kind in ["videos", "blurred", "screenshots"] {
            app.buttons["cleanup-\(kind)"].firstMatch.tap()
            sleep(1)
            snap("aufraeumen-\(kind)")
            let delete = app.buttons["cleanup-delete"]
            if delete.exists {
                XCTAssertFalse(delete.isEnabled, "Nothing may be chosen in advance")
                app.buttons["choose-photo"].firstMatch.tap()
                XCTAssert(delete.isEnabled)
                snap("aufraeumen-\(kind)-gewaehlt")
                // With a single one everything is chosen already, then the button takes it back.
                let hadAll = app.buttons["cleanup-all"].label == "Nichts auswählen"
                app.buttons["cleanup-all"].tap()
                XCTAssertEqual(delete.isEnabled, !hadAll)
            }
            leavePage(app)
        }
    }

    /// Needs photos of a year at home and of a trip that ended in the last weeks. Leaves an album behind.
    @MainActor func testTripAlbum() throws {
        launch(["-answeredTrips", "()"])
        let trip = app.buttons["trip"].firstMatch
        guard trip.waitForExistence(timeout: 15) else { throw XCTSkip("No trip in this library") }
        snap("reise-vorschlag")
        XCTAssertFalse(app.buttons["memory"].exists, "One suggestion at a time")
        trip.tap()
        let next = app.buttons["trip-next"]
        XCTAssert(next.waitForExistence(timeout: 10))
        snap("reise-auswahl")
        app.buttons["choose-photo"].firstMatch.tap()
        next.tap()
        XCTAssert(app.textFields["album-name"].firstMatch.waitForExistence(timeout: 5))
        snap("reise-name")
        let title = try XCTUnwrap(app.textFields["album-name"].firstMatch.value as? String)
        app.buttons["Album anlegen"].firstMatch.tap()
        XCTAssert(app.textFields["album-name"].firstMatch.waitForNonExistence(timeout: 15))
        sleep(2)
        snap("reise-angelegt")
        // Without the argument, which would hide the answer that was just saved.
        app.terminate()
        launch()
        app.buttons["tab-albums"].tap()
        XCTAssert(app.buttons[title].firstMatch.waitForExistence(timeout: 10))
        app.buttons["tab-photos"].tap()
        XCTAssertFalse(trip.waitForExistence(timeout: 5), "It is suggested once")
    }

    /// Out of Apple's Photos app, and then into this one.
    @MainActor func testSaveFromOtherApp() throws {
        launch()
        let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        photos.launch()
        let first = photos.images.matching(NSPredicate(format: "identifier BEGINSWITH 'PXGGridLayout'")).firstMatch
        guard first.waitForExistence(timeout: 15) else { throw XCTSkip("The Photos app looks different here") }
        // What is new, and hints. They come a moment after the photos.
        let hint = photos.buttons.matching(NSPredicate(format: "label IN {'Continue', 'Fortfahren', 'Weiter', 'Close', 'Schließen', 'close'}")).firstMatch
        for _ in 0..<2 where hint.waitForExistence(timeout: 4) {
            hint.tap()
            sleep(1)
        }
        // Apple's grid says of none of its photos that it can be tapped.
        photos.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap()
        photos.buttons.matching(NSPredicate(format: "label IN {'Teilen', 'Share'}")).firstMatch.tap()
        let ours = photos.cells.matching(NSPredicate(format: "label CONTAINS 'Pferd'")).firstMatch
        guard ours.waitForExistence(timeout: 10) else { throw XCTSkip("Not in the first row of the share menu") }
        ours.tap()
        XCTAssert(photos.buttons["share-save"].waitForExistence(timeout: 10))
        snap("sichern-ziel")
        photos.buttons["share-save"].tap()
        XCTAssert(photos.buttons["share-done"].waitForExistence(timeout: 20))
        snap("sichern-fertig")
        photos.buttons["share-done"].tap()
        app.activate()
        sleep(3)
        snap("sichern-uebernommen")
    }
}
