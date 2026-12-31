import notify
import XCTest

/// Changes what is locked in the simulator and puts it back at the end. Needs an album with at least one photo.
final class LockWalkthroughTests: XCTestCase {
    @MainActor private var app: XCUIApplication { XCUIApplication() }

    override func setUp() { continueAfterFailure = false }

    @MainActor private func snap(_ name: String) {
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
    }

    @MainActor private func launch() {
        let app = app
        app.launchArguments = ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]
        app.launch()
    }

    @MainActor private func openLockPage() {
        app.buttons.matching(identifier: "menu").allElementsBoundByIndex.first { $0.isHittable }?.tap()
        let row = app.buttons["menu-lock"]
        XCTAssert(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssert(app.switches["lock-app"].waitForExistence(timeout: 5))
        sleep(1)
    }

    @MainActor func testAppLock() {
        enroll()
        launch()
        XCTAssert(app.buttons["menu"].firstMatch.waitForExistence(timeout: 15))
        openLockPage()
        let toggle = app.switches["lock-app"]
        toggle.tap()
        showFace()
        XCTAssertEqual(toggle.value as? String, "1")
        snap("lock-1-seite")

        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        let unlock = app.buttons["unlock"]
        XCTAssert(unlock.waitForExistence(timeout: 5))
        XCTAssertFalse(toggle.isHittable, "everything behind it is out of reach")
        showFace(matching: false)
        snap("lock-2-zu")
        app.terminate()

        launch()
        XCTAssert(unlock.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["tab-photos"].exists, "nothing is built before the key")
        showFace()
        XCTAssert(app.buttons["tab-photos"].waitForExistence(timeout: 10))
        XCTAssertFalse(unlock.exists)

        openLockPage()
        toggle.tap()
        showFace()
        XCTAssertEqual(toggle.value as? String, "0")
    }

    // MARK: Albums

    @MainActor private var grids: XCUIElementQuery { app.collectionViews.matching(identifier: "photoGrid") }
    /// The photos of the overview stay below.
    @MainActor private var albumGrid: XCUIElement { grids.allElementsBoundByIndex.last { $0.cells.firstMatch.isHittable } ?? app.collectionViews["none"] }

    @MainActor private func tile(_ title: String, _ value: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ AND value BEGINSWITH %@", title, value)).firstMatch
    }

    @MainActor private func showAlbums(until tile: XCUIElement) {
        app.buttons["tab-albums"].tap()
        for _ in 0..<8 where !(tile.exists && tile.isHittable) { app.swipeUp(velocity: .slow) }
    }

    /// Left over from a run that was cut off.
    @MainActor private func unlockAll() {
        openLockPage()
        let unlock = app.buttons.matching(NSPredicate(format: "label ENDSWITH 'aufheben' AND label BEGINSWITH 'Sperre von'")).firstMatch
        for _ in 0..<8 where unlock.exists {
            unlock.tap()
            showFace()
        }
        XCTAssertFalse(unlock.exists)
        leavePanel(app)
    }

    @MainActor private func add(_ photo: XCUIElement, to title: String, isNew: Bool) {
        photo.press(forDuration: 0.8)
        app.buttons["Album"].firstMatch.tap()
        let new = app.buttons["new-album"]
        XCTAssert(new.waitForExistence(timeout: 5))
        sleep(1)
        if isNew {
            new.tap()
            XCTAssert(app.textFields["album-name"].waitForExistence(timeout: 5))
            app.textFields["album-name"].typeText(title)
            app.buttons["Anlegen und hinzufügen"].tap()
        } else {
            app.textFields["Alben durchsuchen"].tap()
            app.textFields["Alben durchsuchen"].typeText(title)
            sleep(1)
            app.buttons.matching(NSPredicate(format: "label == %@", title)).allElementsBoundByIndex.first { $0.isHittable }?.tap()
        }
        XCTAssert(new.waitForNonExistence(timeout: 10))
    }

    @MainActor private func lockAlbum() {
        app.buttons["Mehr"].firstMatch.tap()
        app.buttons["Album sperren"].firstMatch.tap()
        snap("lock-3-frage")
        app.alerts.buttons["Sperren"].tap()
        showFace()
        XCTAssert(albumGrid.cells.firstMatch.waitForExistence(timeout: 10), "stays open for the one who locked it")
    }

    @MainActor private func leaveAndReturn() {
        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        XCTAssert(app.buttons["leave-album"].waitForExistence(timeout: 5))
        showFace(matching: false)
    }

    @MainActor private func cancelKey() {
        let cancel = board.buttons.matching(NSPredicate(format: "label IN {'Cancel', 'Abbrechen'}")).firstMatch
        if cancel.waitForExistence(timeout: 3) { cancel.tap() }
        sleep(1)
    }

    @MainActor private var board: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.springboard") }

    @MainActor private func openLocked(_ title: String) {
        let locked = tile(title, "Gesperrt")
        showAlbums(until: locked)
        locked.tap()
        showFace()
        XCTAssert(albumGrid.cells.firstMatch.waitForExistence(timeout: 10))
    }

    /// The key first, then the system asks as well.
    @MainActor private func deleteLocked(_ title: String) {
        app.buttons["Mehr"].firstMatch.tap()
        app.buttons["Album löschen"].firstMatch.tap()
        XCTAssert(app.alerts["Album löschen?"].waitForExistence(timeout: 5))
        snap("lock-8-loeschen")
        app.alerts.buttons["Album löschen"].tap()
        sleep(1)
        showFace(matching: false)
        cancelKey()
        XCTAssert(albumGrid.cells.firstMatch.exists, "not without the key")
        if app.alerts.buttons["OK"].exists { app.alerts.buttons["OK"].tap() }

        app.buttons["Mehr"].firstMatch.tap()
        app.buttons["Album löschen"].firstMatch.tap()
        app.alerts.buttons["Album löschen"].tap()
        showFace()
        let delete = board.alerts.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'delete' OR label CONTAINS[c] 'löschen'")).firstMatch
        XCTAssert(delete.waitForExistence(timeout: 10))
        delete.tap()
        XCTAssert(pageTop(app, title).waitForNonExistence(timeout: 10))
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch.exists)
    }

    @MainActor func testLockedAlbum() throws {
        enroll()
        launch()
        XCTAssert(app.buttons["menu"].firstMatch.waitForExistence(timeout: 15))
        unlockAll()

        let title = "Sperre \(Int.random(in: 1000...9999))"
        // The title of a day says how many there are, such as "Mittwoch, 30. Dezember, 35".
        let day = grids.firstMatch.staticTexts.matching(NSPredicate(format: "label MATCHES '.*, [0-9]+'")).firstMatch
        let before = try XCTUnwrap(Int(day.label.split(separator: " ").last ?? ""))
        try XCTSkipIf(before < 3, "Needs several photos on the newest day")
        add(grids.firstMatch.cells.element(boundBy: 1), to: title, isNew: true)
        showAlbums(until: tile(title, "1 Foto"))
        tile(title, "1 Foto").tap()
        XCTAssert(pageTop(app, title).waitForExistence(timeout: 5))
        XCTAssert(albumGrid.cells.firstMatch.waitForExistence(timeout: 10))
        lockAlbum()

        // Left with an open photo: closed, and the way out leads to the closed album.
        albumGrid.cells.firstMatch.tap()
        sleep(1)
        leaveAndReturn()
        snap("lock-4-album-zu")
        cancelKey()
        app.buttons["leave-album"].tap()
        XCTAssert(app.buttons["open-album"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["delete"].exists)
        leavePage(app)
        XCTAssert(tile(title, "Gesperrt").waitForExistence(timeout: 5))
        snap("lock-5-alben")
        app.buttons["tab-photos"].tap()
        sleep(1)
        XCTAssertEqual(day.label.split(separator: " ").last.flatMap { Int($0) }, before - 1, "not in the overview")

        openLocked(title)
        app.buttons["Mehr"].firstMatch.tap()
        app.buttons["Sperre aufheben"].firstMatch.tap()
        showFace()
        leavePage(app)
        XCTAssert(tile(title, "1 Foto").waitForExistence(timeout: 5))
        XCTAssertFalse(tile(title, "Gesperrt").exists)
        tile(title, "1 Foto").tap()
        lockAlbum()
        deleteLocked(title)
    }

    /// Whatever lies above a locked album goes with it. Needs the burst and a video, see README.md.
    @MainActor func testNothingOfALockedAlbumStays() {
        enroll()
        launch()
        XCTAssert(app.buttons["menu"].firstMatch.waitForExistence(timeout: 15))
        unlockAll()

        let title = "Sperre \(Int.random(in: 1000...9999))"
        app.buttons["tab-search"].tap()
        app.buttons["Videos"].firstMatch.tap()
        XCTAssert(pageTop(app, "Videos").waitForExistence(timeout: 5))
        XCTAssert(albumGrid.cells.firstMatch.waitForExistence(timeout: 10))
        add(albumGrid.cells.firstMatch, to: title, isNew: true)
        leavePage(app)
        app.buttons["tab-photos"].tap()
        let burst = grids.firstMatch.cells.matching(NSPredicate(format: "label CONTAINS '11. Juni 2026' AND label ENDSWITH ', Stapel'")).firstMatch
        for _ in 0..<60 where !(burst.exists && burst.isHittable) { app.swipeUp(velocity: .slow) }
        add(burst, to: title, isNew: false)
        showAlbums(until: app.buttons[title].firstMatch)
        app.buttons[title].firstMatch.tap()
        XCTAssert(pageTop(app, title).waitForExistence(timeout: 5))
        XCTAssert(albumGrid.cells.firstMatch.waitForExistence(timeout: 10))
        lockAlbum()

        let photo = "label BEGINSWITH 'Foto'"
        func openPhoto(_ kind: String = photo) {
            let cell = albumGrid.cells.matching(NSPredicate(format: kind)).firstMatch
            XCTAssert(cell.waitForExistence(timeout: 10))
            cell.tap()
            XCTAssert(app.buttons["share"].waitForExistence(timeout: 5))
            sleep(1)
        }
        let info = app.descendants(matching: .any)["info-file"].firstMatch
        let compare = app.descendants(matching: .any)["compare"].firstMatch
        func openStack() {
            openPhoto()
            app.buttons["open-stack"].tap()
            XCTAssert(app.buttons["compare-stack"].waitForExistence(timeout: 10))
            sleep(1)
        }
        func openEditor() {
            XCTAssert(app.buttons["edit"].firstMatch.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            app.buttons["edit"].firstMatch.tap()
            XCTAssert(app.buttons["edit-tool-crop"].waitForExistence(timeout: 20))
        }
        let screens: [(String, () -> Void)] = [
            ("stapel", openStack),
            ("stapel-foto", { openStack(); self.app.images.allElementsBoundByIndex.last { $0.isHittable }?.tap(); sleep(1) }),
            ("vergleich", { openStack(); self.app.buttons["compare-stack"].tap(); XCTAssert(compare.waitForExistence(timeout: 5)); sleep(1) }),
            ("info", {
                openPhoto()
                self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).press(forDuration: 0.05, thenDragTo: self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
                XCTAssert(info.waitForExistence(timeout: 5))
            }),
            ("editor", { openPhoto(); openEditor() }),
        ]
        for (name, open) in screens {
            open()
            snap("lock-6-\(name)")
            leaveAndReturn()
            cancelKey()
            app.buttons["leave-album"].tap()
            XCTAssert(app.buttons["open-album"].waitForExistence(timeout: 5), name)
            sleep(1)
            snap("lock-6-\(name)-zu")
            for left in [compare, info, app.buttons["compare-stack"], app.buttons["edit-cancel"], app.buttons["share"]] { XCTAssertFalse(left.exists, name) }
            XCTAssertFalse(albumGrid.exists, name)
            XCTAssert(app.buttons["open-album"].isHittable, "\(name): who has just said no is not asked again")
            app.buttons["open-album"].tap()
            showFace()
            XCTAssert(albumGrid.cells.firstMatch.waitForExistence(timeout: 10), name)
        }

        // Something that is not saved is not thrown away without a word.
        openPhoto()
        openEditor()
        app.buttons["edit-tool-crop"].tap()
        app.buttons["edit-turn"].tap()
        XCTAssert(app.buttons["edit-undo"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        leaveAndReturn()
        cancelKey()
        app.buttons["leave-album"].tap()
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Hier sind noch Änderungen offen'")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["edit-cancel"].exists, "the photo stays covered")
        snap("lock-7-offene-aenderung")
        app.buttons["unlock"].tap()
        showFace()
        XCTAssert(app.buttons["edit-undo"].waitForExistence(timeout: 5))
        XCTAssert(app.buttons["edit-undo"].isEnabled, "the change is still there")
        app.buttons["edit-cancel"].tap()
        app.alerts.buttons["Verwerfen"].firstMatch.tap()
        XCTAssert(app.buttons["share"].waitForExistence(timeout: 5))
        app.buttons["Zurück"].firstMatch.tap()

        // A picture out of a video would be a new photo without a lock.
        openPhoto("label BEGINSWITH 'Video'")
        openEditor()
        app.buttons["edit-tool-trim"].tap()
        app.buttons["edit-still"].tap()
        XCTAssert(app.alerts["Ohne Sperre sichern?"].waitForExistence(timeout: 5))
        snap("lock-7b-ohne-sperre")
        app.alerts.buttons["Abbrechen"].firstMatch.tap()
        app.buttons["edit-cancel"].tap()
        XCTAssert(app.buttons["share"].waitForExistence(timeout: 5))
        app.buttons["Zurück"].firstMatch.tap()
        deleteLocked(title)
    }

    // MARK: Update

    private static let updated = "Sperre vor dem Update"

    private func skipWithoutUpdate() throws { try XCTSkipIf(ProcessInfo.processInfo.environment["UPDATE_NOTE"] == nil, "Only for the update test") }

    /// Runs with an app that wrote the list of locks without encryption, see README.md.
    @MainActor func testLockBeforeUpdate() throws {
        try skipWithoutUpdate()
        enroll()
        launch()
        let next = app.buttons["Weiter"].firstMatch
        if next.waitForExistence(timeout: 5) {
            next.tap()
            let allow = board.alerts.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'full access' OR label CONTAINS[c] 'alle fotos'")).firstMatch
            XCTAssert(allow.waitForExistence(timeout: 10))
            sleep(1)
            allow.tap()
        }
        XCTAssert(app.buttons["menu"].firstMatch.waitForExistence(timeout: 15))
        add(grids.firstMatch.cells.element(boundBy: 1), to: Self.updated, isNew: true)
        showAlbums(until: tile(Self.updated, "1 Foto"))
        tile(Self.updated, "1 Foto").tap()
        XCTAssert(pageTop(app, Self.updated).waitForExistence(timeout: 5))
        lockAlbum()
    }

    @MainActor func testLockAfterUpdate() throws {
        try skipWithoutUpdate()
        launch()
        XCTAssert(app.buttons["menu"].firstMatch.waitForExistence(timeout: 15), "nothing says that the locks are lost")
        let locked = tile(Self.updated, "Gesperrt")
        showAlbums(until: locked)
        XCTAssert(locked.exists)
        snap("lock-9-nach-update")
        // Now from the encrypted file.
        launch()
        openLocked(Self.updated)
        deleteLocked(Self.updated)
    }
}

/// The simulator listens to the same messages as its menu "Features, Face ID".
func enroll() {
    var token: Int32 = 0
    notify_register_check("com.apple.BiometricKit.enrollmentChanged", &token)
    notify_set_state(token, 1)
    notify_post("com.apple.BiometricKit.enrollmentChanged")
    notify_cancel(token)
}

@MainActor func showFace(matching: Bool = true) {
    sleep(2)
    // The question may come late, a face that nobody waits for does nothing. A wrong one counts every time.
    for _ in 0..<(matching ? 3 : 1) {
        notify_post(matching ? "com.apple.BiometricKit_Sim.pearl.match" : "com.apple.BiometricKit_Sim.pearl.nomatch")
        sleep(2)
    }
}
