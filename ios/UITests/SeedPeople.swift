import XCTest

/// Not a test: names the people from `scripts/seed-ios.py --name-people`, so that the people map has something to show. Only runs when that script starts it.
extension BackupWalkthroughTests {
    @MainActor func testSeedPeople() throws {
        continueAfterFailure = false
        // "<name>=<day of a photo on which only this person has no name yet>", in this order.
        let people = (ProcessInfo.processInfo.environment["SEED_PEOPLE"] ?? "").split(separator: ";").map { $0.split(separator: "=").map(String.init) }.filter { $0.count == 2 }
        try XCTSkipIf(people.isEmpty)
        isQuiet = true
        // The question about the photos can come on its own, and would be answered with no.
        addUIInterruptionMonitor(withDescription: "Photos") { alert in
            let allow = alert.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'full access' OR label CONTAINS[c] 'allen' OR label CONTAINS[c] 'vollen'")).firstMatch
            guard allow.exists else { return false }
            allow.tap()
            return true
        }
        launch()

        // An account that is there already stays.
        app.buttons["menu"].firstMatch.tap()
        let hasAccount = app.buttons["menu-account"].waitForExistence(timeout: 5)
        // With nothing chosen the backup would never be done.
        if hasAccount, app.buttons["menu-scope"].label.hasSuffix("Nichts") {
            tap("menu-scope")
            tap("scope-all")
            back()
        }
        closeSheet()
        if hasAccount { waitUntilSaved(1200) } else {
            try XCTSkipIf(address == nil, "Without an account in the app this needs --server and --server-log")
            try setUpBackup(timeout: 1200)
        }

        tap("menu-faces")
        let turnOn = app.buttons["faces-on"].firstMatch, toggle = app.switches["faces-toggle"].firstMatch
        XCTAssert(turnOn.waitForExistence(timeout: 10) || toggle.exists)
        if turnOn.exists { turnOn.tap() } else if toggle.value as? String == "0" { toggle.tap() }
        let done = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'faces-progress' AND label BEGINSWITH 'Alle '")).firstMatch
        XCTAssert(done.waitForExistence(timeout: 1200), "Looking for faces did not end")
        closeSheet()

        app.buttons["tab-search"].tap()
        sleep(3)
        isQuiet = false
        snap("search-1")
        app.swipeUp()
        sleep(1)
        snap("search-2")
        isQuiet = true
        app.swipeDown()
        for person in people { try name(person[0], on: person[1]) }

        app.buttons.matching(identifier: "people-map").firstMatch.tap()
        XCTAssert(app.buttons["people-map-search"].waitForExistence(timeout: 20), "Nobody is on a photo with somebody else")
        sleep(3)
        isQuiet = false
        snap("people-map")
    }

    @MainActor private func name(_ name: String, on day: String) throws {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        XCTAssertEqual(parts.count, 3)
        let field = app.textFields["Fotos durchsuchen"]
        XCTAssert(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("\(parts[2]).\(parts[1]).\(parts[0])")
        let all = app.buttons["Alle"].firstMatch
        XCTAssert(all.waitForExistence(timeout: 20), "No photo from \(day), was the part people added?")
        sleep(1)
        all.tap()
        sleep(1)
        try XCTUnwrap(app.collectionViews.matching(identifier: "photoGrid").allElementsBoundByIndex.last).cells.firstMatch.tap()
        sleep(1)
        app.swipeUp()
        let faces = app.buttons.matching(identifier: "face-on-photo")
        XCTAssert(faces.firstMatch.waitForExistence(timeout: 20), "No face on the photo of \(name)")
        // Somebody named in an earlier run stays as they are.
        let unknown = faces.matching(NSPredicate(format: "label CONTAINS 'Wer ist das?'")).firstMatch
        if unknown.waitForExistence(timeout: 2) {
            unknown.tap()
            let field = app.textFields["face-name-field"]
            XCTAssert(field.waitForExistence(timeout: 15))
            field.tap()
            field.typeText(name)
            tap("face-save")
            XCTAssert(app.buttons["face-save"].waitForNonExistence(timeout: 20))
        }
        // Back to the search from wherever naming ended.
        app.terminate()
        launch()
        app.buttons["tab-search"].tap()
    }
}
