import AppKit
import Carbon
import XCTest

final class MDPreviewUITests: XCTestCase {
    func testQuickOpenSwitchesPreview() throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".mdpreview-ui-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "# UI Test".write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "# Second".write(to: root.appendingPathComponent("second.md"), atomically: true, encoding: .utf8)
        let app = XCUIApplication()
        app.launchArguments += ["-lastFolder", root.path, "-lastFile", ""]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["README.md"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["quickOpenButton"].click()
        let result = app.sheets.firstMatch.staticTexts["second.md"]
        guard result.waitForExistence(timeout: 10) else {
            XCTFail("Expected second.md in Quick Open")
            return
        }
        result.click()
        XCTAssertTrue(app.webViews.staticTexts["Second"].firstMatch.waitForExistence(timeout: 10))
    }

    func testQuickOpenSearchSubmitsWithReturn() throws {
        // typeText generates key events, so the active IME can compose or change the query.
        let originalInput = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let asciiInput = TISCopyCurrentASCIICapableKeyboardInputSource().takeRetainedValue()
        XCTAssertEqual(TISSelectInputSource(asciiInput), noErr)
        defer { TISSelectInputSource(originalInput) }
        let root = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try "# Starting document".write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "# Keyboard result".write(to: root.appendingPathComponent("keyboard.md"), atomically: true, encoding: .utf8)
        let app = launch(in: root)
        defer { app.terminate() }
        XCTAssertTrue(app.webViews.staticTexts["Starting document"].firstMatch.waitForExistence(timeout: 10))

        app.buttons["quickOpenButton"].click()
        let sheet = app.sheets.firstMatch
        let search = sheet.textFields["quickOpenSearch"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        let initialResult = sheet.staticTexts["README.md"]
        XCTAssertTrue(initialResult.waitForExistence(timeout: 5))
        search.click()
        search.typeText("keyboard")
        guard initialResult.waitForNonExistence(timeout: 5) else {
            XCTFail("Quick Open did not filter the original result (query: \(search.value ?? ""))")
            return
        }
        XCTAssertTrue(sheet.staticTexts["keyboard.md"].exists)
        search.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.webViews.staticTexts["Keyboard result"].firstMatch.waitForExistence(timeout: 10))
    }

    func testMarkdownLoadsLocalImageAndFollowsRelativeLink() throws {
        let root = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 48,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        var pixel = [255, 0, 255, 255]
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                bitmap.setPixel(&pixel, atX: x, y: y)
            }
        }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: assets.appendingPathComponent("test image.png"))
        try """
        # Resource preview

        ![Local image fixture](assets/test%20image.png)

        [Open linked document](linked.md)
        """.write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "# Relative link destination".write(to: root.appendingPathComponent("linked.md"), atomically: true, encoding: .utf8)

        let app = launch(in: root)
        defer { app.terminate() }
        let preview = app.webViews.firstMatch
        let image = preview.images["Local image fixture"].firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 10))
        let imageLoaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            // An image can be exposed to accessibility even while its pixels are missing.
            guard let screenshot = NSBitmapImageRep(data: preview.screenshot().pngRepresentation) else {
                return false
            }
            for y in stride(from: 0, to: screenshot.pixelsHigh, by: 12) {
                for x in stride(from: 0, to: screenshot.pixelsWide, by: 12) {
                    guard let color = screenshot.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                        continue
                    }
                    if color.redComponent > 0.8 && color.greenComponent < 0.35 && color.blueComponent > 0.8 {
                        return true
                    }
                }
            }
            return false
        }, object: nil)
        let loadResult = XCTWaiter.wait(for: [imageLoaded], timeout: 5)
        if loadResult != .completed {
            add(XCTAttachment(screenshot: preview.screenshot()))
        }
        XCTAssertEqual(loadResult, .completed, "Expected the local PNG's pixels")

        let link = preview.links["Open linked document"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.click()
        XCTAssertTrue(app.webViews.staticTexts["Relative link destination"].firstMatch.waitForExistence(timeout: 10))
    }

    func testPasteJSONSheet() {
        let app = XCUIApplication()
        app.launchArguments += ["-lastFolder", "", "-lastFile", ""]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        app.buttons["pasteJSONButton"].click()
        XCTAssertTrue(app.buttons["Preview"].waitForExistence(timeout: 5))
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        editor.typeText("{\"test\":1}")
        app.buttons["Preview"].click()
        XCTAssertTrue(app.staticTexts["Pasted JSON"].waitForExistence(timeout: 5))
    }
    func testJSONSaveMenuEnableConditions() throws {
        // E1: lock in the "Save JSON…" menu enable condition end-to-end on the real
        // app. The JSON menu shows "Save JSON…" only while a live editor is active
        // (editing), and the item is enabled only when the editor reports dirty AND
        // valid JSON. Drives the actual editor in the web view:
        //   1. not editing          → "Save JSON…" does not exist at all
        //   2. editing, pristine    → "Save JSON…" exists but is disabled
        //   3. dirty + valid JSON   → "Save JSON…" is enabled
        //   4. dirty + invalid JSON → "Save JSON…" is disabled again
        // macOS AXMenu elements do not expose their titles to automation until the
        // owning menu bar item has opened them (`app.menus` reports empty titles),
        // so the items are reached via `app.menuBarItems["JSON"].menuItems`, which
        // mirrors the current menu branch. The menu is opened before asserting so
        // that menu validation runs, and dismissed with Escape afterwards.
        // typeText generates key events, so the active IME can compose or change the
        // input; switch to an ASCII input source first (same pattern as the Quick
        // Open search test).
        let originalInput = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let asciiInput = TISCopyCurrentASCIICapableKeyboardInputSource().takeRetainedValue()
        XCTAssertEqual(TISSelectInputSource(asciiInput), noErr)
        defer { TISSelectInputSource(originalInput) }
        let root = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try "{\"a\":1}".write(to: root.appendingPathComponent("data.json"), atomically: true, encoding: .utf8)
        let app = launch(in: root)
        defer { app.terminate() }

        let preview = app.webViews.firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        let jsonMenuBarItem = app.menuBarItems["JSON"]
        XCTAssertTrue(jsonMenuBarItem.waitForExistence(timeout: 10))
        let jsonItems = jsonMenuBarItem.menuItems

        // Phase 1: not editing — the menu offers "Edit JSON" only; "Save JSON…"
        // must not exist at all (Save is only reachable while editing).
        jsonMenuBarItem.click()
        let editItem = jsonItems["Edit JSON"]
        XCTAssertTrue(editItem.waitForExistence(timeout: 5))
        XCTAssertTrue(editItem.isEnabled)
        XCTAssertFalse(jsonItems["Save JSON…"].exists, "Save JSON… must not exist while not editing")
        app.typeKey(.escape, modifierFlags: []) // dismiss the menu

        // Phase 2: editing, pristine (not dirty) — "Save JSON…" exists but is
        // disabled; the menu has switched to the editing branch.
        jsonMenuBarItem.click()
        editItem.click() // executes "Edit JSON"; the menu closes automatically
        // The web editor builds its toolbar; wait for its Save button.
        let webSave = app.webViews.buttons["Save JSON"]
        XCTAssertTrue(webSave.waitForExistence(timeout: 10))
        jsonMenuBarItem.click()
        let saveItem = jsonItems["Save JSON…"]
        XCTAssertTrue(saveItem.waitForExistence(timeout: 5))
        XCTAssertFalse(saveItem.isEnabled, "Save must be disabled for a pristine draft")
        XCTAssertFalse(jsonItems["Edit JSON"].exists, "menu must be in the editing branch")
        app.typeKey(.escape, modifierFlags: [])

        // Phase 3: dirty + valid — replace the whole text with different, valid
        // JSON (select all, then type). The web editor's Save button mirrors the
        // dirty+valid condition, so use it to know when the state settled before
        // asserting on the menu.
        focusJSONEditor(app: app, preview: preview)
        app.typeKey("a", modifierFlags: .command) // ⌘A: select all in the editor
        app.typeText("{\"a\":2}") // replace the selection: dirty, still valid
        XCTAssertTrue(eventually({ webSave.isEnabled }), "web editor Save should be enabled for a dirty+valid draft")
        Thread.sleep(forTimeInterval: 0.3) // let native apply the posted state
        jsonMenuBarItem.click()
        XCTAssertTrue(saveItem.waitForExistence(timeout: 5))
        XCTAssertTrue(saveItem.isEnabled, "Save must be enabled when editing + dirty + valid")
        app.typeKey(.escape, modifierFlags: [])

        // Phase 4: dirty + invalid — break the draft; Save must disable again.
        app.typeText("x")
        XCTAssertTrue(eventually({ !webSave.isEnabled }), "web editor Save should be disabled for an invalid draft")
        Thread.sleep(forTimeInterval: 0.3)
        jsonMenuBarItem.click()
        XCTAssertTrue(saveItem.waitForExistence(timeout: 5))
        XCTAssertFalse(saveItem.isEnabled, "Save must be disabled for an invalid draft")
    }

    func testJSONEditCancelRestoresTree() throws {
        // Regression: the web editor's Cancel button must leave edit mode on the
        // native side too. Before the fix it only tore the editor down locally,
        // leaving native in edit mode with a blank preview (the tree was never
        // re-rendered and the JSON menu stayed on the "Save JSON… / Cancel
        // Editing" branch). Now the click posts {kind:"cancel"} and native
        // replies with an `editing:false` command that restores the tree.
        let originalInput = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let asciiInput = TISCopyCurrentASCIICapableKeyboardInputSource().takeRetainedValue()
        XCTAssertEqual(TISSelectInputSource(asciiInput), noErr)
        defer { TISSelectInputSource(originalInput) }
        let root = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try "{\"a\":1,\"nested\":{\"b\":2}}".write(to: root.appendingPathComponent("data.json"), atomically: true, encoding: .utf8)
        let app = launch(in: root)
        defer { app.terminate() }

        let preview = app.webViews.firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        let jsonMenuBarItem = app.menuBarItems["JSON"]
        XCTAssertTrue(jsonMenuBarItem.waitForExistence(timeout: 10))
        let jsonItems = jsonMenuBarItem.menuItems

        // Enter edit mode through the menu and wait for the web editor toolbar.
        jsonMenuBarItem.click()
        let editItem = jsonItems["Edit JSON"]
        XCTAssertTrue(editItem.waitForExistence(timeout: 5))
        editItem.click() // executes "Edit JSON"; the menu closes automatically
        let webSave = app.webViews.buttons["Save JSON"]
        XCTAssertTrue(webSave.waitForExistence(timeout: 10))
        let webCancel = app.webViews.buttons["Cancel editing"]
        XCTAssertTrue(webCancel.waitForExistence(timeout: 10))

        // Cancel from the web editor's own button.
        webCancel.click()
        XCTAssertTrue(eventually({ !webSave.exists }), "the web editor is torn down after cancel")

        // The tree must be restored (not a blank preview).
        let expandAll = app.webViews.buttons["Expand all"]
        XCTAssertTrue(expandAll.waitForExistence(timeout: 10), "the JSON tree is restored after cancel")

        // Native must be out of edit mode: the menu is back on the "Edit JSON"
        // branch — no "Save JSON…" / "Cancel Editing" items.
        jsonMenuBarItem.click()
        XCTAssertTrue(editItem.waitForExistence(timeout: 5))
        XCTAssertFalse(jsonItems["Save JSON…"].exists, "menu must be out of the editing branch after cancel")
        XCTAssertFalse(jsonItems["Cancel Editing"].exists, "menu must be out of the editing branch after cancel")
        app.typeKey(.escape, modifierFlags: [])
    }

    func testMarkdownEditMenuEnableConditions() throws {
        // P2 (mirrors E1 for the "Markdown" menu, plan §4.4): the Markdown
        // menu shows "Edit Markdown" when a live editor is NOT active (enabled
        // only for an editable markdown selection), and switches to
        // "Save Markdown… / Cancel Editing" while editing. "Save Markdown…" is
        // enabled only when the editor reports dirty (markdown has no validity
        // concept). A .mmd selection keeps "Edit Markdown" disabled (mermaid
        // is preview-only, plan §2.2).
        let originalInput = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let asciiInput = TISCopyCurrentASCIICapableKeyboardInputSource().takeRetainedValue()
        XCTAssertEqual(TISSelectInputSource(asciiInput), noErr)
        defer { TISSelectInputSource(originalInput) }

        // Part A: an editable .md file — the full enable-conditions lifecycle.
        let root = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try "# Start".write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let app = launch(in: root)
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 10))
        let mdMenuBarItem = app.menuBarItems["Markdown"]
        XCTAssertTrue(mdMenuBarItem.waitForExistence(timeout: 10))
        let mdItems = mdMenuBarItem.menuItems

        // Phase 1: not editing — the menu offers "Edit Markdown" (enabled);
        // "Save Markdown…" / "Cancel Editing" must not exist at all.
        mdMenuBarItem.click()
        let editItem = mdItems["Edit Markdown"]
        XCTAssertTrue(editItem.waitForExistence(timeout: 5))
        XCTAssertTrue(editItem.isEnabled)
        XCTAssertFalse(mdItems["Save Markdown…"].exists, "Save Markdown… must not exist while not editing")
        XCTAssertFalse(mdItems["Cancel Editing"].exists, "Cancel Editing must not exist while not editing")
        app.typeKey(.escape, modifierFlags: []) // dismiss the menu

        // Phase 2: editing, pristine (not dirty) — "Save Markdown…" exists but
        // is disabled; the menu has switched to the editing branch.
        mdMenuBarItem.click()
        editItem.click() // executes "Edit Markdown"; the menu closes automatically
        // The web editor builds its toolbar; wait for its Save button.
        let webSave = app.webViews.buttons["Save Markdown"]
        XCTAssertTrue(webSave.waitForExistence(timeout: 10))
        mdMenuBarItem.click()
        let saveItem = mdItems["Save Markdown…"]
        XCTAssertTrue(saveItem.waitForExistence(timeout: 5))
        XCTAssertFalse(saveItem.isEnabled, "Save must be disabled for a pristine draft")
        let cancelItem = mdItems["Cancel Editing"]
        XCTAssertTrue(cancelItem.isEnabled)
        XCTAssertFalse(mdItems["Edit Markdown"].exists, "menu must be in the editing branch")
        app.typeKey(.escape, modifierFlags: [])

        // Phase 3: dirty — replace the whole text with different content
        // (select all, then type). Markdown has no validity concept, so any
        // change enables Save.
        let preview = app.webViews.firstMatch
        focusMDEditor(app: app, preview: preview)
        app.typeKey("a", modifierFlags: .command) // ⌘A: select all in the editor
        app.typeText("# Edited") // replace the selection: dirty
        XCTAssertTrue(eventually({ webSave.isEnabled }), "web editor Save should be enabled for a dirty draft")
        Thread.sleep(forTimeInterval: 0.3) // let native apply the posted state
        mdMenuBarItem.click()
        XCTAssertTrue(saveItem.waitForExistence(timeout: 5))
        XCTAssertTrue(saveItem.isEnabled, "Save must be enabled when editing + dirty")
        app.typeKey(.escape, modifierFlags: [])
        app.terminate()

        // Part B: a .mmd-only folder — the auto-selected mermaid document keeps
        // "Edit Markdown" disabled (fence round-trip exclusion).
        let mmdRoot = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: mmdRoot) }
        try "graph TD; A-->B".write(to: mmdRoot.appendingPathComponent("diagram.mmd"), atomically: true, encoding: .utf8)
        let app2 = launch(in: mmdRoot)
        defer { app2.terminate() }
        let md2 = app2.menuBarItems["Markdown"]
        XCTAssertTrue(md2.waitForExistence(timeout: 10))
        md2.click()
        let edit2 = md2.menuItems["Edit Markdown"]
        XCTAssertTrue(edit2.waitForExistence(timeout: 5))
        XCTAssertFalse(edit2.isEnabled, "Edit Markdown must be disabled for a .mmd selection")
        XCTAssertFalse(md2.menuItems["Save Markdown…"].exists)
        app2.typeKey(.escape, modifierFlags: [])
    }

    func testMarkdownEditSave() throws {
        // P3 (end-to-end, plan §6): edit the selected markdown file and save —
        // the disk holds exactly the edited text, the preview re-renders the
        // saved content, and the menu leaves the editing branch.
        let originalInput = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let asciiInput = TISCopyCurrentASCIICapableKeyboardInputSource().takeRetainedValue()
        XCTAssertEqual(TISSelectInputSource(asciiInput), noErr)
        defer { TISSelectInputSource(originalInput) }
        let root = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let doc = root.appendingPathComponent("README.md")
        try "# Original".write(to: doc, atomically: true, encoding: .utf8)
        let app = launch(in: root)
        defer { app.terminate() }
        XCTAssertTrue(app.webViews.staticTexts["Original"].firstMatch.waitForExistence(timeout: 10))

        let mdMenuBarItem = app.menuBarItems["Markdown"]
        XCTAssertTrue(mdMenuBarItem.waitForExistence(timeout: 10))
        let mdItems = mdMenuBarItem.menuItems

        // Enter edit mode through the menu and wait for the web editor toolbar.
        mdMenuBarItem.click()
        mdItems["Edit Markdown"].click()
        let webSave = app.webViews.buttons["Save Markdown"]
        XCTAssertTrue(webSave.waitForExistence(timeout: 10))

        // Replace the whole text with different content.
        let preview = app.webViews.firstMatch
        focusMDEditor(app: app, preview: preview)
        app.typeKey("a", modifierFlags: .command)
        app.typeText("# Saved heading")
        XCTAssertTrue(eventually({ webSave.isEnabled }), "editor should be dirty after typing")
        Thread.sleep(forTimeInterval: 0.3) // let native apply the posted state

        // Save through the menu.
        mdMenuBarItem.click()
        let saveItem = mdItems["Save Markdown…"]
        XCTAssertTrue(saveItem.waitForExistence(timeout: 5))
        XCTAssertTrue(saveItem.isEnabled)
        saveItem.click()

        // The preview shows the saved content and the disk holds exactly the
        // edited text (the preview update only happens after the write).
        XCTAssertTrue(app.webViews.staticTexts["Saved heading"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(try String(contentsOf: doc, encoding: .utf8), "# Saved heading")

        // Out of edit mode: the menu is back on the Edit branch.
        mdMenuBarItem.click()
        XCTAssertTrue(mdItems["Edit Markdown"].waitForExistence(timeout: 5))
        XCTAssertFalse(mdItems["Save Markdown…"].exists, "menu must be out of the editing branch after save")
        XCTAssertFalse(mdItems["Cancel Editing"].exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    func testMarkdownEditCancelRestoresPreview() throws {
        // P2 (mirrors testJSONEditCancelRestoresPreview for markdown): the web
        // editor's Cancel button must leave edit mode on the native side too —
        // the preview is restored with the original content, the file on disk
        // is untouched, and the menu is back on the "Edit Markdown" branch.
        let originalInput = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let asciiInput = TISCopyCurrentASCIICapableKeyboardInputSource().takeRetainedValue()
        XCTAssertEqual(TISSelectInputSource(asciiInput), noErr)
        defer { TISSelectInputSource(originalInput) }
        let root = try makeFixtureFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let doc = root.appendingPathComponent("README.md")
        try "# Original content".write(to: doc, atomically: true, encoding: .utf8)
        let app = launch(in: root)
        defer { app.terminate() }
        XCTAssertTrue(app.webViews.staticTexts["Original content"].firstMatch.waitForExistence(timeout: 10))

        let mdMenuBarItem = app.menuBarItems["Markdown"]
        XCTAssertTrue(mdMenuBarItem.waitForExistence(timeout: 10))
        let mdItems = mdMenuBarItem.menuItems

        // Enter edit mode through the menu and wait for the web editor toolbar.
        mdMenuBarItem.click()
        mdItems["Edit Markdown"].click()
        let webSave = app.webViews.buttons["Save Markdown"]
        XCTAssertTrue(webSave.waitForExistence(timeout: 10))
        let webCancel = app.webViews.buttons["Cancel editing"]
        XCTAssertTrue(webCancel.waitForExistence(timeout: 10))

        // Make a dirty change, then cancel from the web editor's own button.
        let preview = app.webViews.firstMatch
        focusMDEditor(app: app, preview: preview)
        app.typeKey("a", modifierFlags: .command)
        app.typeText("# Changed but not saved")
        XCTAssertTrue(eventually({ webSave.isEnabled }), "editor should be dirty after typing")
        webCancel.click()
        XCTAssertTrue(eventually({ !webSave.exists }), "the web editor is torn down after cancel")

        // The preview is restored with the original content (not blank) and the
        // file on disk is unchanged.
        XCTAssertTrue(app.webViews.staticTexts["Original content"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(try String(contentsOf: doc, encoding: .utf8), "# Original content")

        // Native must be out of edit mode: the menu is back on the "Edit
        // Markdown" branch — no "Save Markdown…" / "Cancel Editing" items.
        mdMenuBarItem.click()
        XCTAssertTrue(mdItems["Edit Markdown"].waitForExistence(timeout: 5))
        XCTAssertFalse(mdItems["Save Markdown…"].exists, "menu must be out of the editing branch after cancel")
        XCTAssertFalse(mdItems["Cancel Editing"].exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    private func focusJSONEditor(app: XCUIApplication, preview: XCUIElement) {
        // The editor textarea (aria-label "JSON source editor") may be exposed as a
        // text field; otherwise a center click on the web view still lands in the
        // textarea (the toolbar occupies only a thin band at the top).
        let field = app.webViews.textFields["JSON source editor"]
        if field.waitForExistence(timeout: 2) {
            field.click()
        } else {
            preview.click()
        }
    }

    private func focusMDEditor(app: XCUIApplication, preview: XCUIElement) {
        // The editor textarea (aria-label "Markdown source editor") may be
        // exposed as a text field; otherwise a center click on the web view
        // still lands in the textarea (the toolbar occupies only a thin band
        // at the top).
        let field = app.webViews.textFields["Markdown source editor"]
        if field.waitForExistence(timeout: 2) {
            field.click()
        } else {
            preview.click()
        }
    }

    private func eventually(_ condition: @escaping () -> Bool, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if condition() { return true }
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    func testOpenFileThroughLaunchServices() throws {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".mdpreview-open-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("finder-open.md")
        try "# Finder open".write(to: file, atomically: true, encoding: .utf8)
        let app = XCUIApplication()
        app.launchArguments += ["-lastFolder", "", "-lastFile", ""]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        let running = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.dakastar.MDPreview.UITesting").first)
        let bundleURL = try XCTUnwrap(running.bundleURL)
        let opened = expectation(description: "Launch Services opened the file")
        NSWorkspace.shared.open([file], withApplicationAt: bundleURL, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        wait(for: [opened], timeout: 10)
        XCTAssertTrue(app.staticTexts["finder-open.md"].firstMatch.waitForExistence(timeout: 10))
    }

    private func makeFixtureFolder() throws -> URL {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".mdpreview-ui-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func launch(in root: URL) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-lastFolder", root.path, "-lastFile", ""]
        app.launch()
        return app
    }

}
