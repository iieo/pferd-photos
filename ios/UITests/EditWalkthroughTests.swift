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
        XCTAssert(app.buttons["edit-undo"].isEnabled)
        for (tool, color) in [("edit-marker", "edit-color-ffd60a"), ("edit-pen", "edit-color-e5352b")] {
            tap(tool)
            tap(color)
            XCTAssert(app.buttons[color].firstMatch.isSelected, color)
        }
        app.sliders["edit-slider"].adjust(toNormalizedSliderPosition: 0.7)
        app.sliders["edit-opacity"].adjust(toNormalizedSliderPosition: 0.6)
        // A shape by its own tool.
        tap("edit-shape")
        app.buttons["Kreis"].firstMatch.tap()
        picture.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).press(forDuration: 0.05, thenDragTo: picture.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.8)))
        snap("8a-form")
        // Any color, by hand and from the picture.
        tap("edit-own-color")
        XCTAssert(app.descendants(matching: .any)["edit-hue"].firstMatch.waitForExistence(timeout: 5))
        app.descendants(matching: .any)["edit-hue"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.7)).tap()
        snap("8b-farbe")
        tap("edit-pick")
        picture.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssert(app.sliders["edit-opacity"].waitForExistence(timeout: 5))
        let place = picture.frame
        canvas.pinch(withScale: 2, velocity: 1)
        XCTAssert(isPulledUp)
        snap("8c-nah")
        canvas.pinch(withScale: 0.3, velocity: -1)
        XCTAssertFalse(isPulledUp)
        XCTAssertEqual(picture.frame.width, place.width, accuracy: 2)
        tap("edit-eraser")
        tap("edit-clear")
        XCTAssert(app.alerts["Alles löschen?"].waitForExistence(timeout: 5))
        app.alerts.buttons["Alles löschen"].firstMatch.tap()
        XCTAssert(app.buttons["edit-clear"].waitForNonExistence(timeout: 5))
        tap("edit-undo")
        XCTAssert(app.buttons["edit-clear"].waitForExistence(timeout: 5))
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

    @MainActor private var canvas: XCUIElement { app.scrollViews["edit-canvas"].firstMatch }

    /// Without a percentage all of the picture is shown.
    @MainActor private var isPulledUp: Bool { (canvas.value as? String)?.hasSuffix("%") == true }

    @MainActor private func drag(_ from: (Double, Double), _ to: (Double, Double)) {
        canvas.coordinate(withNormalizedOffset: CGVector(dx: from.0, dy: from.1)).press(forDuration: 0.02, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: to.0, dy: to.1)), withVelocity: .fast, thenHoldForDuration: 0)
    }

    @MainActor private func expect(lines: Int, _ what: String, line: UInt = #line) {
        let wanted = lines == 1 ? "1 Strich" : "\(lines) Striche"
        func shown() -> String? { (canvas.value as? String)?.components(separatedBy: ",").first }
        for _ in 0..<20 where shown() != wanted { usleep(200_000) }
        // It must also stay that way.
        usleep(500_000)
        XCTAssertEqual(shown(), wanted, what, line: line)
    }

    /// Whether the strong red of the pen is close to a place of the canvas.
    @MainActor private func isRed(_ x: Double, _ y: Double) -> Bool {
        guard let image = canvas.screenshot().image.cgImage else { return false }
        let side = 24
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let area = CGRect(x: x * Double(image.width) - Double(side / 2), y: y * Double(image.height) - Double(side / 2), width: Double(side), height: Double(side))
        guard let part = image.cropping(to: area) else { return false }
        bytes.withUnsafeMutableBytes { buffer in
            CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?
                .draw(part, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return stride(from: 0, to: bytes.count, by: 4).contains { abs(Int(bytes[$0]) - 0xE5) < 14 && abs(Int(bytes[$0 + 1]) - 0x35) < 14 && abs(Int(bytes[$0 + 2]) - 0x2B) < 14 }
    }

    /// Shapes begin where the finger began, also in a quick movement.
    @MainActor func testShapes() {
        openEditor()
        tap("edit-tool-draw")
        tap("edit-color-e5352b")
        for (name, inside) in [("Kreis", [(0.5, 0.4), (0.5, 0.6), (0.2, 0.5), (0.8, 0.5)]), ("Rechteck", [(0.2, 0.4), (0.8, 0.6), (0.5, 0.4), (0.2, 0.5)]), ("Linie", [(0.2, 0.4), (0.5, 0.5), (0.8, 0.6)]), ("Pfeil", [(0.2, 0.4), (0.5, 0.5), (0.8, 0.6)])] {
            tap("edit-shape")
            app.buttons[name].firstMatch.tap()
            drag((0.2, 0.4), (0.8, 0.6))
            expect(lines: 1, name)
            for place in inside { XCTAssert(isRed(place.0, place.1), "\(name) \(place)") }
            XCTAssertFalse(isRed(0.35, 0.55), "\(name) is only an outline")
            snap("form-\(name)")
            canvas.pinch(withScale: 1.8, velocity: 2)
            expect(lines: 1, "\(name) after two fingers")
            canvas.pinch(withScale: 0.4, velocity: -2)
            expect(lines: 1, "\(name) after two fingers back")
            tap("edit-undo")
            expect(lines: 0, "\(name) taken back")
        }
    }

    @MainActor func testDrawingSteps() {
        openEditor()
        tap("edit-tool-draw")
        tap("edit-pen")
        let picture = app.descendants(matching: .any)["edit-picture"].firstMatch
        let place = picture.frame
        for step in 1...3 {
            drag((0.2, 0.3 + 0.1 * Double(step)), (0.8, 0.35 + 0.1 * Double(step)))
            expect(lines: step, "drawn")
        }
        for left in [2, 1, 0] { tap("edit-undo"); expect(lines: left, "back") }
        XCTAssertFalse(app.buttons["edit-undo"].isEnabled)
        for left in [1, 2, 3] { tap("edit-redo"); expect(lines: left, "again") }
        // Without waiting in between.
        for _ in 0..<3 { app.buttons["edit-undo"].tap() }
        expect(lines: 0, "back quickly")
        for _ in 0..<3 { app.buttons["edit-redo"].tap() }
        expect(lines: 3, "again quickly")

        canvas.pinch(withScale: 2, velocity: 2)
        XCTAssert(isPulledUp)
        expect(lines: 3, "two fingers draw nothing")
        snap("striche-nah")
        tap("edit-undo")
        expect(lines: 2, "back, close up")
        tap("edit-redo")
        expect(lines: 3, "again, close up")
        clear()
        expect(lines: 0, "cleared, close up")
        tap("edit-undo")
        expect(lines: 3, "cleared and back, close up")
        canvas.pinch(withScale: 0.3, velocity: -2)
        XCTAssertFalse(isPulledUp)
        XCTAssertEqual(picture.frame.width, place.width, accuracy: 1)
        XCTAssertEqual(picture.frame.minX, place.minX, accuracy: 1)
        expect(lines: 3, "two fingers erase nothing")

        // With other tools in between.
        clear()
        tap("edit-marker")
        tap("edit-undo")
        expect(lines: 3, "cleared, other tool, back")
        app.buttons["edit-text"].firstMatch.swipeLeft()
        tap("edit-lasso")
        tap("edit-undo")
        expect(lines: 2, "back with the lasso")
        tap("edit-text")
        let field = app.alerts.textFields.firstMatch
        XCTAssert(field.waitForExistence(timeout: 5))
        field.typeText("Hallo")
        XCTAssertEqual(picture.frame.width, place.width, accuracy: 1, "the keyboard moves nothing")
        app.alerts.buttons["Fertig"].firstMatch.tap()
        expect(lines: 2, "text added")
        // Close up as well, where picture and words reach below the buttons.
        canvas.pinch(withScale: 6, velocity: 6)
        XCTAssert(isPulledUp)
        expect(lines: 2, "two fingers next to words")
        snap("text-nah")
        // From that far one movement of the fingers is not enough.
        for _ in 0..<3 where isPulledUp { canvas.pinch(withScale: 0.2, velocity: -4) }
        XCTAssertFalse(isPulledUp)
        XCTAssertEqual(picture.frame.width, place.width, accuracy: 1)
        // Pulled with one finger, and back in one step.
        let words = app.buttons["Hallo"].firstMatch, home = words.frame
        words.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.05, thenDragTo: words.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 2.5)))
        XCTAssertEqual(words.frame.midY, home.midY + 2 * home.height, accuracy: 4)
        tap("edit-undo")
        XCTAssertEqual(words.frame.midY, home.midY, accuracy: 1)
        tap("edit-undo")
        XCTAssert(app.buttons["edit-add-text"].waitForExistence(timeout: 5))
        expect(lines: 2, "text taken back")
        tap("edit-undo")
        expect(lines: 1, "line taken back after the text")
        // Another part of the editor and back.
        tap("edit-tool-look")
        tap("edit-tool-draw")
        expect(lines: 1, "after another tool")
        tap("edit-redo")
        expect(lines: 2, "again after another tool")
        snap("schritte")
    }

    @MainActor private func clear() {
        tap("edit-eraser")
        tap("edit-clear")
        let button = app.alerts.buttons["Alles löschen"].firstMatch
        XCTAssert(button.waitForExistence(timeout: 5))
        button.tap()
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
