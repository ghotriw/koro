import XCTest

final class ReadingTests: XCTestCase {
    @MainActor
    func testDeletingABookRequiresConfirmation() throws {
        continueAfterFailure = false
        let book = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Long", withExtension: "epub"))
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        app.launchArguments = ["-libraryFolder", root.appending(path: "Library").path()]
        app.launch()
        app.open(book)
        let alert = app.alerts.firstMatch
        if alert.waitForExistence(timeout: 5) { alert.buttons.firstMatch.tap() }
        let row = app.scrollViews.buttons["A Hundred Days on Foot"]
        XCTAssert(row.waitForExistence(timeout: 20))
        row.press(forDuration: 1)
        app.buttons["Delete"].firstMatch.tap()
        XCTAssert(alert.waitForExistence(timeout: 5))
        alert.buttons["Cancel"].tap()
        XCTAssert(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssert(app.navigationBars.buttons["More"].waitForExistence(timeout: 5))
        app.navigationBars.buttons["More"].tap()
        app.buttons["Delete"].firstMatch.tap()
        XCTAssert(alert.waitForExistence(timeout: 5))
        alert.buttons["Delete"].tap()
        XCTAssert(app.staticTexts["Nothing Here Yet"].waitForExistence(timeout: 10))
    }

    /// Nothing is shared before the user chose a folder. What follows is tested with the real core, without an interface.
    @MainActor
    func testSyncingBeginsWithAFolder() throws {
        continueAfterFailure = false
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        app.launchArguments = ["-libraryFolder", root.appending(path: "Library").path()]
        app.launch()
        app.buttons["Settings"].firstMatch.tap()
        let choose = app.buttons["Choose Folder…"]
        for _ in 0..<4 where !choose.isHittable { app.swipeUp() }
        XCTAssert(choose.isHittable)
        keep(app, "sync")
        choose.tap()
        // The dialog of the system opens, and goes again.
        let cancel = app.navigationBars.buttons["Cancel"].firstMatch
        XCTAssert(cancel.waitForExistence(timeout: 10))
        cancel.tap()
        XCTAssert(choose.waitForExistence(timeout: 5))
    }

    @MainActor
    func testABookOpensWhereItWasLeft() throws {
        continueAfterFailure = false
        let custom = ProcessInfo.processInfo.environment["KORO_BOOK"]
        let book = try custom.map { URL(filePath: $0) }
            ?? XCTUnwrap(Bundle(for: Self.self).url(forResource: "Long", withExtension: "epub"))
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        app.launchArguments = [
            "-libraryFolder", root.appending(path: "Library").path(percentEncoded: false),
            "-hidesTextFromTests", "YES",
        ]
        app.launch()
        app.open(book)
        let alert = app.alerts.firstMatch
        if alert.waitForExistence(timeout: 20) { alert.buttons.firstMatch.tap() }
        // A custom EPUB can have any title. It must be the only book in this library.
        let books = app.scrollViews.buttons
        let tile = custom == nil ? books["A Hundred Days on Foot"] : books.element
        XCTAssert(tile.waitForExistence(timeout: 20))
        let title = tile.label
        keep(app, "library")

        tile.tap()
        let read = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Read'")).firstMatch
        XCTAssert(read.waitForExistence(timeout: 5))
        keep(app, "book")
        let description = app.buttons["book-description"]
        if description.exists {
            let before = read.frame
            description.tap()
            let done = app.navigationBars.buttons["Done"]
            XCTAssert(done.waitForExistence(timeout: 5))
            keep(app, "description")
            done.tap()
            XCTAssert(done.waitForNonExistence(timeout: 5))
            XCTAssertEqual(read.frame, before)
        }
        read.tap()
        // More is available during loading. Notes needs the text.
        let ready = app.navigationBars.buttons.matching(NSPredicate(format: "label == 'Notes' AND enabled == YES")).firstMatch
        let text = app.navigationBars.buttons["More"]
        XCTAssert(text.waitForExistence(timeout: 10))
        XCTAssert(ready.waitForExistence(timeout: 10))
        sleep(3)
        keep(app, "start")

        // Deep into the book, by its chapters, and on from there.
        text.tap()
        app.buttons["Contents"].tap()
        for _ in 0..<3 { app.collectionViews.firstMatch.swipeUp(velocity: .fast) }
        let cells = app.collectionViews.firstMatch.cells
        let chapter = cells.element(boundBy: cells.count / 2)
        chapter.tap()
        XCTAssert(text.waitForExistence(timeout: 10))
        sleep(3)
        keep(app, "chapter")
        app.swipeUp(velocity: .slow)
        sleep(2)
        let left = app.staticTexts["probe"].label
        // Really deep: at the start any place would do.
        XCTAssertGreaterThan(try line(left), 1000)
        keep(app, "left")

        app.terminate()
        app.launch()
        XCTAssert(books[title].waitForExistence(timeout: 10))
        books[title].tap()
        let resume = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Resume'")).firstMatch
        XCTAssert(resume.waitForExistence(timeout: 5))
        keep(app, "book again")
        resume.tap()
        XCTAssert(text.waitForExistence(timeout: 10))
        XCTAssert(ready.waitForExistence(timeout: 10))
        sleep(4)
        keep(app, "again")
        // The very line.
        XCTAssertEqual(app.staticTexts["probe"].label, left)

        // Another size breaks the lines elsewhere: the same words are in the line that is there now.
        text.tap()
        app.buttons["Reading Style"].tap()
        let size = app.staticTexts["readerFontSize"]
        XCTAssert(size.waitForExistence(timeout: 5))
        let previous = size.label
        let points = try XCTUnwrap(Int(previous.filter(\.isNumber)))
        let target = points < 24 ? 28 : 20
        app.sliders["readerFontSizeSlider"].adjust(toNormalizedSliderPosition: CGFloat(target - 12) / 28)
        XCTAssertNotEqual(size.label, previous)
        app.buttons["Done"].tap()
        sleep(4)
        let place = try line(left)
        let restyled = try line(app.staticTexts["probe"].label)
        XCTAssert((place - 60...place).contains(restyled), "\(restyled) is not at \(place)")

        // Lines of another width: still the same words.
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(4)
        keep(app, "landscape")
        let turned = try line(app.staticTexts["probe"].label)
        XCUIDevice.shared.orientation = .portrait
        XCTAssert((place - 160...place).contains(turned), "\(turned) is not at \(place)")

        // The scroll bar goes over the whole book, and the text above the end is there.
        sleep(2)
        let bar = app.descendants(matching: .any)["Place in the Text"].firstMatch
        func drag(_ height: CGFloat) {
            let thumb = bar.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            thumb.press(forDuration: 0.5, thenDragTo: thumb.withOffset(CGVector(dx: 0, dy: height)))
            sleep(2)
        }
        drag(900)
        keep(app, "end")
        XCTAssertEqual(bar.value as? String, "100%")
        let end = try line(app.staticTexts["probe"].label)
        XCTAssertGreaterThan(end, place)
        for _ in 0..<3 { app.swipeDown(velocity: .fast) }
        sleep(2)
        keep(app, "above the end")
        let above = try line(app.staticTexts["probe"].label)
        XCTAssert((end - 60_000..<end).contains(above), "\(above) is not above \(end)")
        // A flick that begins on the thumb scrolls the text and does not take the bar.
        let thumb = bar.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        thumb.press(forDuration: 0, thenDragTo: thumb.withOffset(CGVector(dx: 0, dy: -250)), withVelocity: .fast, thenHoldForDuration: 0)
        sleep(3)
        let flicked = try line(app.staticTexts["probe"].label)
        XCTAssert((above...above + 30_000).contains(flicked), "\(flicked) is far from \(above)")
        drag(-900)
        keep(app, "start again")
        XCTAssertEqual(bar.value as? String, "0%")
        XCTAssertLessThan(try line(app.staticTexts["probe"].label), 1500)
    }

    /// A folder, an entry in it, a note from a selection, and an edit that moves the note.
    @MainActor
    func testAnEntryIsWrittenReadAndEdited() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-hidesTextFromTests", "YES"]
        app.launch()
        let name = "Folder \(Int(Date.now.timeIntervalSince1970))"
        choose("New Folder", in: app)
        type(name, into: app.textFields["Name"])
        app.buttons["Save"].tap()
        app.scrollViews.buttons[name].tap()

        choose("New Entry", in: app)
        type("My Entry", into: app.textFields["Title"])
        type("wonderful", into: app.textViews.firstMatch)
        app.buttons["Save"].tap()
        XCTAssert(entry("My Entry", in: app).waitForExistence(timeout: 5))
        entry("My Entry", in: app).tap()

        // The only word, at the top on the left.
        XCTAssert(app.navigationBars["My Entry"].waitForExistence(timeout: 5))
        sleep(1)
        // The first presentation must have the sample even if the reader has never scrolled.
        app.navigationBars.buttons["More"].tap()
        app.buttons["Reading Style"].tap()
        let preview = app.staticTexts["styleSample"]
        XCTAssert(preview.waitForExistence(timeout: 5))
        XCTAssertEqual(preview.label, "wonderful")
        app.buttons["Done"].tap()
        XCTAssert(preview.waitForNonExistence(timeout: 5))

        let bar = app.navigationBars["My Entry"].frame
        let word = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 60, dy: bar.maxY + 24))
        word.press(forDuration: 1)
        let add = app.descendants(matching: .any)["Add to Notes"].firstMatch
        XCTAssert(add.waitForExistence(timeout: 5))
        add.tap()
        sleep(1)
        keep(app, "note")
        XCTAssert(app.staticTexts["probe"].label.hasSuffix("notes: 0 wonderful"), app.staticTexts["probe"].label)
        // A row is one button with all its text.
        let note = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'wonderful'")).firstMatch
        app.buttons["Notes"].tap()
        XCTAssert(note.waitForExistence(timeout: 5))
        app.buttons["Done"].tap()

        app.navigationBars.buttons["More"].tap()
        app.buttons["Edit"].tap()
        // The text of the reader is under it.
        let editor = app.textViews.element(boundBy: 1)
        XCTAssert(editor.waitForExistence(timeout: 5))
        type("A quite ", into: editor)
        app.buttons["Save"].tap()
        sleep(2)
        keep(app, "edited")
        // The line under the word moved with it.
        XCTAssert(app.staticTexts["probe"].label.hasSuffix("notes: 8 wonderful"), app.staticTexts["probe"].label)
        app.buttons["Notes"].tap()
        XCTAssert(note.waitForExistence(timeout: 5))
        keep(app, "notes")
        app.buttons["Done"].tap()

        // Marks alone are shown at once too.
        app.navigationBars.buttons["More"].tap()
        app.buttons["Edit"].tap()
        XCTAssert(editor.waitForExistence(timeout: 5))
        type("**bold** ", into: editor)
        app.buttons["Save"].tap()
        sleep(2)
        keep(app, "bold")
    }

    @MainActor
    func testVoiceDownloadAppearsAboveBothPlayers() throws {
        continueAfterFailure = false
        let book = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Long", withExtension: "epub"))
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        app.launchArguments = [
            "-libraryFolder", root.appending(path: "Library").path(), "-modelsFolder", root.appending(path: "Models").path(),
            "-hidesTextFromTests", "YES",
        ]
        app.launch()
        app.open(book)
        let alert = app.alerts.firstMatch
        if alert.waitForExistence(timeout: 5) { alert.buttons.firstMatch.tap() }
        let tile = app.scrollViews.buttons["A Hundred Days on Foot"]
        XCTAssert(tile.waitForExistence(timeout: 20))
        tile.tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Read'")).firstMatch.tap()
        let play = app.buttons["Play"]
        XCTAssert(play.waitForExistence(timeout: 10))
        play.tap()
        let download = app.buttons["Download"]
        XCTAssert(download.waitForExistence(timeout: 10))
        defer { XCUIDevice.shared.orientation = .portrait }
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            if orientation.isLandscape { sleep(2) }
            XCTAssertEqual(app.frame.width > app.frame.height, orientation.isLandscape)
            XCTAssert(download.isHittable)
            XCTAssertFalse(app.staticTexts["The voice is not on this device yet"].exists)
            XCTAssertLessThan(download.frame.maxY, app.sliders["Chapter progress"].frame.minY)
            keep(XCUIScreen.main, orientation == .portrait ? "voice in reader" : "voice in landscape")
        }
        XCUIDevice.shared.orientation = .portrait
        app.navigationBars.buttons.firstMatch.tap()
        let close = app.buttons["Close"]
        XCTAssert(close.waitForExistence(timeout: 5))
        keep(app, "voice in library")
        XCTAssert(download.isHittable)
        XCTAssertLessThan(download.frame.maxY, close.frame.minY)
        close.tap()
        XCTAssert(download.waitForNonExistence(timeout: 5))
    }

    /// Loads the voices from the network into KORO_DOWNLOADS, a folder that is emptied first. The app ends in the middle.
    @MainActor
    func testTheVoicesAreDownloaded() throws {
        continueAfterFailure = false
        guard let folder = ProcessInfo.processInfo.environment["KORO_DOWNLOADS"], !folder.isEmpty else { throw XCTSkip("DOWNLOADS is not set") }
        let app = XCUIApplication()
        app.launchArguments = ["-modelsFolder", folder]
        app.launch()
        app.buttons["Settings"].tap()
        // The mini player offers the same.
        let form = app.collectionViews.firstMatch.cells.containing(NSPredicate(format: "label BEGINSWITH 'Phonon'")).firstMatch
        let download = form.buttons["Download"]
        XCTAssert(download.waitForExistence(timeout: 10))
        keep(app, "voices missing")
        download.tap()
        XCTAssert(form.buttons["Pause"].waitForExistence(timeout: 10))
        // Once a file is here, or there would be nothing to go on from. A fast network has all of them in three seconds.
        let files = { FileManager.default.enumerator(atPath: folder + "/.loading") }
        for _ in 0..<600 where files()?.contains(where: { ($0 as? String)?.hasSuffix(".safetensors") == true }) != true {
            usleep(50_000)
        }
        form.buttons["Pause"].tap()
        XCTAssert(form.buttons["Resume"].waitForExistence(timeout: 10))
        keep(app, "voices paused")
        form.buttons["Resume"].tap()
        XCTAssert(form.buttons["Pause"].waitForExistence(timeout: 10))
        app.terminate()
        sleep(3)
        app.launch()
        app.buttons["Settings"].tap()
        let delete = form.buttons["Delete"]
        let resume = form.buttons["Resume"]
        // Written when the model is whole. A failure shows "Delete" too.
        let isInstalled = { FileManager.default.fileExists(atPath: folder + "/phonon/.installed") }
        for _ in 0..<60 where !(isInstalled() && delete.exists) {
            XCTAssertFalse(form.buttons["Try Again"].exists)
            if resume.exists { resume.tap() }
            sleep(2)
        }
        keep(app, "voices installed")
        XCTAssert(isInstalled() && delete.exists && !form.buttons["Try Again"].exists && !resume.exists)
    }

    /// KORO_MODELS is a folder with the model `phonon`.
    @MainActor
    func testATextIsSpoken() throws {
        let app = try openToSpeak(
            "The first sentence is short. The second one has a few words more, and a pause in it. The third one ends the text.")
        let close = app.buttons["Close"]

        XCTAssert(app.buttons["Play"].waitForExistence(timeout: 5))
        app.buttons["Play"].tap()
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        sleep(1)
        keep(app, "preparing")
        let bar = app.sliders["Chapter progress"]
        XCTAssert(bar.wait(for: \.isAtStart, toEqual: false, timeout: 120))
        XCTAssert(app.buttons["Skip forward 10 seconds"].isEnabled)
        sleep(1)
        keep(app, "speaking")
        app.buttons["Pause"].tap()
        XCTAssert(app.buttons["Play"].waitForExistence(timeout: 5))
        let rests = bar.value as? String
        sleep(1)
        XCTAssertEqual(bar.value as? String, rests)
        app.buttons["Play"].tap()
        // Else it could still be the button from before.
        XCTAssert(app.buttons["Pause"].waitForExistence(timeout: 5))
        XCTAssert(app.buttons["Play"].waitForExistence(timeout: 30))
        XCTAssertEqual(bar.value as? String, "100%")
        keep(app, "spoken")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssert(close.waitForExistence(timeout: 5))
        close.tap()
    }

    /// The time goes on 20 times a second, and must not take the menu away from under the finger.
    @MainActor
    func testTheSpeedChangesWhileItSpeaks() throws {
        let app = try openToSpeak(String(repeating: "This sentence is one of many, so that the voice goes on for long enough. ", count: 12))
        XCTAssert(app.buttons["Play"].waitForExistence(timeout: 5))
        app.buttons["Play"].tap()
        XCTAssert(app.sliders["Chapter progress"].wait(for: \.isAtStart, toEqual: false, timeout: 120))
        let speed = app.buttons["Playback Speed"]
        for rate in [1.5, 0.8, 1].map({ "\($0.formatted())×" }) {
            speed.tap()
            let choice = app.buttons[rate]
            XCTAssert(choice.waitForExistence(timeout: 3), rate)
            sleep(2)
            XCTAssert(choice.exists && choice.isHittable, "\(rate) is gone")
            choice.tap()
            XCTAssert(speed.wait(for: \.shownValue, toEqual: rate, timeout: 3), "\(rate) was not chosen")
        }
        XCTAssert(app.buttons["Pause"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssert(app.buttons["Close"].waitForExistence(timeout: 5))
        app.buttons["Close"].tap()
    }

    /// All of `Short.epub` is made, whatever KORO_BOOK is.
    @MainActor
    func testTheAudioOfABookIsMade() throws {
        continueAfterFailure = false
        guard let models = ProcessInfo.processInfo.environment["KORO_MODELS"], !models.isEmpty else { throw XCTSkip("MODELS names no folder") }
        let app = XCUIApplication()
        app.launchArguments = ["-mutesSound", "YES", "-modelsFolder", models]
        app.launch()
        let close = app.buttons["Close"]
        if close.waitForExistence(timeout: 3) { close.tap() }
        app.open(try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Short", withExtension: "epub")))
        sleep(3)
        // The one that was imported last is the first.
        app.scrollViews.buttons.firstMatch.tap()
        XCTAssert(app.buttons["Audio"].waitForExistence(timeout: 5))
        app.buttons["Audio"].tap()
        let generate = app.navigationBars.buttons["Generate"]
        XCTAssert(generate.waitForExistence(timeout: 5))
        keep(app, "audio of a book")
        generate.tap()
        app.buttons["Generate All"].tap()
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Generating'")).firstMatch.waitForExistence(timeout: 60))
        keep(app, "making")
        let ready = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", #"(\d+) of \1 chapters are ready"#)).firstMatch
        for _ in 0..<6 where !ready.exists { app.swipeUp() }
        XCTAssert(ready.waitForExistence(timeout: 300))
        keep(app, "made")

        app.navigationBars.buttons.firstMatch.tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Read' OR label BEGINSWITH 'Resume'")).firstMatch.tap()
        XCTAssert(app.buttons["Play"].waitForExistence(timeout: 10))
        app.buttons["Play"].tap()
        // Only audio has a length, and speech on the fly has none until it is made.
        XCTAssert(app.buttons["Total time"].waitForExistence(timeout: 5))
        XCTAssert(app.sliders["Chapter progress"].wait(for: \.isAtStart, toEqual: false, timeout: 20))
        keep(app, "made audio plays")
        app.buttons["Pause"].tap()

        // Next leaves a chapter that was begun only after a yes.
        app.buttons["Next"].firstMatch.tap()
        XCTAssert(app.alerts.buttons["Stay Here"].waitForExistence(timeout: 5))
        keep(app, "asks before it leaves the chapter")
        app.alerts.buttons["Stay Here"].tap()
        XCTAssert(app.sliders["Chapter progress"].wait(for: \.isAtStart, toEqual: false, timeout: 5))
        app.buttons["Next"].firstMatch.tap()
        app.alerts.buttons["Next Chapter"].tap()
        XCTAssert(app.sliders["Chapter progress"].wait(for: \.isAtStart, toEqual: true, timeout: 10))

        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["Audio"].firstMatch.tap()
        let menu = app.navigationBars.buttons["Generate"]
        XCTAssert(menu.waitForExistence(timeout: 10))
        menu.tap()
        app.buttons["Select All"].tap()
        menu.tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove Selected Audio'")).firstMatch.tap()
        XCTAssert(app.alerts.staticTexts["You can generate it again."].waitForExistence(timeout: 5))
        keep(app, "asks before it removes")
        app.alerts.buttons["Remove Audio"].tap()
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label == 'No audio'")).firstMatch.waitForExistence(timeout: 10))
        keep(app, "removed")
    }

    /// A new entry with the recording `KORO_RECORDING`, which is in Files under "On My iPhone", and beside `KORO_TEXT`, what it says. The model of the aligner
    /// is needed too.
    @MainActor
    func testARecordingIsAligned() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        guard let models = environment["KORO_MODELS"], !models.isEmpty, let name = environment["KORO_RECORDING"], !name.isEmpty,
            let text = environment["KORO_TEXT"], !text.isEmpty
        else { throw XCTSkip("RECORDING and TEXT are not set") }
        let app = XCUIApplication()
        app.launchArguments = ["-mutesSound", "YES", "-modelsFolder", models]
        app.launch()
        let close = app.buttons["Close"]
        if close.waitForExistence(timeout: 3) { close.tap() }
        let folder = "Aligned \(Int(Date.now.timeIntervalSince1970))"
        choose("New Folder", in: app)
        type(folder, into: app.textFields["Name"])
        app.buttons["Save"].tap()
        app.scrollViews.buttons[folder].tap()
        choose("New Entry", in: app)
        type("Lesson", into: app.textFields["Title"])
        type(try String(contentsOfFile: text, encoding: .utf8), into: app.textViews.firstMatch)
        app.swipeUp()
        pick(name, with: "Align with Audio File…", in: app)
        XCTAssert(app.buttons["Remove the File"].waitForExistence(timeout: 10))
        keep(app, "new entry with a recording")
        app.buttons["Save"].tap()
        XCTAssert(entry("Lesson", in: app).waitForExistence(timeout: 20))
        entry("Lesson", in: app).tap()
        XCTAssert(app.buttons["Play"].waitForExistence(timeout: 5))
        app.buttons["Play"].tap()
        keep(app, "aligning")
        XCTAssert(app.buttons["Total time"].waitForExistence(timeout: 90))
        XCTAssert(app.sliders["Chapter progress"].wait(for: \.isAtStart, toEqual: false, timeout: 20))
        keep(app, "recording plays")
        app.buttons["Pause"].tap()

        // Another file over it: the user is asked, and the old one stays until then.
        app.navigationBars.buttons["More"].tap()
        app.buttons["Audio"].tap()
        app.swipeUp()
        pick(name, with: "Align with Audio File…", in: app)
        XCTAssert(app.navigationBars["Audio File"].waitForExistence(timeout: 10))
        app.sliders["Speed"].adjust(toNormalizedSliderPosition: 0.5)
        keep(app, "speed of a recording")
        app.buttons["Align"].firstMatch.tap()
        XCTAssert(app.alerts.buttons["Replace Recording"].waitForExistence(timeout: 5))
        keep(app, "a recording would be lost")
        app.alerts.buttons["Replace Recording"].tap()
        let aligning = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Aligning'")).firstMatch
        XCTAssert(aligning.waitForExistence(timeout: 20))
        keep(app, "aligning again")
        XCTAssert(aligning.waitForNonExistence(timeout: 90))
        keep(app, "aligned again")
    }

    @MainActor
    private func pick(_ file: String, with button: String, in app: XCUIApplication) {
        XCTAssert(app.buttons[button].waitForExistence(timeout: 5))
        app.buttons[button].tap()
        let row = app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", file)).firstMatch
        if !row.waitForExistence(timeout: 10) {
            keep(app, "files")
            app.buttons["Browse"].firstMatch.tap()
        }
        XCTAssert(row.waitForExistence(timeout: 10))
        row.tap()
    }

    /// Writes a text and opens it, in an app that speaks. Nothing is heard.
    @MainActor
    private func openToSpeak(_ text: String) throws -> XCUIApplication {
        continueAfterFailure = false
        guard let models = ProcessInfo.processInfo.environment["KORO_MODELS"], !models.isEmpty else {
            throw XCTSkip("MODELS names no folder")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-mutesSound", "YES", "-modelsFolder", models]
        app.launch()
        // What played last has a mini player, with a button and a title of the same names.
        let close = app.buttons["Close"]
        if close.waitForExistence(timeout: 3) { close.tap() }
        let name = "Spoken \(Int(Date.now.timeIntervalSince1970))"
        choose("New Folder", in: app)
        type(name, into: app.textFields["Name"])
        app.buttons["Save"].tap()
        app.scrollViews.buttons[name].tap()
        choose("New Entry", in: app)
        type("Spoken Text", into: app.textFields["Title"])
        type(text, into: app.textViews.firstMatch)
        app.buttons["Save"].tap()
        XCTAssert(entry("Spoken Text", in: app).waitForExistence(timeout: 5))
        entry("Spoken Text", in: app).tap()
        return app
    }

    /// The offset at the reading line, from what the app says of its text view.
    private func line(_ probe: String) throws -> Int {
        try XCTUnwrap(probe.split(separator: ";").first?.split(separator: " ").last.flatMap { Int($0) }, probe)
    }

    /// The same rows are tapped, swiped and moved, and the screen takes files: none may get in the way of another.
    @MainActor
    func testEntriesAreMovedAndNotOpenedByASwipe() throws {
        continueAfterFailure = false
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        app.launchArguments = ["-libraryFolder", root.appending(path: "Library").path(), "-hidesTextFromTests", "YES"]
        app.launch()
        choose("New Folder", in: app)
        type("Texts", into: app.textFields["Name"])
        app.buttons["Save"].tap()
        app.scrollViews.buttons["Texts"].tap()
        for title in ["One", "Two", "Three"] {
            choose("New Entry", in: app)
            type(title, into: app.textFields["Title"])
            type("words", into: app.textViews.firstMatch)
            app.buttons["Save"].tap()
            XCTAssert(entry(title, in: app).waitForExistence(timeout: 5))
        }
        let rows = app.scrollViews.buttons
        let (first, last) = (rows.element(boundBy: 0).label, rows.element(boundBy: 2))
        // Held any longer, the menu opens below the row and takes the finger.
        rows.element(boundBy: 0).press(forDuration: 0.6, thenDragTo: last, withVelocity: .slow, thenHoldForDuration: 1)
        let moved = expectation(for: NSPredicate { _, _ in rows.element(boundBy: 0).label != first }, evaluatedWith: nil)
        wait(for: [moved], timeout: 5)
        rows.element(boundBy: 1).swipeRight()
        sleep(1)
        XCTAssert(app.navigationBars["Texts"].exists)
        keep(app, "entries")
    }

    /// The columns have a fixed width, which must not hold the screen at the width it had.
    @MainActor
    func testTheLibraryFitsTheScreenAfterATurn() throws {
        continueAfterFailure = false
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = XCUIApplication()
        defer {
            XCUIDevice.shared.orientation = .portrait
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        app.launchArguments = ["-libraryFolder", root.appending(path: "Library").path()]
        app.launch()
        choose("New Folder", in: app)
        type("Texts", into: app.textFields["Name"])
        keep(app, "new folder")
        app.buttons["Save"].tap()
        let tile = app.scrollViews.buttons["Texts"]
        XCTAssert(tile.waitForExistence(timeout: 5))
        let before = tile.frame
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        XCTAssertEqual(tile.frame.minX, before.minX, accuracy: 1)
        XCTAssertEqual(tile.frame.width, before.width, accuracy: 1)
    }

    /// Its row in a folder, which also says the date.
    @MainActor
    private func entry(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.scrollViews.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    @MainActor
    private func choose(_ item: String, in app: XCUIApplication) {
        app.buttons["Add"].tap()
        app.buttons[item].tap()
    }

    @MainActor
    private func type(_ text: String, into field: XCUIElement) {
        XCTAssert(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(text)
    }

    @MainActor @discardableResult
    private func keep(_ source: any XCUIScreenshotProviding, _ name: String) -> Data {
        let shot = source.screenshot()
        if let folder = ProcessInfo.processInfo.environment["KORO_SHOTS"] {
            try? shot.pngRepresentation.write(to: URL(filePath: folder).appending(path: "\(name).png"))
        }
        return shot.pngRepresentation
    }
}

extension XCUIElement {
    @objc fileprivate var isAtStart: Bool { value as? String == "0%" }
    @objc fileprivate var shownValue: String { value as? String ?? "" }
}
