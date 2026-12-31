import XCTest

/// Needs photos in the simulator and granted photo access, see ios/README.md.
final class WalkthroughTests: XCTestCase {
    @MainActor private lazy var app = XCUIApplication()

    @MainActor private func launch(_ arguments: [String] = ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]) {
        continueAfterFailure = false
        if XCUIDevice.shared.orientation != .portrait { XCUIDevice.shared.orientation = .portrait }
        app.launchArguments = arguments
        app.launch()
        let next = app.buttons.matching(NSPredicate(format: "label IN {'Weiter', 'Continue'}")).firstMatch
        guard next.waitForExistence(timeout: 3) else { return }
        snap("0-willkommen")
        next.tap()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'full access' OR label CONTAINS[c] 'allen' OR label CONTAINS[c] 'vollen'")).firstMatch
        if allow.waitForExistence(timeout: 20) {
            sleep(1)
            allow.tap()
        }
    }

    @MainActor private func snap(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor private func drag(from: CGFloat, to: CGFloat) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)))
    }

    /// Next to the bar at the bottom, which covers the middle of the screen in landscape.
    @MainActor private func scrollOn() {
        grid.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.75)).press(forDuration: 0.05, thenDragTo: grid.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.25)))
    }

    @MainActor private var grid: XCUIElement { app.collectionViews["photoGrid"].firstMatch }

    @MainActor func testGridZoomAndSelection() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label MATCHES '[A-Zä][a-zä]+ [0-9]{4}'")).firstMatch.waitForExistence(timeout: 5))
        sleep(1)
        snap("1-fotos")
        // The app remembers the last size, so the number of steps to the year view varies.
        for _ in 0..<4 where !app.staticTexts["2026"].exists {
            // Not at the edge, where the bar at the bottom would take a finger.
            let middle = grid.cells.allElementsBoundByIndex.min { abs($0.frame.midY - app.frame.midY) < abs($1.frame.midY - app.frame.midY) }
            middle?.pinch(withScale: 0.4, velocity: -2)
            sleep(1)
        }
        snap("2-rausgezoomt")
        XCTAssert(app.staticTexts["2026"].exists)
        grid.swipeUp()
        snap("3-scrollen")
        grid.swipeDown(velocity: .fast)
        grid.cells.element(boundBy: 12).pinch(withScale: 3, velocity: 3)
        sleep(1)
        snap("4-reingezoomt")
        // A day with many photos fills the screen, its title is further up or down.
        let day = app.buttons.matching(NSPredicate(format: "label ENDSWITH ' auswählen'")).firstMatch
        for _ in 0..<8 where !day.exists { grid.swipeUp(velocity: .slow) }
        day.tap()
        XCTAssert(app.buttons["Fertig"].waitForExistence(timeout: 3))
        snap("5-auswahl")
        app.buttons["Fertig"].tap()
        XCTAssert(app.buttons["Alben"].waitForExistence(timeout: 3))
    }

    @MainActor func testPhotoView() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        // The photos that come with the simulator. Other tests leave newer ones.
        let photo = grid.cells.matching(NSPredicate(format: "label CONTAINS 'Juni 2026'")).element(boundBy: 1)
        for _ in 0..<40 where !(photo.exists && photo.isHittable) { scrollOn() }
        photo.tap()
        XCTAssert(app.buttons["Teilen"].waitForExistence(timeout: 5))
        sleep(1)
        snap("6-foto")
        let favorite = app.buttons["Favorit"]
        let wasFavorite = favorite.isSelected
        favorite.tap()
        XCTAssert(favorite.wait(for: \.isSelected, toEqual: !wasFavorite, timeout: 5))
        favorite.tap()
        XCTAssert(favorite.wait(for: \.isSelected, toEqual: wasFavorite, timeout: 5))
        let time = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]{2}:[0-9]{2}'")).firstMatch.label
        app.swipeLeft()
        XCTAssert(app.staticTexts[time].waitForNonExistence(timeout: 5))
        snap("6b-naechstes")
        XCTAssertFalse(app.staticTexts["Informationen"].exists || app.buttons["Informationen"].exists)
        let info = app.descendants(matching: .any)["info-file"].firstMatch
        let close = app.buttons["Schließen"]
        let dates = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Juni 2026'"))
        let datesBefore = dates.count
        drag(from: 0.55, to: 0.3)
        XCTAssert(info.waitForExistence(timeout: 5))
        XCTAssertEqual(dates.count, datesBefore, "The date is in the title and not repeated")
        sleep(1)
        snap("7-informationen")
        if close.exists {
            // Landscape and very large text use a sheet.
            close.tap()
            XCTAssert(info.waitForNonExistence(timeout: 5))
        } else {
            drag(from: 0.2, to: 0.45)
            XCTAssert(info.waitForNonExistence(timeout: 5))
            // The bar can be pulled too, and swiping sideways keeps the information open.
            let bar = app.buttons["favorite"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            bar.press(forDuration: 0.05, thenDragTo: bar.withOffset(CGVector(dx: 0, dy: -250)))
            XCTAssert(info.waitForExistence(timeout: 5))
            XCTAssertEqual(favorite.isSelected, wasFavorite)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.3)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.3)))
            XCTAssert(app.staticTexts[time].waitForExistence(timeout: 5))
            XCTAssert(info.exists)
            snap("7b-informationen-voriges")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
            XCTAssert(info.waitForNonExistence(timeout: 5))
            // A short pull is not enough, and pulling the list itself down closes it.
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -50)), withVelocity: .slow, thenHoldForDuration: 0.3)
            sleep(1)
            XCTAssertFalse(info.exists)
            app.buttons["Mehr"].firstMatch.tap()
            app.buttons["Informationen"].tap()
            XCTAssert(info.waitForExistence(timeout: 5))
            // From the line that opens the map, which must stay closed.
            let place = app.buttons["info-place"].firstMatch
            if place.exists {
                let line = place.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                line.press(forDuration: 0.05, thenDragTo: line.withOffset(CGVector(dx: 0, dy: 130)))
            } else { drag(from: 0.8, to: 0.95) }
            XCTAssert(info.waitForNonExistence(timeout: 5))
            sleep(1)
            XCTAssertEqual(app.state, .runningForeground, "Pulling opened the map")
            // Zoomed in, the same movement moves the photo.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).doubleTap()
            sleep(1)
            drag(from: 0.55, to: 0.3)
            sleep(1)
            XCTAssertFalse(info.exists)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).doubleTap()
            sleep(1)
            // Full screen: one tap hides everything, pulling up brings bar and information back.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap()
            XCTAssert(app.buttons["share"].waitForNonExistence(timeout: 5))
            snap("7c-vollbild")
            drag(from: 0.55, to: 0.3)
            XCTAssert(info.waitForExistence(timeout: 5))
            XCTAssert(app.buttons["share"].exists)
        }
        app.buttons["Zurück"].tap()
        XCTAssert(app.buttons["Alben"].waitForExistence(timeout: 3))
    }

    @MainActor func testAlbumsSearchAndMenu() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        let shown = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[A-Zä][a-zä]+ [0-9]{4}'")).firstMatch
        XCTAssert(shown.waitForExistence(timeout: 5))
        let month = shown.label
        app.buttons["Alben"].tap()
        let title = "Test \(Int.random(in: 1000...9999))"
        app.buttons["Neues Album"].firstMatch.tap()
        let name = app.textFields["album-name"]
        XCTAssert(name.waitForExistence(timeout: 5))
        sleep(1)
        snap("8a-neues-album")
        XCTAssertFalse(app.buttons["Anlegen"].isEnabled)
        name.typeText(title)
        app.buttons["Anlegen"].tap()
        XCTAssert(app.buttons[title].waitForExistence(timeout: 8))
        snap("8-alben")
        app.buttons[title].tap()
        XCTAssert(app.staticTexts["Hier ist noch nichts"].waitForExistence(timeout: 5))
        snap("9-leeres-album")
        pageTop(app).buttons["Mehr"].tap()
        app.buttons["Album löschen"].tap()
        confirmInSystemDialog()
        XCTAssert(app.buttons["Suche"].waitForExistence(timeout: 5))
        app.buttons["Suche"].tap()
        sleep(1)
        snap("10-suche")
        app.textFields["Fotos durchsuchen"].tap()
        app.textFields["Fotos durchsuchen"].typeText(month)
        XCTAssert(app.buttons["Alle"].waitForExistence(timeout: 5))
        sleep(1)
        snap("11-treffer")
        app.buttons["Suche leeren"].tap()
        app.swipeDown()
        app.buttons["Karte"].firstMatch.tap()
        if app.buttons["Karte anzeigen"].waitForExistence(timeout: 5) {
            snap("12-karte-hinweis")
            app.buttons["Karte anzeigen"].tap()
        }
        sleep(4)
        snap("13-karte")
        leavePage(app)
        app.buttons["Fotos"].tap()
        app.buttons["menu"].firstMatch.tap()
        XCTAssert(app.buttons["setup-backup"].waitForExistence(timeout: 5) || app.buttons["menu-account"].exists)
        sleep(1)
        snap("14-menue")
        app.buttons["Über die App"].tap()
        XCTAssert(app.staticTexts["Freie Software unter der AGPL-3.0."].waitForExistence(timeout: 3))
        sleep(1)
        snap("14b-ueber")
        app.buttons["Zurück"].tap()
    }

    @MainActor private func confirmInSystemDialog() {
        let button = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Delete' OR label BEGINSWITH 'Löschen'")).firstMatch
        XCTAssert(button.waitForExistence(timeout: 5))
        // The system ignores taps while its dialog is still appearing.
        sleep(1)
        button.tap()
        if !button.waitForNonExistence(timeout: 3) { button.tap() }
    }

    @MainActor func testAlbumFromStartToEnd() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        let title = "Reise \(Int.random(in: 1000...9999))"
        grid.cells.element(boundBy: 1).press(forDuration: 0.8)
        XCTAssert(app.staticTexts["1 ausgewählt"].waitForExistence(timeout: 3))
        grid.cells.element(boundBy: 2).tap()
        XCTAssert(app.staticTexts["2 ausgewählt"].waitForExistence(timeout: 3))
        app.buttons["Album"].tap()
        let name = app.textFields["album-name"]
        let new = app.buttons["new-album"]
        // Without any album the panel starts with the name field.
        if new.waitForExistence(timeout: 3) {
            sleep(1)
            snap("18-album-waehlen")
            new.tap()
        }
        XCTAssert(name.waitForExistence(timeout: 5))
        name.typeText(title)
        sleep(1)
        snap("19-album-anlegen")
        app.buttons["Anlegen und hinzufügen"].tap()
        XCTAssert(app.staticTexts["Zu „\(title)“ hinzugefügt"].waitForExistence(timeout: 5))
        snap("20-nach-anlegen")

        app.buttons["Alben"].tap()
        let tile = app.buttons[title]
        XCTAssert(tile.waitForExistence(timeout: 5))
        tile.tap()
        XCTAssert(pageTop(app, title).waitForExistence(timeout: 5))
        let photos = app.collectionViews.matching(identifier: "photoGrid").allElementsBoundByIndex.last!
        XCTAssertEqual(photos.cells.count, 2)
        snap("21-album")
        photos.cells.firstMatch.tap()
        // The album already holds this photo, so it is marked and cannot be chosen again.
        app.buttons["album"].firstMatch.tap()
        let chosen = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value == 'Schon drin'", title)).firstMatch
        XCTAssert(chosen.waitForExistence(timeout: 5))
        XCTAssertNotEqual(chosen.elementType, .button)
        sleep(1)
        snap("21b-schon-drin")
        leavePanel(app)
        XCTAssert(chosen.waitForNonExistence(timeout: 5))
        app.buttons["Mehr"].firstMatch.tap()
        app.buttons["Aus Album entfernen"].tap()
        sleep(2)
        snap("22-entfernt")
        app.buttons["Zurück"].firstMatch.tap()
        XCTAssert(pageTop(app, title).waitForExistence(timeout: 5))
        pageTop(app, title).buttons["Mehr"].tap()
        app.buttons["Album löschen"].tap()
        confirmInSystemDialog()
        XCTAssert(pageTop(app, title).waitForNonExistence(timeout: 5))
        XCTAssertFalse(tile.exists)
        snap("23-geloescht")
    }

    /// The panel with enough albums for the search field. Removes its albums again.
    @MainActor func testAlbumSearch() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        app.buttons["tab-albums"].tap()
        deleteOwnAlbums()
        let mark = "Suche \(Int.random(in: 1000...9999))"
        let names = ["Berge", "Garten", "Hamburg", "Herbst", "Konzert", "Küche", "Santorin", "Sommer am See", "Winter"].map { "\($0) \(mark)" }
        for name in names {
            app.buttons["Neues Album"].firstMatch.tap()
            XCTAssert(app.textFields["album-name"].waitForExistence(timeout: 5))
            app.textFields["album-name"].typeText(name + "\n")
            XCTAssert(app.textFields["album-name"].waitForNonExistence(timeout: 5))
        }
        app.buttons["tab-photos"].tap()
        for (index, name) in names.prefix(5).enumerated() {
            grid.cells.element(boundBy: index + 2).tap()
            app.buttons["album"].firstMatch.tap()
            // The album list behind the panel has a tile with the same name.
            XCTAssert(app.buttons["new-album"].waitForExistence(timeout: 5))
            sleep(1)
            if index == 3 { snap("18a-viele-alben") }
            app.textFields["Alben durchsuchen"].tap()
            app.textFields["Alben durchsuchen"].typeText(name)
            sleep(1)
            let tile = try XCTUnwrap(app.buttons.matching(NSPredicate(format: "label == %@", name)).allElementsBoundByIndex.first { $0.isHittable })
            tile.tap()
            XCTAssert(app.buttons["new-album"].waitForNonExistence(timeout: 5))
            app.buttons["Zurück"].firstMatch.tap()
        }
        grid.cells.element(boundBy: 1).tap()
        app.buttons["album"].firstMatch.tap()
        let search = app.textFields["Alben durchsuchen"]
        XCTAssert(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("Sommer am Meer")
        XCTAssert(app.staticTexts["Kein Album heißt so."].waitForExistence(timeout: 5))
        app.buttons["Suche leeren"].tap()
        search.typeText("am see")
        XCTAssert(app.staticTexts["Kein Album heißt so."].waitForNonExistence(timeout: 5))
        sleep(1)
        snap("18b-alben-suche")
        leavePanel(app)
        app.buttons["Zurück"].firstMatch.tap()
        app.buttons["tab-albums"].tap()
        sleep(1)
        snap("8b-alben-voll")
        for name in names.prefix(5) {
            let tile = app.buttons.matching(NSPredicate(format: "label == %@ AND value BEGINSWITH '1 Foto'", name)).firstMatch
            for _ in 0..<8 where !tile.exists { app.swipeUp(velocity: .slow) }
            XCTAssert(tile.exists, "\(name) has its photo")
        }
        deleteOwnAlbums()
    }

    @MainActor private func deleteOwnAlbums() {
        let own = app.buttons.matching(NSPredicate(format: "label MATCHES '.* Suche [0-9]{4}' AND NOT value CONTAINS 'Gesperrt'")).firstMatch
        while own.exists {
            let name = own.label
            own.tap()
            pageTop(app, name).buttons["Mehr"].tap()
            app.buttons["Album löschen"].tap()
            confirmInSystemDialog()
            XCTAssert(pageTop(app, name).waitForNonExistence(timeout: 5))
            sleep(1)
        }
    }

    @MainActor func testDate() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        grid.cells.element(boundBy: 2).tap()
        app.buttons["Mehr"].firstMatch.tap()
        app.buttons["Datum ändern"].tap()
        XCTAssert(app.datePickers.firstMatch.waitForExistence(timeout: 5))
        snap("24-datum")
        app.buttons["Schließen"].firstMatch.tap()
        XCTAssert(app.datePickers.firstMatch.waitForNonExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        sleep(1)
        snap("25-foto-gross")
    }

    @MainActor func testVideo() throws {
        launch()
        XCTAssert(app.buttons["tab-search"].waitForExistence(timeout: 15))
        app.buttons["tab-search"].tap()
        app.buttons["Videos"].tap()
        XCTAssert(pageTop(app, "Videos").waitForExistence(timeout: 5))
        sleep(1)
        let photos = app.collectionViews.matching(identifier: "photoGrid").allElementsBoundByIndex.last!
        photos.cells.firstMatch.tap()
        XCTAssert(app.buttons["Teilen"].waitForExistence(timeout: 5))
        sleep(2)
        snap("26-video")
        app.buttons["Teilen"].tap()
        XCTAssert(app.otherElements["ActivityListView"].waitForExistence(timeout: 20))
        app.buttons.matching(NSPredicate(format: "label IN {'Close', 'Schließen'}")).firstMatch.tap()
        XCTAssert(app.otherElements["ActivityListView"].waitForNonExistence(timeout: 5))
        let play = app.buttons["Video abspielen"]
        XCTAssert(play.waitForExistence(timeout: 5))
        play.tap()
        XCTAssert(play.waitForNonExistence(timeout: 2))
        sleep(2)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
        sleep(1)
        snap("27-video-laeuft")
    }

    /// Needs the samples described in README.md: a copy, similar shots, a burst and a picture with text.
    @MainActor func testSearchStacksAndDuplicates() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        app.buttons["Suche"].tap()
        XCTAssert(app.otherElements["index-progress"].waitForNonExistence(timeout: 120))
        sleep(3)
        XCTAssert(app.staticTexts["Medienarten"].exists)
        app.swipeUp()
        sleep(1)
        snap("39-suche-start")
        app.swipeDown()
        let field = app.textFields["Fotos durchsuchen"]
        field.tap()
        // A number has no meaning, so only the picture with this text is found.
        field.typeText("4711")
        XCTAssert(app.staticTexts["1 Foto"].waitForExistence(timeout: 10))
        app.buttons["Suche leeren"].tap()
        // Pictures that mean the same may follow.
        field.typeText("Einkaufszettel")
        XCTAssert(app.buttons["Alle"].waitForExistence(timeout: 10))
        snap("40-suche-text")
        app.buttons["Suche leeren"].tap()
        field.typeText("Berlin Juni")
        XCTAssert(app.buttons["Alle"].waitForExistence(timeout: 10))
        snap("41-suche-ort")
        app.buttons["Suche leeren"].tap()
        field.typeText("Dampflokomotive")
        // No photo shows one, so the closest are shown.
        XCTAssert(app.staticTexts["Beste Treffer"].waitForExistence(timeout: 10))
        snap("42-suche-beste")
        app.buttons["Suche leeren"].tap()
        field.typeText("98765")
        XCTAssert(app.staticTexts["Nichts gefunden"].waitForExistence(timeout: 10))
        snap("42-suche-nichts")
        field.typeText("\n")
        app.buttons["Suche leeren"].tap()

        app.buttons["Fotos"].firstMatch.tap()
        let stack = grid.cells.matching(NSPredicate(format: "label ENDSWITH ', Stapel'")).firstMatch
        XCTAssert(grid.waitForExistence(timeout: 5))
        for _ in 0..<60 where !(stack.exists && stack.isHittable) { scrollOn() }
        snap("43-stapel-raster")
        stack.tap()
        app.buttons["open-stack"].tap()
        sleep(2)
        snap("44-stapel")
        let choices = app.buttons.matching(NSPredicate(format: "label == 'In der Übersicht zeigen'"))
        XCTAssert(choices.count > 1)
        let other = choices.allElementsBoundByIndex.first { !$0.isSelected }
        other?.tap()
        XCTAssert(other?.isSelected == true)
        leavePanel(app)
        app.buttons["Zurück"].tap()

        app.buttons["Alben"].tap()
        app.buttons["duplicates"].tap()
        let merge = app.buttons["merge-duplicates"]
        XCTAssert(merge.waitForExistence(timeout: 60))
        sleep(1)
        snap("45-doppelte")
        merge.tap()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        XCTAssert(system.waitForExistence(timeout: 10))
        sleep(1)
        snap("46-doppelte-frage")
        system.buttons.element(boundBy: 0).tap()
        sleep(2)
        XCTAssert(merge.exists, "Cancelling changes nothing")
        snap("47-doppelte-abgebrochen")
    }

    /// Deletes from the library of the simulator, so it only runs when asked for.
    @MainActor func testMergeDuplicates() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["BACKUP_DELETE"] == nil)
        launch()
        app.buttons["Alben"].tap()
        app.buttons["duplicates"].tap()
        let merge = app.buttons["merge-duplicates"]
        XCTAssert(merge.waitForExistence(timeout: 60))
        merge.tap()
        confirmInSystemDialog()
        XCTAssert(app.staticTexts["Keine Doppelten"].waitForExistence(timeout: 60))
        snap("48-doppelte-fertig")
    }

    @MainActor private func tour(_ prefix: String) {
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        sleep(1)
        snap("\(prefix)-1")
        for (index, tab) in ["tab-albums", "tab-search"].enumerated() {
            app.buttons[tab].tap()
            sleep(1)
            snap("\(prefix)-\(index + 2)")
            if tab == "tab-albums" {
                app.buttons["duplicates"].tap()
                _ = app.buttons["merge-duplicates"].waitForExistence(timeout: 30)
                sleep(1)
                snap("\(prefix)-2b-doppelte")
                leavePage(app)
                sleep(1)
            }
        }
        app.buttons.matching(identifier: "menu").allElementsBoundByIndex.first { $0.isHittable }?.tap()
        sleep(1)
        snap("\(prefix)-4")
        leavePanel(app)
        app.buttons["tab-photos"].tap()
        let stack = grid.cells.matching(NSPredicate(format: "label ENDSWITH ', Stapel' OR label ENDSWITH ', Stack'")).firstMatch
        for _ in 0..<60 where !(stack.exists && stack.isHittable) { scrollOn() }
        stack.tap()
        app.buttons["open-stack"].tap()
        sleep(2)
        snap("\(prefix)-4b-stapel")
        leavePanel(app)
        app.buttons.matching(NSPredicate(format: "label IN {'Zurück', 'Back'}")).firstMatch.tap()
        sleep(1)
        for _ in 0..<8 { grid.swipeDown(velocity: .fast) }
        grid.cells.element(boundBy: 1).tap()
        XCTAssert(app.buttons["share"].waitForExistence(timeout: 5))
        sleep(1)
        snap("\(prefix)-5")
        let close = app.buttons.matching(NSPredicate(format: "label IN {'Schließen', 'Close'}")).firstMatch
        let more = app.buttons.matching(NSPredicate(format: "label IN {'Mehr', 'More'}")).firstMatch
        let info = app.descendants(matching: .any)["info-file"].firstMatch
        drag(from: 0.6, to: 0.3)
        XCTAssert(info.waitForExistence(timeout: 5))
        sleep(1)
        snap("\(prefix)-6-infos")
        if close.exists { close.tap() } else { drag(from: 0.2, to: 0.5) }
        XCTAssert(info.waitForNonExistence(timeout: 5))
        app.buttons["album"].firstMatch.tap()
        XCTAssert(app.buttons["new-album"].waitForExistence(timeout: 5))
        sleep(1)
        snap("\(prefix)-7-album")
        leavePanel(app)
        more.tap()
        app.buttons.matching(NSPredicate(format: "label IN {'Datum ändern', 'Change Date'}")).firstMatch.tap()
        XCTAssert(close.waitForExistence(timeout: 5))
        sleep(1)
        snap("\(prefix)-8-datum")
        close.tap()
    }

    /// Needs "Takeout-Beispiel.zip" in the Files app under "On My iPhone", see ios/README.md.
    @MainActor private func importSample(_ prefix: String) throws {
        app.buttons["menu"].firstMatch.tap()
        // With an account the row is further down.
        let row = app.buttons["menu-import"].firstMatch
        XCTAssert(row.waitForExistence(timeout: 5))
        sleep(1)
        for _ in 0..<4 where !row.isHittable { app.swipeUp(velocity: .slow) }
        row.tap()
        XCTAssert(app.buttons["choose-import"].waitForExistence(timeout: 5))
        sleep(1)
        snap("\(prefix)-1-start")
        app.buttons["choose-import"].tap()
        let file = app.cells.matching(NSPredicate(format: "label CONTAINS 'Takeout-Beispiel'")).firstMatch
        if !file.waitForExistence(timeout: 8) {
            app.buttons.matching(NSPredicate(format: "label IN {'Browse', 'Durchsuchen', 'Entdecken'}")).allElementsBoundByIndex.last?.tap()
            app.descendants(matching: .any).matching(NSPredicate(format: "label IN {'On My iPhone', 'Auf meinem iPhone'}")).firstMatch.tap()
        }
        XCTAssert(file.waitForExistence(timeout: 8))
        file.tap()
        app.buttons.matching(NSPredicate(format: "label IN {'Open', 'Öffnen'}")).firstMatch.tap()
        XCTAssert(app.buttons["start-import"].waitForExistence(timeout: 20))
        sleep(1)
        snap("\(prefix)-2-uebersicht")
    }

    @MainActor func testImport() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        try importSample("70-import")
        app.buttons["start-import"].tap()
        // Interrupted by ending the app, it goes on where it stopped.
        XCTAssert(app.staticTexts["import-progress"].waitForExistence(timeout: 5) || app.staticTexts["import-report"].exists)
        app.terminate()
        app.launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        app.buttons["menu"].firstMatch.tap()
        // With an account the row is further down.
        let row = app.buttons["menu-import"].firstMatch
        XCTAssert(row.waitForExistence(timeout: 5))
        sleep(1)
        for _ in 0..<4 where !row.isHittable { app.swipeUp(velocity: .slow) }
        row.tap()
        XCTAssert(app.buttons["resume-import"].waitForExistence(timeout: 5))
        sleep(1)
        snap("70-import-3-angehalten")
        app.buttons["resume-import"].tap()
        XCTAssert(app.descendants(matching: .any)["import-report"].firstMatch.waitForExistence(timeout: 60))
        sleep(1)
        snap("70-import-4-bericht")
        app.buttons["finish-import"].tap()
        XCTAssert(app.buttons["choose-import"].waitForExistence(timeout: 5))
    }

    /// Needs photos taken on this day in earlier years.
    @MainActor func testMemories() throws {
        // There is room for one suggestion, a trip would come first.
        launch(["-AppleLanguages", "(de)", "-AppleLocale", "de_DE", "-tripsInOverview", "NO"])
        let row = app.buttons["memory"].firstMatch
        if !row.waitForExistence(timeout: 15) {
            app.buttons["menu"].firstMatch.tap()
            app.buttons["Rückblicke"].firstMatch.tap()
            let overview = app.switches["In der Übersicht"].firstMatch
            XCTAssert(overview.waitForExistence(timeout: 5))
            if overview.value as? String == "1" { overview.tap() }
            overview.tap()
            leavePanel(app)
        }
        XCTAssert(row.waitForExistence(timeout: 10))
        snap("50-rueckblick")
        row.tap()
        let story = app.descendants(matching: .any)["story"].firstMatch
        XCTAssert(story.waitForExistence(timeout: 5))
        app.buttons["story-pause"].tap()
        sleep(1)
        snap("51-rueckblick-offen")
        let first = story.label
        let value = story.value as? String
        XCTAssertEqual(value?.hasPrefix("1 "), true)
        sleep(6)
        XCTAssertEqual(story.label, first, "Paused, so it stays")
        func touch(_ x: CGFloat) -> XCUICoordinate { story.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)) }
        touch(0.8).tap()
        XCTAssert(story.waitForNonExistence(timeout: 1) || story.label != first || story.value as? String != value)
        if story.exists {
            snap("51b-rueckblick-weiter")
            touch(0.1).tap()
            XCTAssert(story.wait(for: \.label, toEqual: first, timeout: 3))
            app.buttons["story-pause"].tap()
            touch(0.8).press(forDuration: 1)
            XCTAssertEqual(story.label, first, "Holding only stops")
            app.buttons["story-pause"].tap()
            app.buttons["story-all"].tap()
            XCTAssert(pageTop(app).buttons["Auswählen"].waitForExistence(timeout: 5))
            snap("51c-rueckblick-alle")
            leavePage(app)
            XCTAssert(story.waitForExistence(timeout: 5))
            sleep(1)
            touch(0.5).press(forDuration: 0.05, thenDragTo: story.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
            XCTAssert(story.waitForNonExistence(timeout: 5), "Swiping down closes")
        }
        XCTAssert(row.waitForExistence(timeout: 5))
        app.buttons["menu"].firstMatch.tap()
        app.buttons["Rückblicke"].firstMatch.tap()
        let overview = app.switches["In der Übersicht"].firstMatch
        XCTAssert(overview.waitForExistence(timeout: 5))
        sleep(1)
        snap("52-rueckblicke-menue")
        overview.tap()
        leavePanel(app)
        XCTAssert(row.waitForNonExistence(timeout: 5))
        app.buttons["menu"].firstMatch.tap()
        app.buttons["Rückblicke"].firstMatch.tap()
        XCTAssert(overview.waitForExistence(timeout: 5))
        overview.tap()
        leavePanel(app)
        XCTAssert(row.waitForExistence(timeout: 5))
        app.buttons["hide-memory"].firstMatch.tap()
        XCTAssert(row.waitForNonExistence(timeout: 5))
        snap("53-ausgeblendet")
        // What a tap on the widget does, also while something else is open.
        app.buttons["menu"].firstMatch.tap()
        sleep(1)
        app.open(URL(string: "app-memories://today")!)
        XCTAssert(story.waitForExistence(timeout: 10))
        let start = "\(story.label) \(story.value ?? "")"
        for step in 1...16 {
            usleep(1_500_000)
            snap("54-laeuft-\(step)")
        }
        XCTAssert(!story.exists || "\(story.label) \(story.value ?? "")" != start, "Goes on by itself")
        guard story.exists else { return }
        app.buttons["story-close"].tap()
        XCTAssert(story.waitForNonExistence(timeout: 5))
    }

    /// Puts the widget on the home screen, switches it off in the app and on again.
    @MainActor func testWidget() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let widget = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Jahr' OR label CONTAINS 'year' OR label CONTAINS 'Öffne die App' OR label CONTAINS 'Open the app' OR label CONTAINS 'ausgeschaltet' OR label CONTAINS 'turned off'")).firstMatch
        XCUIDevice.shared.press(.home)
        sleep(2)
        if !widget.exists {
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72)).press(forDuration: 2.5)
            let edit = springboard.buttons.matching(NSPredicate(format: "label IN {'Edit', 'Bearbeiten'}")).firstMatch
            XCTAssert(edit.waitForExistence(timeout: 10))
            edit.tap()
            springboard.buttons.matching(NSPredicate(format: "label IN {'Add Widget', 'Widget hinzufügen'}")).firstMatch.tap()
            let search = springboard.searchFields.firstMatch
            XCTAssert(search.waitForExistence(timeout: 10))
            search.tap()
            search.typeText("Pferd")
            sleep(3)
            snap("60-widget-suche")
            springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Pferd Photos'")).allElementsBoundByIndex.last { $0.isHittable }?.tap()
            sleep(3)
            snap("61-widget-galerie")
            springboard.buttons.matching(NSPredicate(format: "label CONTAINS 'Add Widget' OR label CONTAINS 'Widget hinzufügen'")).allElementsBoundByIndex.last { $0.isHittable }?.tap()
            sleep(2)
            XCUIDevice.shared.press(.home)
            sleep(2)
        }
        @MainActor func turn(_ isOn: Bool) {
            app.activate()
            sleep(2)
            let toggle = app.switches["Im Widget"].firstMatch
            if !toggle.exists {
                app.buttons["menu"].firstMatch.tap()
                XCTAssert(app.buttons["Rückblicke"].firstMatch.waitForExistence(timeout: 5))
                app.buttons["Rückblicke"].firstMatch.tap()
            }
            XCTAssert(toggle.waitForExistence(timeout: 5))
            if (toggle.value as? String == "1") != isOn { toggle.tap() }
            XCTAssertEqual(toggle.value as? String, isOn ? "1" : "0")
        }
        let picture = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'year ago' OR label CONTAINS 'Vor 1 Jahr' OR label CONTAINS 'years ago'")).firstMatch
        let note = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'ausgeschaltet' OR label CONTAINS 'turned off'")).firstMatch
        turn(true)
        sleep(8)
        XCUIDevice.shared.press(.home)
        XCTAssert(picture.waitForExistence(timeout: 20))
        snap("62-widget-an")
        turn(false)
        // Straight away, the app gets no time to finish anything.
        app.terminate()
        XCTAssert(note.waitForExistence(timeout: 20))
        XCTAssertFalse(picture.exists)
        snap("63-widget-aus")
        launch()
        sleep(8)
        XCUIDevice.shared.press(.home)
        XCTAssert(note.waitForExistence(timeout: 20))
        XCTAssertFalse(picture.exists)
        snap("64-widget-nach-neustart")
        turn(true)
        sleep(8)
    }

    @MainActor func testDark() throws {
        XCUIDevice.shared.appearance = .dark
        defer { XCUIDevice.shared.appearance = .light }
        launch()
        tour("32-dunkel")
    }

    @MainActor func testLargeText() throws {
        launch(["-AppleLanguages", "(de)", "-AppleLocale", "de_DE", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        tour("33-gross")
    }

    @MainActor func testEnglish() throws {
        launch(["-AppleLanguages", "(en)", "-AppleLocale", "en_US"])
        tour("30-en")
    }

    @MainActor func testLandscape() throws {
        launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        tour("31-quer")
    }

    /// Meant for a simulator with thousands of photos, says how long the start takes.
    @MainActor func testLargeLibrary() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 60))
        app.terminate()
        let start = Date.now
        app.launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 30))
        print("AUDIT start", Date.now.timeIntervalSince(start))
        app.buttons["Suche"].tap()
        sleep(4)
        snap("40a-durchsicht")
        let progress = app.descendants(matching: .any)["index-progress"].firstMatch
        XCTAssert(progress.waitForNonExistence(timeout: 600))
        print("AUDIT durchgesehen", Date.now.timeIntervalSince(start))
        app.buttons["Fotos"].firstMatch.tap()
        snap("40-viele")
        for _ in 0..<4 { grid.swipeUp(velocity: .fast) }
        snap("41-gescrollt")
        let handle = app.descendants(matching: .any)["Durch die Zeit springen"].firstMatch
        let from = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: 700)))
        sleep(2)
        snap("42-ganz-unten")
        grid.cells.firstMatch.tap()
        XCTAssert(app.buttons["share"].waitForExistence(timeout: 5))
        snap("43-altes-foto")
    }

    @MainActor func testShareAndDelete() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        grid.swipeUp(velocity: .fast)
        sleep(2)
        // One with a time of its own, copied samples share theirs.
        let cells = grid.cells.matching(NSPredicate(format: "label BEGINSWITH 'Foto'")).allElementsBoundByIndex.filter(\.isHittable).map { ($0, $0.label) }
        let times = cells.map { String($0.1.suffix(5)) }
        try XCTUnwrap(cells.first { cell in times.count { $0 == String(cell.1.suffix(5)) } == 1 }?.0).tap()
        XCTAssert(app.buttons["Teilen"].waitForExistence(timeout: 5))
        app.buttons["Teilen"].tap()
        XCTAssert(app.otherElements["ActivityListView"].waitForExistence(timeout: 15))
        snap("16-teilen")
        app.buttons.matching(NSPredicate(format: "label IN {'Close', 'Schließen'}")).firstMatch.tap()
        XCTAssert(app.otherElements["ActivityListView"].waitForNonExistence(timeout: 5))
        XCTAssert(app.buttons["Löschen"].waitForExistence(timeout: 5))
        let time = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]{2}:[0-9]{2}'")).firstMatch.label
        app.buttons["Löschen"].tap()
        // With an account of another test the app asks first.
        let everywhere = app.alerts.buttons.matching(NSPredicate(format: "label IN {'Hier und in der Sicherung löschen', 'Auf diesem Gerät löschen'}")).firstMatch
        if everywhere.waitForExistence(timeout: 3) { everywhere.tap() }
        confirmInSystemDialog()
        XCTAssert(app.staticTexts[time].waitForNonExistence(timeout: 8))
        XCTAssert(app.buttons["Teilen"].exists)
        snap("17-nach-loeschen")
    }

    /// Memories, import, about and the map in every look.
    @MainActor func testPagesInEveryLook() throws {
        let german = ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]
        let looks: [(name: String, arguments: [String], orientation: UIDeviceOrientation, isDark: Bool)] = [
            ("hell", german, .portrait, false), ("dunkel", german, .portrait, true),
            ("gross", german + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"], .portrait, false),
            ("en", ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"], .portrait, false), ("quer", german, .landscapeLeft, false),
        ]
        defer {
            XCUIDevice.shared.appearance = .light
            XCUIDevice.shared.orientation = .portrait
        }
        for look in looks {
            XCUIDevice.shared.appearance = look.isDark ? .dark : .light
            launch(look.arguments + ["-mapAccepted", "YES"])
            XCUIDevice.shared.orientation = look.orientation
            XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
            sleep(2)
            snap("80-\(look.name)-0")
            for page in ["menu-memories", "menu-import", "menu-about"] {
                app.buttons.matching(identifier: "menu").allElementsBoundByIndex.first { $0.isHittable }?.tap()
                let row = app.buttons[page]
                XCTAssert(row.waitForExistence(timeout: 5))
                if page == "menu-memories" {
                    sleep(1)
                    snap("80-\(look.name)-menue")
                }
                for _ in 0..<8 where !row.isHittable || row.frame.maxY > app.frame.maxY - 40 { app.scrollViews.containing(.button, identifier: page).firstMatch.swipeUp(velocity: .slow) }
                row.tap()
                XCTAssert(row.waitForNonExistence(timeout: 5), "\(look.name) \(page)")
                sleep(1)
                snap("80-\(look.name)-\(page)")
                try app.performAccessibilityAudit(for: [.sufficientElementDescription, .hitRegion, .trait]) { issue in
                    print("AUDIT \(look.name) \(page): \(issue.compactDescription) \(issue.element?.debugDescription.prefix(160) ?? "-")")
                    return false
                }
                leavePanel(app)
                XCTAssert(row.waitForNonExistence(timeout: 5))
            }
            app.buttons["tab-search"].tap()
            app.buttons.matching(NSPredicate(format: "label IN {'Karte', 'Map'}")).firstMatch.tap()
            sleep(4)
            snap("80-\(look.name)-karte")
        }
    }

    /// Opening, a page further in, back, and every way out.
    @MainActor func testMenuPages() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        let menu = app.buttons.matching(identifier: "menu").allElementsBoundByIndex.first { $0.isHittable }
        let about = app.buttons["menu-about"], licenses = app.buttons["licenses"], back = app.buttons["Zurück"].firstMatch
        func open() {
            menu?.tap()
            XCTAssert(about.waitForExistence(timeout: 5))
            sleep(1)
        }
        func isClosed(_ how: String) {
            XCTAssert(about.waitForNonExistence(timeout: 5), how)
            for _ in 0..<5 where menu?.isHittable != true { sleep(1) }
            XCTAssert(menu?.isHittable == true, how)
        }
        func swipe(from: CGFloat = 0.01, to: CGFloat = 0.9, y: CGFloat = 0.5) {
            app.coordinate(withNormalizedOffset: CGVector(dx: from, dy: y)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: to, dy: y)))
            sleep(1)
        }

        open()
        snap("s1-menue")
        XCTAssertFalse(grid.exists, "the overview is out of reach")
        XCTAssertFalse(app.buttons["Schließen"].exists)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .hitRegion, .trait, .elementDetection]) { issue in
            print("AUDIT menu: \(issue.compactDescription) \(issue.element?.debugDescription.prefix(160) ?? "-")")
            return issue.element == nil
        }
        back.tap()
        isClosed("button")

        open()
        swipe(from: 0.45, to: 0.8, y: 0.1)
        XCTAssert(about.exists, "only from the edge")
        swipe(to: 0.12)
        XCTAssert(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'menu-'")).firstMatch.isHittable, "a short pull goes back")
        swipe()
        isClosed("swipe")

        // On an iPhone the simulator does not pass on keys while nothing is being typed.
        if UIDevice.current.userInterfaceIdiom == .pad {
            open()
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            isClosed("escape")
        }

        open()
        about.tap()
        XCTAssert(licenses.waitForExistence(timeout: 5))
        snap("s2-ueber")
        licenses.tap()
        XCTAssert(licenses.waitForNonExistence(timeout: 5))
        back.tap()
        XCTAssert(licenses.waitForExistence(timeout: 5))
        swipe()
        XCTAssert(about.waitForExistence(timeout: 5), "back by swiping")
        back.tap()
        isClosed("button at the end")

        open()
        let setUp = app.buttons["setup-backup"]
        guard setUp.exists else { return }
        setUp.tap()
        let server = app.textFields["server"]
        XCTAssert(server.waitForExistence(timeout: 5))
        server.tap()
        server.typeText("photos.example.org")
        XCTAssert(server.isHittable, "above the keyboard")
        snap("s3-eingabe")
        swipe()
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        sleep(1)
        XCTAssertEqual(server.value as? String, "photos.example.org", "typed text stays")
        back.tap()
        XCTAssert(setUp.waitForExistence(timeout: 5))
        back.tap()
        isClosed("button with text")
    }

    @MainActor func testAccessibilityAudit() throws {
        launch()
        XCTAssert(grid.cells.firstMatch.waitForExistence(timeout: 15))
        for tab in ["Fotos", "Alben", "Suche"] {
            app.buttons[tab].firstMatch.tap()
            sleep(1)
            snap("a-\(tab)")
            try app.performAccessibilityAudit(for: [.sufficientElementDescription, .hitRegion, .trait, .elementDetection]) { issue in
                print("AUDIT \(tab): \(issue.compactDescription) \(issue.element?.debugDescription.prefix(160) ?? "-")")
                return false
            }
        }
    }
}
