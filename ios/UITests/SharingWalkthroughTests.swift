import XCTest

/// Two phones share with each other. Both tests run at the same time on two simulators and leave notes for each other in a
/// folder of this computer, see ios/README.md.
extension BackupWalkthroughTests {
    private var place: String? { ProcessInfo.processInfo.environment["SHARING_FOLDER"] }

    private func leave(_ text: String, as name: String) throws { try text.write(toFile: XCTUnwrap(place) + "/" + name, atomically: true, encoding: .utf8) }

    private func read(_ name: String, timeout: TimeInterval = 240) throws -> String {
        let end = Date.now + timeout
        while Date.now < end {
            if FileManager.default.fileExists(atPath: try XCTUnwrap(place) + "/failed") { break }
            if let text = try? String(contentsOfFile: XCTUnwrap(place) + "/" + name, encoding: .utf8) { return text }
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw NSError(domain: "waiting for \(name)", code: 1)
    }

    /// An account whose backup stays off, so that nothing takes long.
    @discardableResult @MainActor func setUpAccount(email chosen: String? = nil) throws -> String {
        signOutIfNeeded()
        tap("setup-backup")
        type(try XCTUnwrap(address), into: "server")
        tap("server-next")
        tap("go-register", timeout: 15)
        let email = chosen ?? "\(UUID().uuidString.lowercased().prefix(8))@example.org"
        type(email, into: "email")
        tap("send-code")
        XCTAssert(app.buttons["register"].waitForExistence(timeout: 15))
        type(try code(for: email), into: "code")
        tap("new-password-show")
        type(password, into: "new-password")
        tap("register")
        XCTAssert(app.buttons["words-done"].waitForExistence(timeout: 30))
        try answerQuiz(shownWords())
        tap("quiz-check")
        tap("later")
        sleep(1)
        return email
    }

    /// In a sheet or an open photo. The screen behind has a button with the same name.
    @MainActor private func goBack() { app.buttons["chevron.left"].firstMatch.tap() }

    @MainActor private func text(_ id: String, timeout: TimeInterval = 20) -> String {
        let element = app.descendants(matching: .any)[id].firstMatch
        XCTAssert(element.waitForExistence(timeout: timeout), id)
        return element.label
    }

    @MainActor private func compareCode(with email: String) -> String {
        app.buttons["menu"].firstMatch.tap()
        tap("menu-people")
        tap("find-contact")
        type(email, into: "person-email")
        tap("find-person")
        let code = text("safety-code")
        return code
    }

    /// Tiles below the edge of the screen do not exist yet.
    @MainActor private func findAlbum(_ name: String, timeout: TimeInterval = 60) -> XCUIElement {
        app.buttons["tab-albums"].tap()
        let tile = app.buttons[name].firstMatch
        let end = Date.now + timeout
        while !(tile.exists && tile.isHittable), Date.now < end {
            app.swipeUp()
            sleep(1)
        }
        XCTAssert(tile.exists, name)
        return tile
    }

    @MainActor private func openAlbum(_ name: String) {
        findAlbum(name).tap()
        sleep(1)
    }

    @MainActor private func select(_ count: Int) {
        app.buttons["tab-photos"].tap()
        let first = grid.cells.element(boundBy: 0)
        XCTAssert(first.waitForExistence(timeout: 20))
        // The app remembers the size of the pictures, large ones are too few on one screen.
        for _ in 0..<4 where grid.cells.count < count + 6 {
            grid.cells.allElementsBoundByIndex.min { abs($0.frame.midY - app.frame.midY) < abs($1.frame.midY - app.frame.midY) }?.pinch(withScale: 0.4, velocity: -2)
            sleep(1)
        }
        first.press(forDuration: 0.7)
        for index in 1..<count { grid.cells.element(boundBy: index).tap() }
    }

    @MainActor func testSharingOwner() throws {
        continueAfterFailure = false
        try XCTSkipIf(address == nil || place == nil)
        launch()
        let email = try setUpAccount()
        try leave(email, as: "owner")
        let guest = try read("guest")

        select(4)
        app.buttons["album"].tap()
        let create = app.buttons["new-album"].firstMatch
        if create.waitForExistence(timeout: 5) { create.tap() }
        app.segmentedControls.buttons["In der Sicherung"].tap()
        type("Sommer am See", into: "album-name")
        app.buttons["Anlegen und hinzufügen"].tap()
        XCTAssert(app.textFields["album-name"].firstMatch.waitForNonExistence(timeout: 20))
        sleep(1)
        openAlbum("Sommer am See")
        XCTAssert(frontGrid.cells.element(boundBy: 3).waitForExistence(timeout: 60))
        tap("share-album")
        snap("t01-teilen-leer")
        tap("invite-person")
        type("niemand@example.org", into: "person-email")
        snap("t02-einladen")
        tap("find-person")
        XCTAssert(text("form-error").contains("kein Konto"))
        snap("t03-kein-konto")
        let field = app.textFields["person-email"].firstMatch
        // Behind the last letter, a tap in the middle puts the cursor there.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 24) + guest)
        XCTAssertEqual(field.value as? String, guest)
        app.segmentedControls.buttons["Auch hinzufügen"].tap()
        tap("find-person")
        let code = text("safety-code")
        try leave(code, as: "code-owner")
        XCTAssertEqual(code, try read("code-guest"))
        snap("t04-sicherheitscode")
        app.swipeUp()
        snap("t05-sicherheitscode-unten")
        tap("code-equal")
        tap("send-invite", timeout: 20)
        XCTAssert(app.buttons["person-\(guest)"].waitForExistence(timeout: 30))
        snap("t06-mit-person")
        tap("person-\(guest)")
        snap("t07-person")
        goBack()

        tap("new-link")
        type("Oma", into: "link-label")
        snap("t08-neuer-link")
        tap("create-link")
        XCTAssert(app.descendants(matching: .any)["link-url"].firstMatch.waitForExistence(timeout: 20))
        snap("t09-link")
        try leave(text("link-url"), as: "link-1")
        tap("another-link")
        type("Verein", into: "link-label")
        tap("link-more")
        type("sommer 24", into: "link-password")
        app.swipeUp()
        app.switches["link-upload"].firstMatch.tap()
        snap("t10-link-mehr")
        app.swipeUp()
        tap("create-link")
        XCTAssert(app.descendants(matching: .any)["link-url"].firstMatch.waitForExistence(timeout: 20))
        snap("t11-link-passwort")
        tap("send-link")
        sleep(3)
        snap("t12-teilen-blatt")
        let close = app.otherElements["ActivityListView"].buttons.matching(NSPredicate(format: "label IN {'Close', 'Schließen'}")).firstMatch
        if close.exists { close.tap() } else { app.swipeDown(velocity: .fast) }
        sleep(1)
        goBack()
        XCTAssert(app.buttons["link-Oma"].waitForExistence(timeout: 20))
        snap("t13-uebersicht")
        try leave("1", as: "shared")

        _ = try read("guest-added")
        closeSheet()
        XCTAssert(frontGrid.cells.element(boundBy: 4).waitForExistence(timeout: 60))
        snap("t14-album-geteilt")
        tap("shared-line")
        tap("link-Oma")
        tap("end-link")
        snap("t15-beenden")
        app.buttons["Beenden"].firstMatch.tap()
        XCTAssert(app.buttons["new-link"].waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["link-Oma"].exists)
        try leave("1", as: "link-1-ended")
        tap("person-\(guest)")
        tap("remove-person")
        app.buttons["Entfernen"].firstMatch.tap()
        XCTAssert(app.buttons["new-link"].waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["person-\(guest)"].exists)
        try leave("1", as: "removed")
        _ = try read("gone")
    }

    @MainActor func testSharingGuest() throws {
        continueAfterFailure = false
        try XCTSkipIf(address == nil || place == nil)
        launch()
        let email = try setUpAccount()
        try leave(email, as: "guest")
        let owner = try read("owner")
        if !app.buttons["menu"].firstMatch.isHittable { closeSheet() }
        try leave(compareCode(with: owner), as: "code-guest")
        XCTAssertEqual(try read("code-owner"), text("safety-code"))
        snap("u01-code")
        app.swipeUp()
        tap("code-equal")
        XCTAssert(app.descendants(matching: .any)["code-verified"].firstMatch.waitForExistence(timeout: 20))
        goBack()
        snap("u02-personen")
        closeSheet()

        _ = try read("shared")
        _ = findAlbum("Sommer am See")
        snap("u03-alben")
        openAlbum("Sommer am See")
        XCTAssert(frontGrid.cells.element(boundBy: 3).waitForExistence(timeout: 60))
        sleep(2)
        snap("u04-album")
        frontGrid.cells.element(boundBy: 0).tap()
        XCTAssert(app.buttons["save"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["delete"].exists)
        sleep(2)
        snap("u05-foto")
        goBack()
        app.buttons["shared-line"].tap()
        snap("u06-geteiltes-album")
        closeSheet()
        leavePage(app)

        select(1)
        app.buttons["album"].tap()
        let album = app.buttons["Sommer am See"].firstMatch
        XCTAssert(album.waitForExistence(timeout: 10))
        if !album.isHittable { app.swipeUp() }
        album.tap()
        sleep(6)
        try leave("1", as: "guest-added")
        _ = try read("removed")
        app.buttons["tab-albums"].tap()
        XCTAssert(app.buttons["Sommer am See"].firstMatch.waitForNonExistence(timeout: 60))
        snap("u07-nicht-mehr-da")
        try leave("1", as: "gone")
    }

    // MARK: Everything around a shared album

    /// See `test-browser.mjs` in ios/README.md, it does on this computer what a guest or a television does.
    private func browser(_ action: String...) throws -> String {
        let name = UUID().uuidString
        try leave(action.joined(separator: "\n"), as: name + ".part")
        let folder = try XCTUnwrap(place) + "/"
        try FileManager.default.moveItem(atPath: folder + name + ".part", toPath: folder + name + ".cmd")
        return try read(name + ".out")
    }

    /// The panels that open from photos and albums. Starts with the album open and ends there.
    @MainActor private func panels(album: String, page: (String) throws -> Void) rethrows {
        func press(_ id: String) {
            let button = app.buttons.matching(identifier: id).allElementsBoundByIndex.last { $0.isHittable }
            XCTAssertNotNil(button, id)
            button?.tap()
            sleep(1)
        }
        frontGrid.cells.element(boundBy: 0).tap()
        XCTAssert(app.buttons["comments"].waitForExistence(timeout: 10))
        press("comments")
        try page("kommentare")
        closeSheet()
        goBack()
        leavePage(app)
        sleep(1)
        press("plus")
        XCTAssert(app.textFields["album-name"].waitForExistence(timeout: 5))
        try page("neues-album")
        closeSheet()
        press("tab-photos")
        grid.cells.element(boundBy: 0).tap()
        XCTAssert(app.buttons["album"].waitForExistence(timeout: 10))
        press("album")
        XCTAssert(app.buttons["new-album"].waitForExistence(timeout: 10))
        try page("hinzufuegen")
        closeSheet()
        press("delete")
        XCTAssert(app.alerts.firstMatch.waitForExistence(timeout: 10))
        try page("loeschfrage")
        let cancel = app.alerts.buttons.matching(NSPredicate(format: "label IN {'Abbrechen', 'Cancel'}")).firstMatch
        // With very large text the question scrolls.
        for _ in 0..<4 where !cancel.isHittable { app.alerts.firstMatch.swipeUp() }
        cancel.tap()
        sleep(1)
        app.buttons.matching(NSPredicate(format: "label IN {'Mehr', 'More'}")).firstMatch.tap()
        app.buttons.matching(NSPredicate(format: "label IN {'Datum ändern', 'Change Date'}")).firstMatch.tap()
        XCTAssert(app.datePickers.firstMatch.waitForExistence(timeout: 5))
        try page("datum")
        closeSheet()
        goBack()
        openAlbum(album)
    }

    /// Every main page in light and dark, to look at. Best with real photos in the library.
    @MainActor func testMainPages() throws {
        continueAfterFailure = true
        try XCTSkipIf(address == nil)
        launch()
        isQuiet = true
        let person = try setUpAccount()
        app.terminate()
        launch()
        try setUpBackup(timeout: 600)
        close()
        createAlbum("Sommer am See", photos: 7)
        openAlbum("Sommer am See")
        tap("share-album")
        tap("invite-person")
        type(person, into: "person-email")
        tap("find-person")
        app.swipeUp()
        tap("code-equal", timeout: 20)
        tap("send-invite", timeout: 20)
        XCTAssert(app.buttons["person-\(person)"].waitForExistence(timeout: 30))
        tap("new-link")
        type("Oma", into: "link-label")
        tap("create-link")
        XCTAssert(app.descendants(matching: .any)["link-url"].firstMatch.waitForExistence(timeout: 20))
        isQuiet = false
        defer { XCUIDevice.shared.appearance = .light }
        for isDark in ProcessInfo.processInfo.environment["ONLY_LIGHT"] == nil ? [false, true] : [false] {
            // The first change after the phone has started can get lost.
            for _ in 0..<3 {
                XCUIDevice.shared.appearance = isDark ? .dark : .light
                sleep(2)
            }
            launch(german + ["-mapAccepted", "YES"])
            func page(_ name: String) {
                sleep(2)
                snap("\(isDark ? "dunkel" : "hell")-\(name)")
            }
            func open(_ id: String) {
                let button = app.buttons[id].firstMatch
                XCTAssert(button.waitForExistence(timeout: 15), id)
                for _ in 0..<8 where !button.isHittable || button.frame.midY > app.frame.maxY - 50 { app.swipeUp(velocity: .slow) }
                button.tap()
                sleep(1)
            }
            // At the edge there is no room for two fingers.
            func middle() -> XCUIElement? {
                grid.cells.allElementsBoundByIndex.min { hypot($0.frame.midX - app.frame.midX, $0.frame.midY - app.frame.midY) < hypot($1.frame.midX - app.frame.midX, $1.frame.midY - app.frame.midY) }
            }
            XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 20))
            sleep(3)
            page("01-fotos")
            middle()?.pinch(withScale: 0.4, velocity: -2)
            page("02-fotos-klein")
            middle()?.pinch(withScale: 3, velocity: 3)
            sleep(1)
            grid.cells.element(boundBy: 0).press(forDuration: 0.7)
            for index in 1..<min(4, grid.cells.count) { grid.cells.element(boundBy: index).tap() }
            page("03-auswahl")
            launch(german + ["-mapAccepted", "YES"])
            XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 20))
            grid.cells.element(boundBy: 1).tap()
            page("04-foto")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)))
            page("05-informationen")
            launch(german + ["-mapAccepted", "YES"])
            open("tab-albums")
            page("06-alben")
            openAlbum("Sommer am See")
            page("07-album")
            open("share-album")
            page("08-teilen")
            open("person-\(person)")
            page("09-person")
            goBack()
            open("link-Oma")
            page("10-link")
            closeSheet()
            panels(album: "Sommer am See") { page("21-\($0)") }
            launch(german + ["-mapAccepted", "YES"])
            open("tab-search")
            page("11-suche")
            app.buttons["Karte"].firstMatch.tap()
            sleep(4)
            page("12-karte")
            launch(german)
            open("menu")
            page("13-menue")
            for (index, id) in ["menu-backup", "menu-freeSpace", "menu-people", "menu-memories", "menu-import", "menu-account", "menu-about"].enumerated() {
                open(id)
                page("\(14 + index)-\(id.dropFirst(5))")
                back()
                sleep(1)
            }
        }
    }

    /// The server signs the phone out in the middle of a backup. A wrong password costs nothing, another account asks first,
    /// and the right one goes on without a question. Needs a library of some thousand photos.
    @MainActor func testSignInAgain() throws {
        continueAfterFailure = false
        try XCTSkipIf(address == nil || place == nil)
        launch()
        isQuiet = true
        try setUpBackup(waits: false)
        isQuiet = false
        app.buttons["menu"].firstMatch.tap()
        let account = openAccount()
        close()
        XCTAssertEqual(try browser("signout", account.number.filter { $0 != " " }), "1")
        launch()

        openSignIn()
        type("falsch falsch falsch", into: "password")
        tap("login")
        XCTAssert(app.descendants(matching: .any)["form-error"].firstMatch.waitForExistence(timeout: 20))
        snap("s2-falsches-passwort")
        let email = app.textFields["email"].firstMatch
        email.tap()
        email.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 40) + "jemand@example.org")
        tap("login")
        XCTAssert(app.alerts.buttons["Trotzdem anmelden"].waitForExistence(timeout: 10))
        snap("s3-anderes-konto")
        app.alerts.buttons["Abbrechen"].tap()
        sleep(1)
        XCTAssertFalse(app.descendants(matching: .any)["form-error"].firstMatch.exists)
        close()
        refuseToSavePassword()

        signInAgain()
        sleep(1)
        waitUntilSaved(900)
        snap("s4-geht-weiter")
        XCTAssertEqual(openAccount().number, account.number)
    }

    /// The system offers to keep what was typed. It ignores taps while its dialog is still appearing.
    @MainActor private func refuseToSavePassword() {
        let button = app.buttons.matching(NSPredicate(format: "label IN {'Not Now', 'Jetzt nicht'}")).firstMatch
        guard button.waitForExistence(timeout: 5) else { return }
        sleep(2)
        button.tap()
        XCTAssert(button.waitForNonExistence(timeout: 5))
    }

    @MainActor private func openSignIn() {
        app.buttons["menu"].firstMatch.tap()
        XCTAssert(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Abgemeldet'")).firstMatch.waitForExistence(timeout: 30))
        XCTAssert(app.buttons["menu-account"].exists)
        snap("s1-abgemeldet")
        app.buttons["backup-help"].firstMatch.tap()
        tap("server-next")
        tap("go-login", timeout: 20)
    }

    /// With the address that is already filled in. No question about what to save follows, the choice is still there.
    @MainActor func signInAgain() {
        openSignIn()
        type(password, into: "password")
        tap("login")
        XCTAssert(app.buttons["login"].waitForNonExistence(timeout: 30))
        refuseToSavePassword()
        XCTAssertFalse(app.buttons["start-backup"].exists || app.alerts.firstMatch.exists)
    }

    @MainActor private func createAlbum(_ name: String, photos: Int) {
        select(photos)
        app.buttons["album"].tap()
        let create = app.buttons["new-album"].firstMatch
        if create.waitForExistence(timeout: 5) { create.tap() }
        let place = app.segmentedControls.buttons["In der Sicherung"]
        if place.waitForExistence(timeout: 3) { place.tap() }
        type(name, into: "album-name")
        app.buttons["Anlegen und hinzufügen"].tap()
        XCTAssert(app.textFields["album-name"].firstMatch.waitForNonExistence(timeout: 20))
        sleep(1)
    }

    @MainActor private func confirmPassword() {
        type(password, into: "confirm-password")
        tap("confirm")
    }

    @MainActor func testSharingMoreOwner() throws {
        continueAfterFailure = false
        try XCTSkipIf(address == nil || place == nil)
        launch()
        isQuiet = true
        try setUpBackup()
        isQuiet = false
        closeSheet()
        try leave("1", as: "owner-ready")
        let guest = try read("guest")
        createAlbum("Sommer am See", photos: 3)
        openAlbum("Sommer am See")
        tap("share-album")
        tap("invite-person")
        type(guest, into: "person-email")
        tap("find-person")
        app.swipeUp()
        tap("code-equal", timeout: 20)
        tap("send-invite", timeout: 20)
        XCTAssert(app.buttons["person-\(guest)"].waitForExistence(timeout: 30))

        // An own name instead of the address.
        app.buttons["person-\(guest)"].tap()
        tap("name-person")
        let name = app.alerts.textFields.firstMatch
        XCTAssert(name.waitForExistence(timeout: 10))
        name.typeText("Anna")
        snap("v00-name")
        app.alerts.buttons["Speichern"].tap()
        XCTAssert(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Anna' AND label CONTAINS '@'")).firstMatch.waitForExistence(timeout: 10))
        goBack()
        snap("v00-personen")

        // Photos of guests.
        tap("new-link")
        type("Verein", into: "link-label")
        tap("link-more")
        app.swipeUp()
        app.switches["link-upload"].firstMatch.tap()
        app.swipeUp()
        tap("create-link")
        XCTAssertEqual(try browser("upload", text("link-url")).prefix(1), "2")
        tap("end-link")
        app.buttons["Beenden"].firstMatch.tap()
        XCTAssert(app.buttons["new-link"].waitForExistence(timeout: 30))

        // Television.
        app.swipeUp()
        tap("tv")
        snap("v01-fernseher")
        let shown = try browser("tv", XCTUnwrap(address)).split(separator: "|").map(String.init)
        type(shown[0].lowercased(), into: "tv-code")
        tap("tv-find")
        XCTAssertEqual(text("tv-number"), shown[1])
        snap("v02-pruefzahl")
        tap("tv-show")
        XCTAssertEqual(try browser("playing"), "playing")
        app.swipeUp()
        XCTAssert(app.buttons["tv-running"].waitForExistence(timeout: 20))
        snap("v03-laeuft")
        tap("tv-running")
        snap("v04-beenden")
        tap("tv-stop")
        XCTAssertEqual(try browser("ended"), "ended")

        // Sharing by itself.
        app.swipeUp()
        tap("auto-share")
        snap("v05-automatisch")
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'folder-'")).firstMatch.tap()
        sleep(1)
        snap("v06-automatisch-gewaehlt")
        app.swipeUp()
        tap("auto-start")
        XCTAssert(app.descendants(matching: .any)["auto-on"].firstMatch.waitForExistence(timeout: 20))
        snap("v07-automatisch-an")
        closeSheet()

        // Comments.
        frontGrid.cells.element(boundBy: 0).tap()
        tap("comments")
        tap("like")
        type("Der erste Abend am See", into: "comment-text")
        tap("send-comment")
        XCTAssert(app.descendants(matching: .any)["comment"].firstMatch.waitForExistence(timeout: 20))
        try leave("1", as: "commented")
        _ = try read("answered")
        let answer = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'comment' AND label CONTAINS 'Wunderbar'")).firstMatch
        XCTAssert(answer.waitForExistence(timeout: 60))
        snap("v08-kommentare")
        closeSheet()
        snap("v09-foto-geteilt")
        goBack()
        app.buttons.matching(NSPredicate(format: "label IN {'Zurück', 'Back', 'Alben'}")).firstMatch.tap()

        // Inbox.
        app.swipeDown()
        app.swipeDown()
        app.buttons["tab-photos"].tap()
        XCUIDevice.shared.press(.home)
        sleep(1)
        app.activate()
        // While the albums are open nothing new pushes them down, so not before something has arrived.
        let inbox = app.buttons["inbox"].firstMatch
        for _ in 0..<10 where !inbox.exists {
            app.buttons["tab-photos"].tap()
            sleep(3)
            app.buttons["tab-albums"].tap()
            sleep(1)
        }
        XCTAssert(app.buttons.matching(NSPredicate(format: "identifier == 'inbox' AND NOT label ENDSWITH ' 0' AND NOT value == '0'")).firstMatch.waitForExistence(timeout: 30))
        tap("inbox")
        XCTAssert(app.buttons["guest-file"].firstMatch.waitForExistence(timeout: 20))
        sleep(2)
        snap("v10-eingang")
        app.buttons["guest-file"].firstMatch.tap()
        sleep(2)
        snap("v11-gast-foto")
        tap("accept-file")
        XCTAssert(app.buttons["accept-all"].waitForExistence(timeout: 30))
        app.buttons["guest-file"].firstMatch.tap()
        tap("reject-file")
        app.buttons.matching(NSPredicate(format: "label == 'Ablehnen' AND identifier != 'reject-file'")).firstMatch.tap()
        XCTAssert(app.staticTexts["Nichts im Eingang"].waitForExistence(timeout: 30))
        snap("v12-eingang-leer")
        leavePage(app)

        // Trusted contact.
        app.buttons["menu"].firstMatch.tap()
        sleep(1)
        snap("v13-menue")
        tap("menu-account")
        tap("account-trusted")
        snap("v14-vertrauensperson")
        tap("trusted-choose")
        type(guest, into: "person-email")
        tap("find-person")
        tap("trusted-next", timeout: 20)
        snap("v15-wartezeit")
        tap("trusted-save")
        // Only asked for when the last sign-in is a while ago.
        if app.secureTextFields["confirm-password"].waitForExistence(timeout: 4) { confirmPassword() }
        XCTAssert(app.descendants(matching: .any)["trusted-contact"].firstMatch.waitForExistence(timeout: 20))
        snap("v16-festgelegt")
        try leave("1", as: "trusted")
        _ = try read("asked")
        XCUIDevice.shared.press(.home)
        sleep(1)
        app.activate()
        XCTAssert(app.buttons["reject-access"].waitForExistence(timeout: 60))
        snap("v17-anfrage")
        tap("reject-access")
        XCTAssert(app.buttons["reject-access"].waitForNonExistence(timeout: 30))
        try leave("1", as: "rejected")
    }

    @MainActor func testSharingMoreGuest() throws {
        continueAfterFailure = false
        try XCTSkipIf(address == nil || place == nil)
        launch()
        _ = try read("owner-ready", timeout: 400)
        try leave(try setUpAccount(), as: "guest")
        if !app.buttons["menu"].firstMatch.isHittable { closeSheet() }
        _ = try read("commented", timeout: 500)
        openAlbum("Sommer am See")
        frontGrid.cells.element(boundBy: 0).tap()
        tap("like-photo")
        sleep(1)
        snap("w01-foto")
        tap("comments")
        XCTAssert(app.descendants(matching: .any)["comment"].firstMatch.waitForExistence(timeout: 60))
        type("Wunderbar!", into: "comment-text")
        tap("send-comment")
        sleep(4)
        try leave("1", as: "answered")
        closeSheet()
        goBack()

        _ = try read("trusted", timeout: 400)
        leavePage(app)
        app.buttons["menu"].firstMatch.tap()
        tap("menu-account")
        tap("account-trusted")
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'trusted-' AND identifier CONTAINS '@'")).firstMatch.tap()
        XCTAssert(app.buttons["trusted-request"].waitForExistence(timeout: 20))
        snap("w02-zugang")
        tap("trusted-request")
        app.buttons["Anfragen"].firstMatch.tap()
        XCTAssert(app.buttons["trusted-request"].waitForNonExistence(timeout: 20))
        XCTAssertFalse(app.buttons["trusted-claim"].exists)
        snap("w03-wartet")
        try leave("1", as: "asked")
        _ = try read("rejected")
        goBack()
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'trusted-' AND identifier CONTAINS '@'")).firstMatch.tap()
        tap("trusted-request", timeout: 20)
        app.buttons["Anfragen"].firstMatch.tap()
        XCTAssert(app.descendants(matching: .any)["form-error"].firstMatch.waitForExistence(timeout: 20))
        snap("w04-abgelehnt")
    }

    /// Not a test: fills an empty simulator, so that somebody can look at the app. Leaves the account in a note.
    @MainActor func testPrepareForLooking() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipIf(address == nil || environment["PREPARE_NOTE"] == nil)
        isQuiet = true
        launch()
        let mark = UUID().uuidString.lowercased().prefix(4)
        let person = try setUpAccount(email: "anna-\(mark)@example.org")
        app.terminate()
        launch()
        let email = "ansehen-\(mark)@example.org"
        let words = try setUpBackup(email: email, timeout: 900)
        let note = ["E-Mail: \(email)", "Passwort: \(password)", "Recovery Key: \(words.joined(separator: " "))", "Anna: \(person)"].joined(separator: "\n")
        try note.write(toFile: XCTUnwrap(environment["PREPARE_NOTE"]), atomically: true, encoding: .utf8)
        closeSheet()
        createAlbum("Wochenende in München", photos: 6)
        openAlbum("Wochenende in München")
        tap("share-album")
        tap("invite-person")
        type(person, into: "person-email")
        app.segmentedControls.buttons["Auch hinzufügen"].tap()
        tap("find-person")
        app.swipeUp()
        tap("code-equal", timeout: 20)
        tap("send-invite", timeout: 20)
        XCTAssert(app.buttons["person-\(person)"].waitForExistence(timeout: 30))
        tap("new-link")
        type("Oma", into: "link-label")
        tap("create-link")
        XCTAssert(app.descendants(matching: .any)["link-url"].firstMatch.waitForExistence(timeout: 20))
    }

    /// The pages of sharing in every look, with pictures and an audit of each.
    @MainActor func testSharingLooks() throws {
        continueAfterFailure = true
        try XCTSkipIf(address == nil)
        launch()
        isQuiet = true
        let person = try setUpAccount()
        app.terminate()
        launch()
        try setUpAccount()
        createAlbum("Sommer am See", photos: 3)
        openAlbum("Sommer am See")
        tap("share-album")
        tap("invite-person")
        type(person, into: "person-email")
        tap("find-person")
        app.swipeUp()
        tap("code-equal", timeout: 20)
        tap("send-invite", timeout: 20)
        XCTAssert(app.buttons["person-\(person)"].waitForExistence(timeout: 30))
        tap("new-link")
        type("Oma", into: "link-label")
        tap("create-link")
        XCTAssert(app.descendants(matching: .any)["link-url"].firstMatch.waitForExistence(timeout: 20))
        isQuiet = false

        let german = ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]
        let looks: [(name: String, arguments: [String], orientation: UIDeviceOrientation, isDark: Bool)] = [
            ("dunkel", german, .portrait, true),
            ("gross", german + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"], .portrait, false),
            ("en", ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"], .portrait, false), ("quer", german, .landscapeLeft, false),
        ]
        defer {
            XCUIDevice.shared.appearance = .light
            XCUIDevice.shared.orientation = .portrait
        }
        for look in looks {
            XCUIDevice.shared.appearance = look.isDark ? .dark : .light
            launch(look.arguments)
            XCUIDevice.shared.orientation = look.orientation
            func page(_ name: String) throws {
                snap("x-\(look.name)-\(name)")
                try audit("\(look.name) \(name)")
            }
            func open(_ id: String) {
                let button = app.buttons[id].firstMatch
                XCTAssert(button.waitForExistence(timeout: 15), "\(look.name) \(id)")
                for _ in 0..<8 where !button.isHittable || button.frame.midY > app.frame.maxY - 50 { app.swipeUp(velocity: .slow) }
                button.tap()
                sleep(1)
            }
            openAlbum("Sommer am See")
            open("share-album")
            try page("1-teilen")
            open("person-\(person)")
            try page("2-person")
            open("person-code")
            sleep(1)
            try page("3-code")
            goBack()
            goBack()
            open("link-Oma")
            try page("4-link")
            open("another-link")
            open("link-more")
            try page("5-neuer-link")
            goBack()
            open("tv")
            try page("6-fernseher")
            goBack()
            open("auto-share")
            try page("7-automatisch")
            closeSheet()
            try panels(album: "Sommer am See") { try page("10-\($0)") }
            leavePage(app)
            app.buttons.matching(identifier: "menu").allElementsBoundByIndex.first { $0.isHittable }?.tap()
            open("menu-people")
            try page("8-personen")
            goBack()
            open("menu-account")
            open("account-trusted")
            try page("9-vertrauensperson")
            closeSheet()
        }
    }
}
