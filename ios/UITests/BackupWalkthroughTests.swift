import XCTest

/// Sets up a backup on a real server and uses it, see ios/README.md.
final class BackupWalkthroughTests: XCTestCase {
    @MainActor lazy var app = XCUIApplication()
    @MainActor let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    let password = "correct horse battery"
    let german = ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]
    /// Every step of the setup only needs pictures once.
    @MainActor var isQuiet = false

    var address: String? { ProcessInfo.processInfo.environment["BACKUP_SERVER"] }

    /// Tests on two phones wait for each other.
    override func tearDown() {
        if (testRun?.totalFailureCount ?? 0) > 0, let folder = ProcessInfo.processInfo.environment["SHARING_FOLDER"] { try? "1".write(toFile: folder + "/failed", atomically: true, encoding: .utf8) }
        super.tearDown()
    }

    @MainActor func snap(_ name: String) {
        guard !isQuiet else { return }
        sleep(1)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor func launch(_ arguments: [String]? = nil) {
        app.launchArguments = arguments ?? german
        app.launch()
        let next = app.buttons.matching(NSPredicate(format: "label IN {'Weiter', 'Continue'}")).firstMatch
        guard next.waitForExistence(timeout: 3) else { return }
        next.tap()
        let allow = board.alerts.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'full access' OR label CONTAINS[c] 'allen' OR label CONTAINS[c] 'vollen'")).firstMatch
        if allow.waitForExistence(timeout: 20) {
            sleep(1)
            allow.tap()
        }
    }

    @MainActor func type(_ text: String, into id: String) {
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND elementType IN {49, 50, 52}", id)).firstMatch
        XCTAssert(field.waitForExistence(timeout: 10), id)
        for _ in 0..<4 where field.frame.midY > app.frame.maxY - 60 { app.swipeUp(velocity: .slow) }
        field.tap()
        field.typeText(text)
    }

    @MainActor func tap(_ id: String, timeout: TimeInterval = 10) {
        let button = app.buttons[id].firstMatch
        XCTAssert(button.waitForExistence(timeout: timeout), id)
        if !button.isHittable { app.swipeUp() }
        button.tap()
    }

    func code(for email: String) throws -> String {
        sleep(1)
        let log = try String(contentsOfFile: XCTUnwrap(ProcessInfo.processInfo.environment["BACKUP_LOG"]), encoding: .utf8)
        let line = try XCTUnwrap(log.split(separator: "\n").last { $0.contains(email) && $0.contains("subject=") })
        let subject = try XCTUnwrap(line.range(of: "subject=").map { line[$0.upperBound...] })
        return try XCTUnwrap(subject.split(whereSeparator: { !$0.isNumber }).first { $0.count == 6 }.map(String.init))
    }

    @MainActor func signOutIfNeeded() {
        app.buttons["menu"].firstMatch.tap()
        if app.buttons["menu-account"].waitForExistence(timeout: 3) {
            tap("menu-account")
            tap("sign-out")
            let confirm = app.buttons.matching(NSPredicate(format: "label IN {'Abmelden', 'Sign Out'} AND identifier != 'sign-out'")).firstMatch
            XCTAssert(confirm.waitForExistence(timeout: 5))
            confirm.tap()
            XCTAssert(app.buttons["menu"].firstMatch.waitForExistence(timeout: 30))
            sleep(1)
            app.buttons["menu"].firstMatch.tap()
        }
        XCTAssert(app.buttons["setup-backup"].waitForExistence(timeout: 10))
    }

    @MainActor func waitUntilSaved(_ timeout: TimeInterval) {
        app.buttons["menu"].firstMatch.tap()
        XCTAssert(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Alles gesichert' OR label CONTAINS 'Everything is backed up'")).firstMatch.waitForExistence(timeout: timeout))
    }

    @MainActor func closeSheet() {
        leavePanel(app)
        sleep(1)
    }

    @MainActor func back() { app.buttons.matching(NSPredicate(format: "label IN {'Zurück', 'Back'}")).firstMatch.tap() }

    @MainActor func shownWords() -> [String] {
        (1...24).map { app.descendants(matching: .any)["word-\($0)"].firstMatch.label.split(separator: " ").last.map(String.init) ?? "" }
    }

    @MainActor func answerQuiz(_ words: [String]) throws {
        tap("words-done")
        sleep(1)
        for index in 0..<3 {
            let field = app.textFields["quiz-\(index)"]
            XCTAssert(field.waitForExistence(timeout: 5))
            let position = try XCTUnwrap(Int(field.label.filter(\.isNumber)))
            field.tap()
            field.typeText(words[position - 1])
        }
    }

    /// Ends in the menu, with everything saved.
    @discardableResult @MainActor func setUpBackup(email chosen: String? = nil, timeout: TimeInterval = 180, waits: Bool = true) throws -> [String] {
        signOutIfNeeded()
        snap("b01-menue-ohne-konto")
        tap("setup-backup")
        snap("b02-server")
        type(try XCTUnwrap(address), into: "server")
        tap("server-next")
        XCTAssert(app.buttons["go-register"].waitForExistence(timeout: 15))
        snap("b03-konto")
        tap("go-register")
        let email = chosen ?? "\(UUID().uuidString.lowercased().prefix(8))@example.org"
        type(email, into: "email")
        snap("b04-email")
        tap("send-code")
        XCTAssert(app.buttons["register"].waitForExistence(timeout: 15))
        type("000000", into: "code")
        tap("new-password-show")
        type(password, into: "new-password")
        tap("register")
        XCTAssert(app.descendants(matching: .any)["form-error"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertEqual(app.descendants(matching: .any)["form-error"].firstMatch.label, "Dieser Code stimmt nicht oder ist abgelaufen.")
        snap("b05-code-falsch")
        let field = app.textFields["code"]
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + (try code(for: email)))
        tap("register")

        XCTAssert(app.buttons["words-done"].waitForExistence(timeout: 30))
        snap("b06-woerter")
        let words = shownWords()
        XCTAssertEqual(words.filter { !$0.isEmpty }.count, 24)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)))
        sleep(1)
        XCTAssert(app.buttons["words-done"].exists, "The words never go away by accident")
        try answerQuiz(words)
        snap("b07-pruefen")
        tap("quiz-check")
        XCTAssert(app.buttons["start-backup"].waitForExistence(timeout: 5))
        XCTAssert(app.buttons["scope-albums"].exists)
        snap("b08-umfang")
        tap("start-backup")
        sleep(1)
        guard waits else { return words }
        waitUntilSaved(timeout)
        snap("b09-gesichert")
        return words
    }

    @MainActor func testSetupBackupAndFreeSpace() throws {
        continueAfterFailure = false
        try XCTSkipIf(address == nil)
        launch()
        let words = try setUpBackup()
        for (id, name) in [("menu-backup", "b10-sicherung"), ("menu-account", "b11-konto")] {
            tap(id)
            sleep(1)
            snap(name)
            back()
        }
        tap("menu-account")
        tap("account-devices")
        XCTAssert(app.staticTexts["Dieses Gerät"].waitForExistence(timeout: 10))
        snap("b12-geraete")
        back()
        tap("account-newKey")
        snap("b17-neuer-key")
        tap("new-key-start")
        type(password, into: "confirm-password")
        tap("confirm")
        XCTAssert(app.buttons["words-done"].waitForExistence(timeout: 15))
        sleep(1)
        let newWords = shownWords()
        XCTAssertNotEqual(newWords, words)
        try answerQuiz(newWords)
        tap("quiz-check")
        XCTAssert(app.buttons["new-key-confirm"].waitForExistence(timeout: 5))
        snap("b18-einschalten")
        tap("new-key-confirm")
        XCTAssert(app.descendants(matching: .any)["new-key-done"].firstMatch.waitForExistence(timeout: 15))
        snap("b19-gilt")
        back()
        tap("account-password")
        type("wrong password", into: "confirm-password")
        tap("confirm")
        XCTAssert(app.descendants(matching: .any)["form-error"].firstMatch.waitForExistence(timeout: 15))
        snap("b13-passwort-falsch")
        back()
        back()

        tap("menu-freeSpace")
        XCTAssert(app.staticTexts["free-count"].waitForExistence(timeout: 20))
        snap("b14-freigeben")
        tap("free-delete")
        let delete = board.alerts.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'delete' OR label CONTAINS[c] 'löschen'")).firstMatch
        XCTAssert(delete.waitForExistence(timeout: 120))
        snap("b15-ios-fragt")
        board.alerts.buttons.element(boundBy: 0).tap()
        sleep(2)
        XCTAssertFalse(app.staticTexts["free-result"].exists)
        closeSheet()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 10))

        // Archive and trash of the backup, with a photo that stays on this device.
        grid.cells.element(boundBy: 0).tap()
        XCTAssert(app.buttons["delete"].waitForExistence(timeout: 10))
        tap("delete")
        XCTAssert(app.buttons["Nur auf diesem Gerät löschen"].waitForExistence(timeout: 5))
        snap("b16-wo-loeschen")
    }

    /// Every page of the menu once, for looking at them. Works with and without an account.
    @MainActor func testMenuPages() {
        for (name, extra) in [("hell", []), ("gross", ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])] {
            launch(german + extra)
            app.buttons["menu"].firstMatch.tap()
            for page in ["menu-scope", "menu-people", "menu-memories", "menu-contents", "menu-faces", "menu-lock", "menu-notices", "menu-import", "menu-about"] {
                let row = app.buttons[page].firstMatch
                guard row.waitForExistence(timeout: 3) else { continue }
                for _ in 0..<6 where !row.isHittable { app.swipeUp(velocity: .slow) }
                row.tap()
                XCTAssert(row.waitForNonExistence(timeout: 5), page)
                sleep(1)
                snap("m-\(name)-\(page)")
                back()
                XCTAssert(row.waitForExistence(timeout: 5), page)
            }
        }
    }

    /// Only some albums instead of everything. Ends with all photos again.
    @MainActor func testChooseAlbums() throws {
        continueAfterFailure = false
        try XCTSkipIf(address == nil)
        launch()
        isQuiet = true
        try setUpBackup()
        isQuiet = false
        tap("menu-backup")
        XCTAssert(app.switches["backup-on"].waitForExistence(timeout: 10))
        tap("backup-scope")
        XCTAssert(app.buttons["scope-all"].waitForExistence(timeout: 10))
        XCTAssert(app.buttons["scope-all"].isSelected)
        back()
        back()

        tap("menu-scope")
        XCTAssert(app.buttons["scope-albums"].waitForExistence(timeout: 10))
        snap("b20-alle-fotos")
        tap("scope-albums")
        let count = app.staticTexts["scope-count"]
        XCTAssert(count.waitForExistence(timeout: 10))
        XCTAssertEqual(count.label, "Kein Album ausgewählt, es wird nichts gesichert")
        snap("b21-kein-album")
        back()
        XCTAssert(app.staticTexts["Es wird nichts gesichert"].waitForExistence(timeout: 30))
        snap("b22-nichts")
        tap("backup-help")

        let favorites = app.buttons["scope-album-Favoriten"]
        XCTAssert(favorites.waitForExistence(timeout: 10))
        for _ in 0..<4 where !favorites.isHittable { app.swipeUp(velocity: .slow) }
        favorites.tap()
        XCTAssert(favorites.isSelected)
        XCTAssertEqual(count.label, "1 ausgewählt")
        snap("b23-ein-album")
        // With nothing but the favorites everything is chosen already.
        if app.buttons["scope-every"].label == "Alle auswählen" { tap("scope-every") }
        XCTAssertEqual(app.buttons["scope-every"].label, "Keine auswählen")
        tap("scope-every")
        XCTAssertFalse(favorites.isSelected)
        favorites.tap()
        for _ in 0..<4 where !app.buttons["scope-all"].isHittable { app.swipeDown() }
        tap("scope-all")
        XCTAssert(count.waitForNonExistence(timeout: 5))
        tap("scope-albums")
        XCTAssert(count.waitForExistence(timeout: 5))
        XCTAssertEqual(count.label, "1 ausgewählt", "The choice is still there")
        tap("scope-all")
        back()
        XCTAssert(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Alles gesichert'")).firstMatch.waitForExistence(timeout: 120))
    }

    @MainActor var grid: XCUIElement { app.collectionViews["photoGrid"].firstMatch }
    /// The timeline stays below the other tabs.
    @MainActor var frontGrid: XCUIElement { app.collectionViews.matching(identifier: "photoGrid").allElementsBoundByIndex.last { $0.isHittable } ?? grid }

    @MainActor func cell(_ kind: String) -> XCUIElement { grid.cells.matching(NSPredicate(format: "label BEGINSWITH %@", kind)).firstMatch }

    @MainActor func open(_ album: String) {
        app.buttons["tab-albums"].tap()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", album)).firstMatch
        XCTAssert(row.waitForExistence(timeout: 5))
        row.tap()
        sleep(2)
    }

    /// Really deletes all photos of the simulator, see ios/README.md.
    @MainActor func testPhotosOnlyInBackup() throws {
        continueAfterFailure = false
        try XCTSkipIf(address == nil || ProcessInfo.processInfo.environment["BACKUP_DELETE"] == nil)
        launch()
        isQuiet = true
        try setUpBackup()
        isQuiet = false
        tap("menu-freeSpace")
        app.buttons["Alle"].firstMatch.tap()
        XCTAssert(app.staticTexts["free-count"].waitForExistence(timeout: 20))
        sleep(2)
        tap("free-delete")
        let delete = board.alerts.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'delete' OR label CONTAINS[c] 'löschen'")).firstMatch
        XCTAssert(delete.waitForExistence(timeout: 120))
        sleep(1)
        delete.tap()
        XCTAssert(app.staticTexts["free-result"].waitForExistence(timeout: 30))
        snap("c01-freigegeben")
        closeSheet()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 10))
        sleep(2)
        snap("c02-nur-sicherung")

        cell("Foto").tap()
        XCTAssert(app.buttons["share"].waitForExistence(timeout: 10))
        sleep(2)
        snap("c03-foto")
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
        XCTAssert(app.descendants(matching: .any)["info-file"].firstMatch.waitForExistence(timeout: 5))
        sleep(2)
        snap("c04-infos")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        tap("share")
        XCTAssert(app.otherElements["ActivityListView"].waitForExistence(timeout: 20))
        // The first time the system needs a while until its sheet takes taps.
        sleep(3)
        app.buttons.matching(NSPredicate(format: "label IN {'Close', 'Schließen'}")).firstMatch.tap()
        XCTAssert(app.otherElements["ActivityListView"].waitForNonExistence(timeout: 5))
        app.buttons["Mehr"].firstMatch.tap()
        sleep(1)
        snap("c05-mehr")
        app.buttons["Archivieren"].firstMatch.tap()
        sleep(3)
        tap("delete")
        XCTAssert(app.alerts["In den Papierkorb legen?"].waitForExistence(timeout: 10))
        snap("c05b-papierkorb-frage")
        app.alerts.buttons["In den Papierkorb legen"].tap()
        sleep(3)
        back()

        for _ in 0..<4 where !cell("Video").exists { grid.swipeUp() }
        cell("Video").tap()
        let play = app.buttons.matching(NSPredicate(format: "label IN {'Abspielen', 'Video abspielen'}")).firstMatch
        XCTAssert(play.waitForExistence(timeout: 10))
        play.tap()
        sleep(3)
        snap("c06-video")
        back()

        open("Archiv")
        XCTAssertEqual(frontGrid.cells.count, 1)
        snap("c07-archiv")
        frontGrid.cells.firstMatch.tap()
        app.buttons["Mehr"].firstMatch.tap()
        app.buttons["Aus dem Archiv nehmen"].firstMatch.tap()
        sleep(3)
        launch()

        open("Papierkorb")
        XCTAssertEqual(frontGrid.cells.count, 1)
        snap("c08-papierkorb")
        frontGrid.cells.firstMatch.tap()
        tap("restore")
        sleep(3)
        launch()
        app.buttons["tab-albums"].tap()
        sleep(1)
        snap("c09-alben")
        XCTAssert(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Papierkorb' AND value == 'Leer'")).firstMatch.exists)
        app.buttons["tab-photos"].tap()

        cell("Foto").tap()
        app.buttons["Mehr"].firstMatch.tap()
        app.buttons["In Fotos sichern"].firstMatch.tap()
        XCTAssert(app.staticTexts["In Fotos gesichert"].waitForExistence(timeout: 20))
        snap("c10-in-fotos")
        back()

        // From a locked album the copy would lie in the library without a lock, so it is asked for.
        enroll()
        let photo = grid.cells.matching(NSPredicate(format: "label BEGINSWITH 'Foto'")).element(boundBy: 2)
        photo.tap()
        tap("album")
        // Albums of the device cannot take a photo that is only in the backup, so the name is asked for right away.
        XCTAssert(app.textFields["album-name"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.segmentedControls.buttons["In der Sicherung"].exists)
        type("Gesperrt in der Sicherung", into: "album-name")
        app.buttons["Anlegen und hinzufügen"].tap()
        XCTAssert(app.textFields["album-name"].firstMatch.waitForNonExistence(timeout: 20))
        back()
        app.buttons["tab-albums"].tap()
        let tile = app.buttons["Gesperrt in der Sicherung"].firstMatch
        for _ in 0..<8 where !(tile.exists && tile.isHittable) { app.swipeUp(velocity: .slow) }
        tile.tap()
        XCTAssert(pageTop(app, "Gesperrt in der Sicherung").waitForExistence(timeout: 5))
        XCTAssert(frontGrid.cells.firstMatch.waitForExistence(timeout: 20))
        app.buttons["Mehr"].firstMatch.tap()
        app.buttons["Album sperren"].firstMatch.tap()
        app.alerts.buttons["Sperren"].tap()
        showFace()
        frontGrid.cells.firstMatch.tap()
        XCTAssert(app.buttons["share"].waitForExistence(timeout: 10))
        app.buttons["Mehr"].firstMatch.tap()
        app.buttons["In Fotos sichern"].firstMatch.tap()
        XCTAssert(app.alerts["Ohne Sperre sichern?"].waitForExistence(timeout: 5))
        snap("c11-ohne-sperre")
        app.alerts.buttons["Abbrechen"].firstMatch.tap()
        XCTAssertFalse(app.staticTexts["In Fotos gesichert"].waitForExistence(timeout: 5))
    }

    /// Meant for a simulator with thousands of photos, says how long the backup and the start with it take.
    @MainActor func testLargeBackup() throws {
        continueAfterFailure = false
        try XCTSkipIf(address == nil || ProcessInfo.processInfo.environment["BACKUP_LARGE"] == nil)
        launch()
        isQuiet = true
        var start = Date.now
        try setUpBackup(timeout: 2400)
        isQuiet = false
        print("AUDIT backup", Date.now.timeIntervalSince(start))
        snap("h1-menue")
        app.terminate()
        start = Date.now
        app.launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 30))
        print("AUDIT start", Date.now.timeIntervalSince(start))
        let scrolling = XCTOSSignpostMetric.scrollingAndDecelerationMetric
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        options.invocationOptions = [.manuallyStop]
        measure(metrics: [scrolling], options: options) {
            grid.swipeUp(velocity: .fast)
            stopMeasuring()
            grid.swipeDown(velocity: .fast)
        }
        snap("h2-gescrollt")
    }

    @MainActor func close() { closeSheet() }

    /// Needs the account of a test before.
    @MainActor func tour(_ prefix: String) {
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        app.buttons["menu"].firstMatch.tap()
        XCTAssert(app.buttons["menu-account"].waitForExistence(timeout: 10))
        sleep(3)
        snap("\(prefix)-1-menue")
        for (index, page) in ["menu-backup", "menu-freeSpace", "menu-account", "menu-scope"].enumerated() {
            tap(page)
            sleep(3)
            snap("\(prefix)-\(index + 2)")
            if page == "menu-account" {
                for (index, page) in ["account-devices", "account-password", "delete-account", "account-newKey"].enumerated() {
                    tap(page)
                    sleep(2)
                    snap("\(prefix)-konto-\(index + 1)")
                    back()
                    sleep(1)
                }
            }
            back()
            sleep(1)
        }
        close()
    }

    @MainActor func setupTour(_ prefix: String) throws {
        signOutIfNeeded()
        sleep(1)
        snap("\(prefix)-a-menue")
        tap("setup-backup")
        sleep(1)
        snap("\(prefix)-b-server")
        type(try XCTUnwrap(address), into: "server")
        tap("server-next")
        tap("go-login", timeout: 15)
        sleep(1)
        snap("\(prefix)-c-anmelden")
        tap("forgot")
        sleep(1)
        snap("\(prefix)-d-vergessen")
        tap("go-claim")
        sleep(1)
        snap("\(prefix)-e-uebernehmen")
        close()
    }

    @MainActor func looks(_ name: String, _ arguments: [String]) throws {
        continueAfterFailure = false
        try XCTSkipIf(address == nil)
        launch()
        app.buttons["menu"].firstMatch.tap()
        if !app.buttons["menu-account"].waitForExistence(timeout: 5) {
            close()
            isQuiet = true
            try setUpBackup()
            isQuiet = false
        }
        launch(arguments + ["-accountNotices", "(historyMissing, oldKeyIsValid)"])
        app.buttons["menu"].firstMatch.tap()
        sleep(3)
        snap("\(name)-hinweise")
        let news = Data(#"{"lost":{"files":3,"albums":0},"returned":{"files":12,"albums":1}}"#.utf8).map { String(format: "%02x", $0) }.joined()
        launch(arguments + ["-syncNews", "<\(news)>"])
        app.buttons["menu"].firstMatch.tap()
        sleep(3)
        snap("\(name)-wieder-da")
        launch(arguments)
        tour(name)
        try setupTour(name)
    }

    @MainActor func audit(_ page: String) throws {
        sleep(1)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .hitRegion, .trait, .elementDetection]) { issue in
            print("AUDIT \(page): \(issue.compactDescription) \(issue.element?.debugDescription.prefix(160) ?? "-")")
            // Text without an element is what the panel covers or cuts off. The number can be selected, which makes it
            // count as a control, and the address is made up.
            guard let element = issue.element else { return true }
            // The suggestions of the system above its keyboard.
            let keyboard = self.app.keyboards.firstMatch
            if keyboard.exists, element.frame.minY >= keyboard.frame.minY - 60 { return true }
            return element.identifier == "account-number" || element.label.hasSuffix("@example.org")
        }
    }

    @MainActor func testAccessibilityAudit() throws {
        continueAfterFailure = true
        try XCTSkipIf(address == nil)
        launch()
        isQuiet = true
        try setUpBackup()
        try audit("menu")
        for page in ["menu-backup", "menu-scope", "menu-freeSpace", "menu-account"] {
            tap(page)
            sleep(2)
            try audit(page)
            if page == "menu-account" {
                for page in ["account-devices", "account-password", "delete-account", "account-newKey"] {
                    tap(page)
                    try audit(page)
                    back()
                }
            }
            back()
        }
        close()
        signOutIfNeeded()
        tap("setup-backup")
        try audit("server")
        type(try XCTUnwrap(address), into: "server")
        tap("server-next")
        tap("go-login", timeout: 15)
        try audit("login")
        tap("forgot")
        try audit("forgot")
    }

    @MainActor func testDark() throws {
        XCUIDevice.shared.appearance = .dark
        defer { XCUIDevice.shared.appearance = .light }
        try looks("d-dunkel", german)
    }

    @MainActor func testLargeText() throws { try looks("e-gross", german + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]) }

    @MainActor func testEnglish() throws { try looks("f-en", ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]) }

    @MainActor func testLandscape() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        try looks("g-quer", german)
    }
}

/// Out of whatever is open: a card has its own button, a page leads back level by level.
/// The heading of a page inside a tab, with its buttons.
@MainActor func pageTop(_ app: XCUIApplication, _ title: String? = nil) -> XCUIElement {
    let tops = app.descendants(matching: .any).matching(identifier: "page-top")
    return (title.map { tops.containing(NSPredicate(format: "label == %@", $0)) } ?? tops).firstMatch
}

@MainActor func leavePage(_ app: XCUIApplication) {
    pageTop(app).buttons.matching(NSPredicate(format: "label IN {'Zurück', 'Back'}")).firstMatch.tap()
}

@MainActor func leavePanel(_ app: XCUIApplication) {
    let close = app.buttons.matching(NSPredicate(format: "label IN {'Schließen', 'Close'}")).firstMatch
    let page = app.descendants(matching: .any)["full-page"].firstMatch
    if close.exists { return close.tap() }
    for _ in 0..<6 where page.exists {
        app.buttons.matching(NSPredicate(format: "label IN {'Zurück', 'Back'}")).firstMatch.tap()
        sleep(1)
    }
    XCTAssertFalse(page.exists)
}
