import XCTest

/// An installed older app is replaced by this one, see ios/README.md. The first test runs with the older app, the second with the new one.
extension BackupWalkthroughTests {
    private var note: URL? { ProcessInfo.processInfo.environment["UPDATE_NOTE"].map { URL(filePath: $0) } }

    @MainActor private var cellular: XCUIElement { app.switches.matching(NSPredicate(format: "label CONTAINS 'Auch über Mobilfunk'")).firstMatch }

    @MainActor func openAccount() -> (email: String, number: String) {
        tap("menu-account")
        let email = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH '@example.org'")).firstMatch
        XCTAssert(email.waitForExistence(timeout: 10))
        return (email.label, app.staticTexts["account-number"].firstMatch.label)
    }

    @MainActor private func openTrash() {
        app.buttons["tab-albums"].tap()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Papierkorb'")).firstMatch
        for _ in 0..<8 where !(row.exists && row.isHittable) { app.swipeUp() }
        row.tap()
        sleep(3)
    }

    @MainActor func testBeforeUpdate() throws {
        continueAfterFailure = false
        let note = try XCTUnwrap(note, "Only for the update test")
        launch()
        isQuiet = true
        try setUpBackup(timeout: 1500)
        isQuiet = false
        tap("menu-backup")
        XCTAssert(cellular.waitForExistence(timeout: 10))
        if !cellular.isHittable { app.swipeUp() }
        cellular.tap()
        XCTAssertEqual(cellular.value as? String, "1")
        snap("u1-einstellungen")
        close()
        app.buttons["menu"].firstMatch.tap()
        let account = openAccount()
        snap("u2-konto")
        close()

        grid.cells.element(boundBy: 0).tap()
        tap("delete")
        sleep(1)
        snap("u3-loeschen")
        // The new app puts a photo that is only in the backup into the trash without asking.
        let question = app.buttons.matching(NSPredicate(format: "label IN {'Hier und in der Sicherung löschen', 'In den Papierkorb legen'}")).firstMatch
        if question.waitForExistence(timeout: 5) { question.tap() }
        let allow = board.alerts.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'delete' OR label CONTAINS[c] 'löschen'")).firstMatch
        if allow.waitForExistence(timeout: 20) {
            sleep(1)
            allow.tap()
        }
        sleep(5)
        launch()
        openTrash()
        XCTAssertEqual(frontGrid.cells.count, 1)
        snap("u4-papierkorb")
        try "\(account.email)\n\(account.number)".write(to: note, atomically: true, encoding: .utf8)
    }

    @MainActor func testAfterUpdate() throws {
        continueAfterFailure = false
        let old = try String(contentsOf: XCTUnwrap(note, "Only for the update test"), encoding: .utf8).split(separator: "\n").map(String.init)
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 30))
        snap("n1-fotos")
        // The server may have signed the phone out before the new version ran for the first time.
        if ProcessInfo.processInfo.environment["UPDATE_SIGNED_OUT"] != nil { signInAgain() }
        waitUntilSaved(60)
        snap("n2-menue")
        let account = openAccount()
        XCTAssertEqual([account.email, account.number], old)
        close()
        app.buttons["menu"].firstMatch.tap()
        tap("menu-backup")
        XCTAssert(cellular.waitForExistence(timeout: 10))
        XCTAssertEqual(cellular.value as? String, "1")
        snap("n3-einstellungen")
        close()
        openTrash()
        XCTAssertEqual(frontGrid.cells.count, 1)
        snap("n4-papierkorb")
        frontGrid.cells.firstMatch.tap()
        tap("restore")
        sleep(3)
        launch()
        app.buttons["tab-albums"].tap()
        XCTAssert(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Papierkorb' AND value == 'Leer'")).firstMatch.waitForExistence(timeout: 10))
        snap("n5-wiederhergestellt")
    }
}
