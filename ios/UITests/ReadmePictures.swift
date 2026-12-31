import XCTest

/// Makes the pictures for the README. Only runs with README_PICTURES, on an iPhone 17 Pro with nice photos that has no account yet, see ios/README.md.
extension BackupWalkthroughTests {
    @MainActor private func english(_ more: [String] = []) { launch(["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-tripsInOverview", "NO", "-gridColumns", "3"] + more) }

    @MainActor private func search() { app.buttons["tab-search"].tap() }

    @MainActor func testReadmePictures() throws {
        continueAfterFailure = false
        try XCTSkipIf(address == nil || ProcessInfo.processInfo.environment["README_PICTURES"] == nil)
        isQuiet = true
        launch()
        app.buttons["menu"].firstMatch.tap()
        let isNew = !app.buttons["menu-account"].waitForExistence(timeout: 5)
        close()
        if isNew { try setUpBackup(email: "emma-\(UUID().uuidString.lowercased().prefix(4))@example.org") }
        isQuiet = false

        english(["-memoriesInOverview", "NO"])
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        sleep(3)
        snap("photos")
        app.buttons["menu"].firstMatch.tap()
        sleep(2)
        snap("menu")
        tap("menu-backup")
        snap("backup")
        back()
        close()

        search()
        sleep(2)
        snap("search")
        app.buttons.matching(NSPredicate(format: "label == 'Map'")).firstMatch.tap()
        let show = app.buttons["Show Map"].firstMatch
        if show.waitForExistence(timeout: 3) { show.tap() }
        sleep(8)
        snap("map")
        leavePage(app)
        sleep(1)
        app.buttons.matching(NSPredicate(format: "label == '1 year ago'")).firstMatch.tap()
        XCTAssert(app.buttons["story-pause"].waitForExistence(timeout: 5))
        app.buttons["story-pause"].tap()
        snap("memories-1")
        let story = app.descendants(matching: .any)["story"].firstMatch
        for index in 2...5 {
            story.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).tap()
            snap("memories-\(index)")
        }
        app.buttons["story-close"].tap()

        app.buttons["tab-photos"].tap()
        grid.cells.element(boundBy: 0).tap()
        XCTAssert(app.buttons["edit"].firstMatch.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        snap("viewer")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)))
        snap("details")
        tap("edit")
        XCTAssert(app.buttons["edit-tool-look"].waitForExistence(timeout: 20))
        tap("edit-exposure")
        app.sliders["edit-slider"].adjust(toNormalizedSliderPosition: 0.56)
        snap("edit")
    }

    /// After the test above, on the same simulator.
    @MainActor func testReadmeAlbum() throws {
        continueAfterFailure = false
        try XCTSkipIf(address == nil || ProcessInfo.processInfo.environment["README_PICTURES"] == nil)
        english(["-memoriesInOverview", "NO"])
        let first = grid.cells.element(boundBy: 0)
        XCTAssert(first.waitForExistence(timeout: 15))
        first.press(forDuration: 0.7)
        for index in 1..<7 where grid.cells.element(boundBy: index).isHittable { grid.cells.element(boundBy: index).tap() }
        app.buttons["album"].tap()
        let create = app.buttons["new-album"].firstMatch
        if create.waitForExistence(timeout: 4) { create.tap() }
        app.segmentedControls.buttons.element(boundBy: 1).tap()
        type("Weekend in the Alps", into: "album-name")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Create'")).firstMatch.tap()
        XCTAssert(app.textFields["album-name"].firstMatch.waitForNonExistence(timeout: 20))
        sleep(4)
        app.buttons["tab-albums"].tap()
        sleep(1)
        snap("albums")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Weekend in the Alps'")).firstMatch.tap()
        sleep(3)
        snap("album")
        tap("share-album")
        for name in ["Grandma", "Hiking club"] {
            tap(app.buttons["another-link"].exists ? "another-link" : "new-link")
            type(name, into: "link-label")
            tap("create-link")
            XCTAssert(app.descendants(matching: .any)["link-url"].firstMatch.waitForExistence(timeout: 20))
        }
        snap("link")
        back()
        snap("share")
    }
}
