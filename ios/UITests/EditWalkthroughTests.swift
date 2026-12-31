import XCTest

/// Opens the editor on the newest photo, uses every tool once and leaves the photo as it was.
final class EditWalkthroughTests: XCTestCase {
    @MainActor lazy var app = XCUIApplication()

    @MainActor func snap(_ name: String) {
        usleep(700_000)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor func tap(_ id: String, timeout: TimeInterval = 10) {
        let button = app.buttons[id].firstMatch
        XCTAssert(button.waitForExistence(timeout: timeout), id)
        button.tap()
    }

    @MainActor func openEditor() {
        app.launchArguments = ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]
        app.launch()
        let next = app.buttons["Weiter"].firstMatch
        if next.waitForExistence(timeout: 3) { next.tap() }
        let photo = app.collectionViews["photoGrid"].firstMatch.cells.firstMatch
        XCTAssert(photo.waitForExistence(timeout: 15))
        photo.tap()
        XCTAssert(app.buttons["edit"].firstMatch.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        tap("edit")
        XCTAssert(app.buttons["edit-tool-look"].waitForExistence(timeout: 20))
    }

    @MainActor func testPhotoTools() {
        openEditor()
        snap("1-licht")
        XCTAssertFalse(app.buttons["edit-save"].isEnabled)
        tap("edit-auto")
        XCTAssert(app.buttons["edit-undo"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        snap("2-automatisch")
        tap("edit-exposure")
        app.sliders["edit-slider"].adjust(toNormalizedSliderPosition: 0.65)
        snap("3-belichtung")

        tap("edit-tool-crop")
        snap("4-zuschneiden")
        app.sliders["edit-slider"].adjust(toNormalizedSliderPosition: 0.6)
        tap("edit-turn")
        snap("5-gerade-gedreht")
        tap("edit-undo")

        tap("edit-tool-cover")
        tap("edit-add-cover")
        snap("6-verdecken")
        tap("edit-mosaic")
        snap("7-verpixelt")

        tap("edit-tool-draw")
        let picture = app.descendants(matching: .any)["edit-picture"].firstMatch
        picture.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.2)).press(forDuration: 0.05, thenDragTo: picture.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.3)))
        tap("edit-text")
        let field = app.alerts.textFields.firstMatch
        XCTAssert(field.waitForExistence(timeout: 5))
        field.typeText("Hallo")
        app.alerts.buttons["Fertig"].firstMatch.tap()
        snap("8-zeichnen")

        tap("edit-cancel")
        XCTAssert(app.alerts["Änderungen verwerfen?"].waitForExistence(timeout: 5))
        snap("9-verwerfen")
        app.alerts.buttons["Verwerfen"].firstMatch.tap()
        XCTAssert(app.buttons["edit"].firstMatch.waitForExistence(timeout: 5))
    }

    /// iOS asks before the photo changes and before it is changed back.
    @MainActor func testSaveAndRevert() {
        openEditor()
        tap("edit-tool-crop")
        tap("edit-turn")
        tap("edit-save")
        // Only asked when an account is still signed in and the photo is in a shared album.
        let replace = app.alerts.buttons["Sichern und ersetzen"].firstMatch
        if replace.waitForExistence(timeout: 3) { replace.tap() }
        answerSystem()
        let edit = app.buttons["edit"].firstMatch
        XCTAssert(edit.waitForExistence(timeout: 30))
        XCTAssert(edit.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        snap("10-gesichert")
        edit.tap()
        tap("edit-more", timeout: 20)
        app.buttons["Zum Original zurück"].firstMatch.tap()
        app.alerts.buttons["Zum Original zurück"].firstMatch.tap()
        answerSystem()
        XCTAssert(edit.waitForExistence(timeout: 30))
        snap("11-original")
    }

    @MainActor private func answerSystem() {
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let button = board.buttons.matching(NSPredicate(format: "label IN {'Modify', 'Revert', 'Ändern', 'Zurücksetzen', 'Bearbeiten'}")).firstMatch
        if button.waitForExistence(timeout: 20) { button.tap() }
    }
}
