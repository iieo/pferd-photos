import XCTest

/// Faces from switching on to deleting everything, see ios/README.md. Without the model or a server it is skipped.
final class FaceWalkthroughTests: XCTestCase {
    /// Only for the steps of setting up a backup.
    @MainActor private lazy var backup = BackupWalkthroughTests()
    @MainActor private var app: XCUIApplication { backup.app }

    override func setUp() { continueAfterFailure = false }

    @MainActor private func snap(_ name: String) {
        sleep(1)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor private func text(_ part: String) -> XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch }

    /// The pages below keep their own button of the same name.
    @MainActor private func goBack() {
        sleep(1)
        app.buttons.matching(identifier: "Zurück").allElementsBoundByIndex.last { $0.isHittable }?.tap()
        sleep(1)
    }

    @MainActor private func audit(_ page: String) throws {
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .hitRegion, .trait]) { issue in
            print("AUDIT \(page): \(issue.compactDescription) \(issue.element?.debugDescription.prefix(200) ?? "-")")
            guard let element = issue.element else { return true }
            // The suggestions of the system above its keyboard.
            let keyboard = self.app.keyboards.firstMatch
            return keyboard.exists && element.frame.minY >= keyboard.frame.minY - 60
        }
    }

    @MainActor private func name(_ name: String) {
        let field = app.textFields["face-name-field"]
        XCTAssert(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(name)
        snap("g-name-\(name)")
        backup.tap("face-save")
        XCTAssert(app.buttons["face-save"].waitForNonExistence(timeout: 15))
    }

    @MainActor func testFaces() throws {
        try XCTSkipIf(backup.address == nil)
        backup.isQuiet = true
        backup.launch()
        try backup.setUpBackup(timeout: 900)
        XCTAssert(app.buttons["menu-faces"].waitForExistence(timeout: 10))
        backup.closeSheet()

        app.buttons["tab-search"].tap()
        backup.tap("find-people")
        snap("g01-einwilligung")
        backup.tap("faces-on")
        XCTAssert(app.buttons["face-unnamed"].firstMatch.waitForExistence(timeout: 240))
        snap("g02-suche-ohne-namen")
        try audit("Suche")

        // One face from the search: asks only about it and ends with the person.
        app.buttons["face-unnamed"].firstMatch.tap()
        XCTAssert(app.textFields["face-name-field"].waitForExistence(timeout: 15))
        snap("g03-wer-ist-das")
        try audit("Wer ist das")
        name("Mia")
        XCTAssert(app.buttons["person-more"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["undo"].exists, "no message after a name")
        snap("g04-benannt")
        try audit("Person")
        goBack()

        // All of them one after the other. Leaves one out and takes an answer back.
        backup.tap("name-people")
        XCTAssert(app.textFields["face-name-field"].waitForExistence(timeout: 15))
        // Two quick taps next to each other mean these two.
        let faces = app.buttons.matching(identifier: "face")
        let places = [0, 1].map { faces.element(boundBy: $0).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) }
        places.forEach { $0.tap() }
        XCTAssert(text("2 ausgelassen").waitForExistence(timeout: 5))
        for index in 0...1 { XCTAssertEqual(faces.element(boundBy: index).value as? String, "ausgelassen") }
        if faces.count > 2 { XCTAssertNotEqual(faces.element(boundBy: 2).value as? String, "ausgelassen") }
        snap("g05-ausgelassen")
        try audit("Benennen")
        places.forEach { $0.tap() }
        name("Ben")
        XCTAssertFalse(app.buttons["undo"].exists, "no message after a name")
        backup.tap("faces-back")
        XCTAssert(text("Rückgängig gemacht").waitForExistence(timeout: 15))
        name("Ben")
        snap("g06-naechste-gruppe")
        for other in ["Ada", "Tom", "Ida"] where app.textFields["face-name-field"].exists { name(other) }
        goBack()

        XCTAssert(app.buttons["face-person"].firstMatch.waitForExistence(timeout: 10))
        snap("g07-suche")
        app.buttons["face-person"].firstMatch.press(forDuration: 1)
        XCTAssert(app.buttons["Profilbild anpassen"].waitForExistence(timeout: 5))
        snap("g07b-lange-gedrueckt")
        app.buttons["Name löschen"].firstMatch.tap()
        XCTAssert(app.alerts["Name löschen?"].waitForExistence(timeout: 5))
        snap("g07c-name-loeschen")
        app.alerts.buttons["Abbrechen"].firstMatch.tap()
        sleep(1)
        app.buttons["face-person"].firstMatch.press(forDuration: 1)
        app.buttons["Person ausblenden"].firstMatch.tap()
        XCTAssert(app.alerts["Person ausblenden?"].waitForExistence(timeout: 5))
        snap("g07d-ausblenden")
        app.alerts.buttons["Abbrechen"].firstMatch.tap()

        // After a cold start the row is there without pushing anything.
        app.terminate()
        app.launch()
        XCTAssert(app.buttons["tab-search"].waitForExistence(timeout: 15))
        app.buttons["tab-search"].tap()
        XCTAssert(app.buttons["all-people"].waitForExistence(timeout: 10))
        let row = app.buttons["all-people"].frame
        sleep(3)
        XCTAssertEqual(app.buttons["all-people"].frame.minY, row.minY, accuracy: 1, "The row of people moved")

        app.buttons.matching(identifier: "people-map").firstMatch.tap()
        XCTAssert(app.buttons["people-map-search"].waitForExistence(timeout: 15))
        sleep(2)
        snap("g09-wer-mit-wem")
        try audit("Wer mit wem")
        let map = app.images["people-map"].firstMatch
        map.pinch(withScale: 1.25, velocity: 1)
        sleep(2)
        snap("g09b-karte-gross")
        // Pushed while very large, to look at: the picture follows the finger and does not jump to someone else.
        map.pinch(withScale: 3, velocity: 3)
        sleep(2)
        snap("g09b2-karte-sehr-gross")
        for step in 1...2 {
            map.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.05, thenDragTo: map.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.6)), withVelocity: .slow, thenHoldForDuration: 0.3)
            sleep(1)
            snap("g09b3-geschoben-\(step)")
        }
        XCTAssertFalse(app.buttons["person"].firstMatch.exists, "The pictures behind the map are not read")
        app.segmentedControls.buttons["Alle"].tap()
        XCTAssert(app.buttons["person"].firstMatch.waitForExistence(timeout: 5))
        XCTAssert(app.buttons["people-map-search"].waitForNonExistence(timeout: 5), "The map behind the pictures is not read")
        app.segmentedControls.buttons["Wer mit wem"].tap()
        sleep(1)
        snap("g09c-karte-wieder")
        goBack()
        backup.tap("all-people")
        XCTAssert(app.buttons["person"].firstMatch.waitForExistence(timeout: 5))
        snap("g08-alle")
        try audit("Personen")
        app.buttons["person"].firstMatch.tap()
        XCTAssert(app.collectionViews["photoGrid"].firstMatch.waitForExistence(timeout: 10))
        // More of them are only looked for when the page opens.
        _ = app.buttons["person-find"].waitForExistence(timeout: 10)
        snap("g10-person")
        if app.buttons["person-find"].exists { backup.tap("person-find") } else {
            backup.tap("person-more")
            app.buttons["Weitere Fotos finden"].firstMatch.tap()
        }
        if app.sliders["faces-limit"].waitForExistence(timeout: 15) {
            snap("g10b-regler")
            try audit("Regler")
            app.sliders["faces-limit"].adjust(toNormalizedSliderPosition: 0.9)
        }
        snap("g10c-regler-weit")
        goBack()
        try LayoutTests.holdStays(app, app.collectionViews.matching(identifier: "photoGrid").allElementsBoundByIndex.last!, "Person")
        app.buttons["Fertig"].firstMatch.tap()
        sleep(1)
        app.collectionViews["photoGrid"].cells.firstMatch.tap()
        sleep(1)
        app.swipeUp()
        let face = app.descendants(matching: .any)["face-on-photo"].firstMatch
        XCTAssert(face.waitForExistence(timeout: 10))
        snap("g11-bildinfo")
        face.tap()
        XCTAssert(app.buttons["Das ist jemand anderes"].waitForExistence(timeout: 5))
        snap("g11b-falsche-person")
        app.buttons["Das ist jemand anderes"].tap()
        XCTAssert(app.textFields["face-name-field"].waitForExistence(timeout: 5))
        snap("g11c-jemand-anderes")
        try audit("Jemand anderes")
        goBack()
        goBack()
        backup.tap("person-more")
        app.buttons["Mit anderer Person zusammenführen"].firstMatch.tap()
        sleep(2)
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Fotos' AND label BEGINSWITH 'B' OR label BEGINSWITH 'Mia'")).firstMatch.tap()
        XCTAssert(app.buttons["faces-merge"].waitForExistence(timeout: 5))
        snap("g12-zusammenfuehren")
        try audit("Zusammenführen")
        backup.tap("faces-merge")
        snap("g13-zusammengefuehrt")
        for _ in 0..<2 { goBack(); sleep(1) }

        // Another account in the same run of the app: nothing of the one before, and it is asked again.
        try backup.setUpBackup(timeout: 900)
        backup.closeSheet()
        app.buttons["tab-search"].tap()
        XCTAssertFalse(app.buttons["all-people"].exists, "The people belong to the account before")
        backup.tap("find-people")
        XCTAssert(app.buttons["faces-on"].waitForExistence(timeout: 10), "The new account has not agreed yet")
        XCTAssertFalse(app.switches["faces-toggle"].exists)
        snap("g13b-neues-konto")
        backup.tap("faces-on")
        XCTAssert(app.buttons["face-unnamed"].firstMatch.waitForExistence(timeout: 240))

        app.buttons["menu"].firstMatch.tap()
        backup.tap("menu-faces")
        XCTAssert(app.buttons["faces-delete"].waitForExistence(timeout: 10))
        snap("g14-stand")
        backup.tap("faces-delete")
        app.alerts.buttons["Löschen"].tap()
        XCTAssert(app.buttons["faces-on"].waitForExistence(timeout: 20))
        snap("g15-geloescht")
        backup.closeSheet()
        XCTAssertFalse(app.buttons["all-people"].exists)
    }
}
