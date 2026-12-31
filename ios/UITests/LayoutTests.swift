import XCTest

/// What the person looks at stays where it is. Needs the usual photos and leaves nothing behind.
final class LayoutTests: XCTestCase {
    @MainActor lazy var app = XCUIApplication()
    @MainActor private var grid: XCUIElement { app.collectionViews.matching(identifier: "photoGrid").allElementsBoundByIndex.last { $0.isHittable } ?? app.collectionViews["photoGrid"].firstMatch }

    @MainActor private func launch() {
        continueAfterFailure = false
        app.launchArguments = ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]
        app.launch()
        let next = app.buttons["Weiter"].firstMatch
        if next.waitForExistence(timeout: 3) { next.tap() }
        XCTAssert(app.collectionViews["photoGrid"].firstMatch.cells.firstMatch.waitForExistence(timeout: 15))
        sleep(2)
    }

    @MainActor private func same(_ one: CGRect, _ other: CGRect, _ what: String) {
        for (a, b) in [(one.minX, other.minX), (one.minY, other.minY), (one.width, other.width), (one.height, other.height)] {
            XCTAssertEqual(a, b, accuracy: 1, "\(what): \(one) became \(other)")
        }
    }

    /// Holds a photo in the middle of the screen until it is selected.
    @MainActor static func holdStays(_ app: XCUIApplication, _ grid: XCUIElement, _ place: String) throws {
        // Several photos can share a time and with it their label, so it takes the number too.
        let middle = app.frame.insetBy(dx: 0, dy: app.frame.height * 0.3)
        let target = try XCTUnwrap(grid.cells.allElementsBoundByIndex.first { middle.contains($0.frame) } ?? grid.cells.allElementsBoundByIndex.first(where: \.isHittable))
        let label = target.label, spot = target.frame
        let twins = grid.cells.matching(NSPredicate(format: "label == %@", label))
        let number = twins.allElementsBoundByIndex.firstIndex { $0.frame == spot } ?? 0
        let cell = twins.element(boundBy: number)
        let before = cell.frame
        cell.press(forDuration: 0.8)
        XCTAssert(app.staticTexts["1 ausgewählt"].firstMatch.waitForExistence(timeout: 5))
        sleep(1)
        XCTAssertEqual(cell.frame.minY, before.minY, accuracy: 1, "\(place): the held photo moved")
        XCTAssertEqual(cell.frame.minX, before.minX, accuracy: 1, "\(place): the held photo moved")
    }

    @MainActor func testHoldingAPhoto() throws {
        launch()
        try Self.holdStays(app, grid, "Photos, at the top")
        app.buttons["Album"].firstMatch.tap()
        let new = app.buttons["new-album"]
        if new.waitForExistence(timeout: 3) { new.tap() }
        let title = "Halten \(Int.random(in: 1000...9999))"
        XCTAssert(app.textFields["album-name"].waitForExistence(timeout: 5))
        app.textFields["album-name"].typeText(title)
        app.buttons["Anlegen und hinzufügen"].tap()
        XCTAssert(app.textFields["album-name"].waitForNonExistence(timeout: 10))
        sleep(1)
        let done = app.buttons.matching(NSPredicate(format: "label IN {'Auswahl beenden', 'Fertig', 'Abbrechen'}")).firstMatch
        if done.exists { done.tap() }

        grid.swipeUp(velocity: .slow)
        sleep(2)
        try Self.holdStays(app, grid, "Photos, scrolled")
        app.terminate()

        launch()
        app.buttons["tab-albums"].tap()
        let tile = app.buttons[title].firstMatch
        for _ in 0..<8 where !(tile.exists && tile.isHittable) { app.swipeUp() }
        tile.tap()
        XCTAssert(pageTop(app, title).waitForExistence(timeout: 5))
        sleep(1)
        try Self.holdStays(app, grid, "Album")
        app.terminate()

        launch()
        app.buttons["tab-albums"].tap()
        for _ in 0..<8 where !(tile.exists && tile.isHittable) { app.swipeUp() }
        tile.tap()
        pageTop(app, title).buttons["Mehr"].tap()
        app.buttons["Album löschen"].firstMatch.tap()
        let answer = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'delete' OR label CONTAINS[c] 'löschen'")).firstMatch
        if answer.waitForExistence(timeout: 10) { answer.tap() }
        XCTAssert(pageTop(app, title).waitForNonExistence(timeout: 10))
    }

    /// Pushes and zooms the map of people. Needs named people, see `scripts/seed-ios.py --name-people`.
    @MainActor func testPeopleMap() throws {
        launch()
        app.buttons["tab-search"].tap()
        let row = app.buttons.matching(identifier: "people-map").firstMatch
        try XCTSkipUnless(row.waitForExistence(timeout: 10))
        // It is prepared while the search is open.
        sleep(4)
        row.tap()
        let map = app.images["people-map"].firstMatch
        XCTAssert(map.waitForExistence(timeout: 3), "The map is not there right away")
        sleep(2)
        func picture(_ name: String) -> Data {
            let shot = map.screenshot(), kept = XCTAttachment(screenshot: shot)
            (kept.name, kept.lifetime) = (name, .keepAlways)
            add(kept)
            return shot.pngRepresentation
        }
        func push(_ x: CGFloat, _ y: CGFloat) {
            let start = map.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: x, dy: y)), withVelocity: .slow, thenHoldForDuration: 0.3)
            sleep(1)
        }
        var last = picture("karte-1-ganz")
        for (name, x, y) in [("karte-2-links", -130.0, 0.0), ("karte-3-rechts", 220.0, 0.0), ("karte-4-oben", 0.0, -150.0)] {
            push(x, y)
            let new = picture(name)
            XCTAssertNotEqual(new, last, name)
            last = new
        }
        map.pinch(withScale: 3, velocity: 3)
        sleep(1)
        let close = picture("karte-5-nah")
        XCTAssertNotEqual(close, last)
        push(-120, 80)
        XCTAssertNotEqual(picture("karte-6-nah-geschoben"), close)
        for _ in 0..<2 { map.pinch(withScale: 0.2, velocity: -3); sleep(1) }
        _ = picture("karte-7-wieder-ganz")
        map.doubleTap()
        sleep(1)
        _ = picture("karte-8-doppelt-getippt")
        XCTAssert(app.segmentedControls.firstMatch.exists, "Pushing the map left the page")
    }

    /// Pulls from the left edge. Slowly and not far enough, the page comes back.
    @MainActor private func pull(to end: CGFloat, at height: CGFloat = 0.5) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: height))
        from.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: end, dy: height)), withVelocity: end < 0.3 ? .slow : .default, thenHoldForDuration: end < 0.3 ? 0.5 : 0)
        sleep(1)
    }

    @MainActor func testSwipingBack() throws {
        launch()
        // Nothing to go back to: the app must not freeze.
        for tab in ["tab-photos", "tab-albums", "tab-search"] {
            app.buttons[tab].tap()
            // Beside the title: a finger that never leaves a photo opens it.
            pull(to: 0.9, at: 0.09)
            pull(to: 0.15, at: 0.09)
        }
        app.buttons["tab-albums"].tap()
        XCTAssert(app.buttons["cleanup"].waitForExistence(timeout: 5))

        var pages: [(tab: String, row: XCUIElement, title: String)] = [
            ("tab-albums", app.buttons["cleanup"].firstMatch, "Aufräumen"), ("tab-albums", app.buttons["duplicates"].firstMatch, "Doppelte"),
            ("tab-search", app.buttons["Karte"].firstMatch, "Karte"), ("tab-search", app.buttons["Videos"].firstMatch, "Videos"),
        ]
        let trash = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Papierkorb'")).firstMatch
        if trash.exists { pages.append(("tab-albums", trash, "Papierkorb")) }
        for page in pages {
            app.buttons[page.tab].tap()
            for _ in 0..<4 where !page.row.isHittable { app.swipeUp(velocity: .slow) }
            page.row.tap()
            let top = pageTop(app, page.title)
            XCTAssert(top.waitForExistence(timeout: 10), page.title)
            let ask = app.buttons["Karte anzeigen"]
            if page.title == "Karte", ask.waitForExistence(timeout: 2) { ask.tap() }
            sleep(2)
            snap("zurueck-\(page.title)")
            pull(to: 0.15)
            XCTAssert(top.exists, "\(page.title): a short pull stays")
            pull(to: 0.9)
            XCTAssert(top.waitForNonExistence(timeout: 5), "\(page.title): swiping goes back")
            // And the way in works again.
            page.row.tap()
            XCTAssert(top.waitForExistence(timeout: 10), "\(page.title): opens again")
            top.buttons["Zurück"].firstMatch.tap()
            XCTAssert(top.waitForNonExistence(timeout: 5), page.title)
        }

        app.buttons["tab-search"].tap()
        app.buttons["Videos"].firstMatch.tap()
        let top = pageTop(app, "Videos")
        XCTAssert(top.waitForExistence(timeout: 5))
        sleep(1)
        grid.cells.firstMatch.press(forDuration: 0.8)
        let selected = app.staticTexts["1 ausgewählt"].firstMatch
        XCTAssert(selected.waitForExistence(timeout: 5))
        pull(to: 0.9)
        XCTAssert(app.buttons["Fertig"].firstMatch.exists, "Selecting holds the page")
        app.buttons["Fertig"].firstMatch.tap()
        XCTAssert(top.waitForExistence(timeout: 5))
        pull(to: 0.9)
        XCTAssert(top.waitForNonExistence(timeout: 5), "After selecting it goes back again")
        app.buttons["tab-photos"].tap()
        grid.cells.firstMatch.tap()
        XCTAssert(app.buttons["delete"].waitForExistence(timeout: 5))
    }

    @MainActor private func snap(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor func testViewer() {
        launch()
        grid.cells.element(boundBy: 1).tap()
        let delete = app.buttons["delete"].firstMatch
        XCTAssert(delete.waitForExistence(timeout: 10))
        sleep(1)
        let place = delete.frame
        for _ in 0..<5 {
            app.swipeLeft()
            same(place, delete.frame, "Delete while swiping")
            sleep(1)
            same(place, delete.frame, "Delete after swiping")
        }

        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
        let info = app.descendants(matching: .any)["info-file"].firstMatch
        XCTAssert(info.waitForExistence(timeout: 5))
        sleep(4)
        let days = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]{2}:[0-9]{2}'"))
        for _ in 0..<4 {
            let (time, name) = (days.firstMatch.label, info.label)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.3)).press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.3)))
            for _ in 0..<8 where days.firstMatch.label != time {
                XCTAssertNotEqual(info.label, name, "The information of the photo before")
                usleep(200_000)
            }
            sleep(1)
        }
    }

    @MainActor func testEditor() {
        launch()
        grid.cells.firstMatch.tap()
        let edit = app.buttons["edit"].firstMatch
        XCTAssert(edit.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        edit.tap()
        let picture = app.descendants(matching: .any)["edit-picture"].firstMatch
        XCTAssert(picture.waitForExistence(timeout: 20))
        sleep(2)
        let before = picture.frame
        app.buttons["edit-auto"].firstMatch.tap()
        XCTAssert(app.buttons["edit-undo"].firstMatch.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        sleep(1)
        same(before, picture.frame, "Picture after the first change")
        app.buttons["edit-undo"].firstMatch.tap()
        sleep(1)
        same(before, picture.frame, "Picture after going back")
    }

    /// Without its end, which makes room for the button that clears it.
    @MainActor private func start(of field: XCUIElement) -> CGRect { CGRect(origin: field.frame.origin, size: CGSize(width: 0, height: field.frame.height)) }

    @MainActor func testSearch() {
        launch()
        app.buttons["tab-search"].tap()
        XCTAssert(app.otherElements["index-progress"].waitForNonExistence(timeout: 120))
        let field = app.textFields["Fotos durchsuchen"]
        let results = app.buttons["Alle"].firstMatch
        field.tap()
        sleep(1)
        let place = start(of: field)
        field.typeText("4711")
        XCTAssert(results.waitForExistence(timeout: 10))
        sleep(1)
        XCTAssertFalse(app.buttons["search-part"].exists)
        same(place, start(of: field), "Search field with results")
        let title = results.frame
        app.buttons["Suche leeren"].tap()
        same(place, start(of: field), "Search field when cleared")
        field.typeText("Videos")
        XCTAssert(app.buttons["search-part"].firstMatch.waitForExistence(timeout: 10))
        XCTAssert(results.waitForExistence(timeout: 10))
        sleep(1)
        same(place, start(of: field), "Search field with a chip")
        XCTAssertEqual(results.frame.minY, title.minY, accuracy: 1, "Results with a chip")
    }
}
