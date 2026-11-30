import CryptoKit
import Foundation
import XCTest
@testable import FileScannerCore

final class WorkspaceTests: XCTestCase {
    private var root: URL!
    private var savedDefaults: [String: Any] = [:]
    private let keys = ["lastFolder", "lastFile", "zoomLevel"]

    override func setUpWithError() throws {
        for key in keys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".mdpreview-test-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for key in keys {
            if let value = savedDefaults[key] { UserDefaults.standard.set(value, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        try FileManager.default.removeItem(at: root)
    }

    private func write(_ path: String, _ text: String = "") throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    @MainActor
    private func waitForScan(_ workspace: Workspace, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<200 {
            if !workspace.isScanning { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Scan did not finish", file: file, line: line)
    }

    @MainActor
    func testSelectionReloadAndMermaidConversion() async throws {
        let markdown = try write("README.md", "first")
        let mermaid = try write("diagram.mmd", "graph TD; A-->B")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        XCTAssertEqual(workspace.selection?.lastPathComponent, "README.md")
        XCTAssertEqual(workspace.markdown, "first")
        let version = workspace.renderVersion
        try Data("updated".utf8).write(to: markdown)
        workspace.reloadAll()
        XCTAssertEqual(workspace.markdown, "updated")
        XCTAssertGreaterThan(workspace.renderVersion, version)
        workspace.select(mermaid)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertEqual(workspace.markdown, "```mermaid\ngraph TD; A-->B\n```")
        XCTAssertNil(workspace.loadError)
    }

    @MainActor
    func testPasteIdentityReselectionAndCommands() throws {
        let workspace = Workspace()
        workspace.selectPastedJSON()
        XCTAssertNil(workspace.documentID)
        workspace.submitPastedJSON("{\"a\":1}")
        let firstID = workspace.documentID
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertEqual(workspace.markdown, "{\"a\":1}")
        XCTAssertNil(workspace.selection)
        workspace.requestJSONTreeExpandAll()
        XCTAssertEqual(workspace.jsonTreeCommand?.documentID, firstID)
        XCTAssertEqual(workspace.jsonTreeCommand?.renderVersion, workspace.renderVersion)
        XCTAssertEqual(workspace.jsonTreeCommand?.expanded, true)
        let commandID = workspace.jsonTreeCommand?.id
        workspace.requestJSONTreeCollapseAll()
        XCTAssertNotEqual(workspace.jsonTreeCommand?.id, commandID)
        XCTAssertEqual(workspace.jsonTreeCommand?.expanded, false)
        workspace.selectPastedJSON()
        XCTAssertEqual(workspace.documentID, firstID)
        workspace.submitPastedJSON("[]")
        XCTAssertNotEqual(workspace.documentID, firstID)
        workspace.reloadAll()
        XCTAssertEqual(workspace.markdown, "[]")
        XCTAssertTrue(workspace.recentFiles.isEmpty)
    }

    @MainActor
    func testPastedSaveUsesInjectedPanel() throws {
        let workspace = Workspace()
        workspace.submitPastedJSON("{\"a\":1}")
        // Enter edit mode and report the live editor as dirty + valid (as the web layer
        // would), so `requestJSONSave` passes its guard.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(
            documentID: workspace.documentID?.payloadString, dirty: true, valid: true, error: nil)

        let target = root.appendingPathComponent("saved-paste.json")
        var calls: [String] = []
        workspace.jsonSavePanelHandler = { name in
            calls.append(name)
            return (url: target, cancelled: false)
        }
        workspace.requestJSONSave()
        XCTAssertNotNil(workspace.jsonSaveCommand)
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: "{\"a\":2}", error: nil)

        // The injected panel was used (with the default name) instead of a modal one.
        XCTAssertEqual(calls, ["pasted.json"])
        // The target file holds exactly the saved text.
        XCTAssertEqual(try Data(contentsOf: target), Data("{\"a\":2}".utf8))
        // The chosen location is not a file location for this window: it is not treated
        // as a recent file and does not touch the last-folder/last-file defaults.
        XCTAssertFalse(workspace.recentFiles.contains { $0.path == target.path })
        XCTAssertNil(UserDefaults.standard.object(forKey: "lastFolder"))
        XCTAssertNil(UserDefaults.standard.object(forKey: "lastFile"))
    }

    @MainActor
    func testPastedSaveCancelResetsEditing() throws {
        let workspace = Workspace()
        workspace.submitPastedJSON("{\"a\":1}")
        // Enter edit mode and report the live editor as dirty + valid (as the web layer
        // would), so `requestJSONSave` passes its guard.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(
            documentID: workspace.documentID?.payloadString, dirty: true, valid: true, error: nil)

        // The injected panel reports the user cancelled the save (a URL may still be
        // present as the pre-filled default; cancellation must take precedence).
        let candidate = root.appendingPathComponent("cancelled-paste.json")
        var calls: [String] = []
        workspace.jsonSavePanelHandler = { name in
            calls.append(name)
            return (url: candidate, cancelled: true)
        }
        workspace.requestJSONSave()
        XCTAssertNotNil(workspace.jsonSaveCommand)
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: "{\"a\":2}", error: nil)

        // Cancellation writes nothing to disk.
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.path))
        // The cancel path resets the editing state instead of leaking it: no longer
        // editing, no longer dirty, and validity restored for the next action.
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertFalse(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        // The outcome is reported as a cancellation notice.
        XCTAssertEqual(workspace.jsonSaveNotice, "未儲存（已取消）。")
        // The memory-only pasted document is untouched by the cancelled save.
        XCTAssertEqual(workspace.markdown, "{\"a\":1}")
    }

    @MainActor
    func testSearchNavigationAndExpandedRows() async throws {
        _ = try write("README.md", "readme")
        let nested = try write("docs/guide.md", "guide")
        _ = try write("notes.md", "notes")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        XCTAssertEqual(workspace.relativePath(of: nested), "docs/guide.md")
        XCTAssertEqual(workspace.relativeDirectory(of: nested), "docs")
        XCTAssertEqual(workspace.visibleRows.map(\.depth), [0, 0, 0])
        workspace.toggleExpanded(root.appendingPathComponent("docs"))
        XCTAssertEqual(workspace.visibleRows.map(\.depth), [0, 1, 0, 0])
        workspace.filter = " GUIDE "
        XCTAssertEqual(workspace.filteredFiles.map(\.lastPathComponent), ["guide.md"])
        XCTAssertEqual(workspace.quickOpenResults(for: "gd").map(\.lastPathComponent), ["guide.md"])
        workspace.select(nested)
        XCTAssertTrue(workspace.isExpanded(root.appendingPathComponent("docs")))
        XCTAssertEqual(workspace.quickOpenResults(for: "").first?.lastPathComponent, "guide.md")
        workspace.selectAdjacent(1)
        XCTAssertEqual(workspace.selection?.lastPathComponent, "notes.md")
        workspace.selectAdjacent(-1)
        XCTAssertEqual(workspace.selection?.lastPathComponent, "guide.md")
    }

    @MainActor
    func testJSONSizeAndExternalSymlinkAreRejected() async throws {
        let large = try write("large.json")
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(FileScanner.jsonSizeLimit + 1))
        try handle.close()
        let external = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try Data("{}".utf8).write(to: external)
        defer { try? FileManager.default.removeItem(at: external) }
        let link = root.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(large)
        XCTAssertEqual(workspace.jsonSizeLimitExceeded?.actualSize, FileScanner.jsonSizeLimit + 1)
        // C3: the read was refused (jsonSizeLimitExceeded set, content not loaded), so
        // the document is never offered for editing.
        XCTAssertFalse(workspace.canEditJSON)
        XCTAssertTrue(workspace.markdown.isEmpty)
        XCTAssertNotNil(workspace.loadError)
        workspace.select(link)
        XCTAssertNil(workspace.jsonSizeLimitExceeded)
        XCTAssertNotNil(workspace.loadError)
        XCTAssertTrue(workspace.markdown.isEmpty)
    }

    @MainActor
    func testZoomClampAndPasteByteLimit() {
        let workspace = Workspace()
        workspace.zoom(by: 100)
        XCTAssertEqual(workspace.zoomLevel, 3)
        workspace.zoom(by: -100)
        XCTAssertEqual(workspace.zoomLevel, 0.5)
        workspace.resetZoom()
        XCTAssertEqual(workspace.zoomLevel, 1)
        XCTAssertFalse(Workspace.exceedsPasteSizeLimit(String(repeating: "a", count: Workspace.pasteInputSizeLimit)))
        XCTAssertTrue(Workspace.exceedsPasteSizeLimit(String(repeating: "a", count: Workspace.pasteInputSizeLimit) + "é"))
    }

    func testByteFormattingAndFuzzyMatching() {
        XCTAssertEqual(ByteFormat.humanReadableBytes(1023), "1023 B")
        XCTAssertEqual(ByteFormat.humanReadableBytes(1024), "1.0 KiB")
        XCTAssertEqual(ByteFormat.humanReadableBytes(50 * 1024 * 1024), "50.0 MiB")
        XCTAssertEqual(FuzzyMatcher.score("", in: "abc"), 0)
        XCTAssertNil(FuzzyMatcher.score("xyz", in: "abc"))
        XCTAssertNotNil(FuzzyMatcher.score("GD", in: "guide.md"))
        XCTAssertGreaterThan(FuzzyMatcher.score("ab", in: "ab")!, FuzzyMatcher.score("ab", in: "axxb")!)
    }
    @MainActor
    func testLocalResourceBaseURLEncodesDirectory() {
        let file = URL(fileURLWithPath: "/Users/example/a folder/document.md")
        XCTAssertEqual(LocalSchemeHandler.baseURL(forDirectoryOf: file), "mdpreview://file/Users/example/a%20folder/")
    }

    @MainActor
    func testMissingFileErrorClearsOnSwitchAndPasteCanBeRestored() async throws {
        let good = try write("good.json", "{\"ok\":true}")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(root.appendingPathComponent("missing.md"))
        XCTAssertNotNil(workspace.loadError)
        XCTAssertEqual(workspace.markdown, "")
        XCTAssertEqual(workspace.documentKind, .markdown)
        workspace.submitPastedJSON("[]")
        let pasteID = workspace.documentID
        XCTAssertNil(workspace.loadError)
        workspace.select(good)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertEqual(workspace.markdown, "{\"ok\":true}")
        XCTAssertFalse(workspace.isPastedSelected)
        workspace.selectPastedJSON()
        XCTAssertEqual(workspace.documentID, pasteID)
        XCTAssertEqual(workspace.markdown, "[]")
    }

    @MainActor
    func testDropAndRecentFilesBehavior() async throws {
        let first = try write("first.md", "1")
        let second = try write("second.json", "2")
        let invalid = try write("ignored.txt", "3")
        let workspace = Workspace()
        XCTAssertFalse(workspace.handleDrop([]))
        XCTAssertFalse(workspace.handleDrop([invalid]))
        XCTAssertTrue(workspace.handleDrop([first]))
        try await waitForScan(workspace)
        XCTAssertEqual(workspace.selection?.lastPathComponent, "first.md")
        XCTAssertTrue(workspace.handleDrop([second]))
        workspace.select(first)
        XCTAssertEqual(workspace.recentFiles.map(\.lastPathComponent), ["first.md", "second.json"])
        XCTAssertEqual(workspace.quickOpenResults(for: "", limit: 1).map(\.lastPathComponent), ["first.md"])
    }

    @MainActor
    func testFileChangeReloadsSelectionAndNewFileAppears() async throws {
        let selected = try write("README.md", "before")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        try await Task.sleep(nanoseconds: 300_000_000)
        try Data("after".utf8).write(to: selected)
        _ = try write("added.md", "new")
        for _ in 0..<100 {
            if workspace.markdown == "after" && workspace.allFiles.contains(where: { $0.lastPathComponent == "added.md" }) { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("FSEvents did not reload the selected file and tree")
    }

    @MainActor
    func testNonJSONSelectionCannotEditJSON() async throws {
        let doc = try write("README.md", "# hello")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.selection?.lastPathComponent, "README.md")
        XCTAssertEqual(workspace.documentKind, .markdown)
        // C1: the edit/save flow is JSON-only; a Markdown selection is never offered
        // for editing.
        XCTAssertFalse(workspace.canEditJSON)
    }

    @MainActor
    func testOversizedJSONWithinSizeLimitCannotEditJSON() async throws {
        // C2: a valid JSON file between the edit limit (editorTextLimit) and the read
        // limit (jsonSizeLimit) loads normally, but is never offered for editing and
        // `requestJSONEditStart` must not produce an edit command.
        // Build ~6 MiB of valid JSON by repeating one small object (45 bytes, plus a
        // comma separator): total = 46 * count + 1 bytes.
        let unit = "{\"k\":\"abcdefghijklmnopqrstuvwxyz0123456789\"}"
        let count = 136_770
        let text = "[" + Array(repeating: unit, count: count).joined(separator: ",") + "]"
        let size = text.utf8.count
        XCTAssertGreaterThan(size, Workspace.editorTextLimit)
        XCTAssertLessThan(size, FileScanner.jsonSizeLimit)
        // Sanity: the payload really is valid JSON, not just large.
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(text.utf8)))

        let large = try write("large-edit.json", text)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(large)
        // Within the read limit: the content is loaded in full.
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertNil(workspace.loadError)
        XCTAssertNil(workspace.jsonSizeLimitExceeded)
        XCTAssertEqual(workspace.markdown, text)
        // Above the edit limit: no editing is offered and starting an edit is a no-op.
        XCTAssertFalse(workspace.canEditJSON)
        workspace.requestJSONEditStart()
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertNil(workspace.jsonEditCommand)
    }

    @MainActor
    func testRequestJSONEditStartSetsStateAndEditingCommand() async throws {
        // C4: entering edit mode on a valid JSON selection sets the native editing
        // state and emits a one-shot `editing: true` command whose identity and
        // render version match the current document.
        let doc = try write("data.json", "{\"a\":1}")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertNil(workspace.loadError)
        XCTAssertTrue(workspace.canEditJSON)
        // Before starting: no edit state, no pending command.
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertNil(workspace.jsonEditCommand)
        let expectedID = workspace.documentID
        let expectedVersion = workspace.renderVersion
        workspace.requestJSONEditStart()
        // After starting: native state flips to editing and the one-shot command
        // carries the current document identity and render version.
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertEqual(workspace.jsonEditCommand?.editing, true)
        XCTAssertEqual(workspace.jsonEditCommand?.documentID, expectedID)
        XCTAssertEqual(workspace.jsonEditCommand?.renderVersion, expectedVersion)
        // The command still matches the current document (nothing reloaded in between).
        XCTAssertEqual(workspace.jsonEditCommand?.documentID, workspace.documentID)
        XCTAssertEqual(workspace.jsonEditCommand?.renderVersion, workspace.renderVersion)
    }

    @MainActor
    func testRequestJSONEditStartIsIdempotentAndNonJSONNoop() async throws {
        // C5: `requestJSONEditStart` is idempotent while editing — repeated calls do
        // not emit a new command or change its id — and it is a no-op for a non-JSON
        // document.
        let md = try write("README.md", "# hello")
        let doc = try write("data.json", "{\"a\":1}")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // Non-JSON selection: start is a no-op (no edit state, no command).
        workspace.select(md)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertFalse(workspace.canEditJSON)
        workspace.requestJSONEditStart()
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertNil(workspace.jsonEditCommand)

        // JSON selection: the first call starts editing and emits one command.
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertTrue(workspace.canEditJSON)
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        let first = workspace.jsonEditCommand
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.editing, true)
        XCTAssertEqual(first?.documentID, workspace.documentID)
        XCTAssertEqual(first?.renderVersion, workspace.renderVersion)

        // Repeated calls while editing: the same command (same id) is preserved; no
        // new command is emitted.
        workspace.requestJSONEditStart()
        workspace.requestJSONEditStart()
        XCTAssertEqual(workspace.jsonEditCommand, first)
        XCTAssertEqual(workspace.jsonEditCommand?.id, first?.id)
        XCTAssertEqual(workspace.jsonEditCommand?.documentID, workspace.documentID)
        XCTAssertEqual(workspace.jsonEditCommand?.renderVersion, workspace.renderVersion)
        XCTAssertTrue(workspace.jsonEditing)
    }

    @MainActor
    func testEditStartCapturesFileBaselineAndPastedNil() async throws {
        // D1: entering JSON edit mode records a source-file baseline for later
        // external-change detection: the symlink-resolved path, size, modification
        // date, and — as the authoritative field — a content digest (SHA-256 of the
        // loaded text), which catches rewrites that preserve size and, on
        // coarse-resolution filesystems, even the modification date. A pasted
        // document has no source file, so its baseline is nil. A failed metadata
        // read degrades the baseline (no metadata) instead of aborting the edit.
        let original = "{\"a\":1}"
        let doc = try write("data.json", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.markdown, original)
        XCTAssertNil(workspace.jsonEditBaseline)

        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        let baseline = try XCTUnwrap(workspace.jsonEditBaseline)

        // The baseline targets the symlink-resolved source file.
        let resolved = doc.resolvingSymlinksInPath()
        XCTAssertEqual(baseline.resolvedPath, resolved.path)

        // Size and modification date match the file on disk at edit start.
        let onDisk = try resolved.resourceValues(forKeys: [.totalFileSizeKey, .contentModificationDateKey])
        XCTAssertEqual(baseline.size, onDisk.totalFileSize)
        XCTAssertEqual(baseline.modificationDate, onDisk.contentModificationDate)

        // The content digest is the SHA-256 of the content the editor started from
        // (the loaded text). It detects a same-size external rewrite: the size is
        // unchanged after the rewrite, but the digest differs.
        XCTAssertEqual(baseline.contentDigest, Data(SHA256.hash(data: Data(original.utf8))))
        let sameSizeRewrite = "{\"a\":2}"
        XCTAssertEqual(sameSizeRewrite.utf8.count, original.utf8.count)
        try Data(sameSizeRewrite.utf8).write(to: doc)
        let afterRewrite = try resolved.resourceValues(forKeys: [.totalFileSizeKey, .contentModificationDateKey])
        XCTAssertEqual(afterRewrite.totalFileSize, baseline.size)
        XCTAssertNotEqual(baseline.contentDigest, Data(SHA256.hash(data: Data(sameSizeRewrite.utf8))))
        // Restore the original bytes so the later phases start from a known state.
        try Data(original.utf8).write(to: doc)

        // Leaving edit mode releases the baseline (no stale snapshot lingers).
        workspace.requestJSONEditCancel()
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertNil(workspace.jsonEditBaseline)

        // Pasted document: edit start succeeds but the baseline stays nil — there
        // is no source file for it to drift from.
        workspace.submitPastedJSON("{\"p\":1}")
        XCTAssertTrue(workspace.isPastedSelected)
        XCTAssertNil(workspace.jsonEditBaseline)
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertNil(workspace.jsonEditBaseline)
        workspace.requestJSONEditCancel()
        XCTAssertNil(workspace.jsonEditBaseline)

        // Read errors degrade safely: the source file removed between selection
        // and edit start still allows the edit to start; the baseline falls back
        // to the content digest without metadata.
        let gone = try write("gone.json", "{\"c\":1}")
        workspace.select(gone)
        XCTAssertEqual(workspace.markdown, "{\"c\":1}")
        try FileManager.default.removeItem(at: gone)
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        let degraded = try XCTUnwrap(workspace.jsonEditBaseline)
        XCTAssertEqual(degraded.resolvedPath, gone.resolvingSymlinksInPath().path)
        XCTAssertNil(degraded.size)
        XCTAssertNil(degraded.modificationDate)
        XCTAssertEqual(degraded.contentDigest, Data(SHA256.hash(data: Data("{\"c\":1}".utf8))))
    }

    @MainActor
    func testEditStartBaselineFailsClosedWhenSelectionBecomesEscapingSymlink() async throws {
        // D1 follow-up (security): the baseline capture must not read metadata of a
        // file outside the opened folder. Reachable transition: the selected JSON
        // file is loaded from inside root, then — before edit start — an external
        // actor replaces it with a symlink whose target escapes the opened folder.
        // The selection URL is unchanged, so edit start resolves the symlink to the
        // external target. The capture must fail closed: no baseline is recorded
        // (so a later pre-save drift check sees an unavailable baseline and can
        // refuse the save) and no metadata of the external target (size,
        // modification date) is exposed.
        let original = "{\"a\":1}"
        let external = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".json")
        let externalBytes = Data(#"{"external":true}"#.utf8)
        try externalBytes.write(to: external)
        defer { try? FileManager.default.removeItem(at: external) }
        // Record the external file's own metadata and keep its size distinct from
        // the in-root document's, so the test can prove the baseline never read it.
        let externalMeta = try external.resourceValues(forKeys: [.totalFileSizeKey, .contentModificationDateKey])
        let externalSize = try XCTUnwrap(externalMeta.totalFileSize)
        let externalMtime = try XCTUnwrap(externalMeta.contentModificationDate)
        XCTAssertNotEqual(externalSize, original.utf8.count)

        let doc = try write("data.json", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        // Load phase: the in-root regular file loads fine.
        XCTAssertEqual(workspace.markdown, original)
        XCTAssertNil(workspace.loadError)
        XCTAssertTrue(workspace.canEditJSON)
        XCTAssertNil(workspace.jsonEditBaseline)

        // The transition: after load, before edit start, an external actor
        // replaces the in-root file with a symlink escaping the opened folder.
        try FileManager.default.removeItem(at: doc)
        try FileManager.default.createSymbolicLink(at: doc, withDestinationURL: external)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: doc.path), external.path)

        // Edit start: the selection now resolves to the external target.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertEqual(workspace.jsonEditCommand?.editing, true)

        // Fail closed: no baseline is captured for an out-of-boundary source file,
        // so no metadata of the external target is read or recorded. (The edit
        // itself still starts; the missing baseline is what a later pre-save check
        // must treat as a refusal.)
        XCTAssertNil(workspace.jsonEditBaseline)
        XCTAssertNotEqual(workspace.jsonEditBaseline?.size, externalSize)
        XCTAssertNotEqual(workspace.jsonEditBaseline?.modificationDate, externalMtime)

        // The external file was not touched: its bytes are unchanged.
        XCTAssertEqual(try Data(contentsOf: external), externalBytes)

        // Leaving edit mode keeps the baseline unavailable.
        workspace.requestJSONEditCancel()
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertNil(workspace.jsonEditBaseline)
    }

    @MainActor
    func testRequestJSONSaveOnlyWhenEditingDirtyAndValid() async throws {
        // C6: `requestJSONSave` emits a one-shot save command only when the live
        // editor is active (editing), reports dirty changes, and the content is
        // valid JSON; the command carries the current document identity and render
        // version. This guard matches the "Save JSON…" menu enable condition in
        // MDPreviewApp.swift (Save is shown only while editing and enabled only
        // when dirty+valid).
        let doc = try write("data.json", "{\"a\":1}")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertTrue(workspace.canEditJSON)
        let payloadID = workspace.documentID?.payloadString

        // Not editing yet: saving is a no-op (no command).
        XCTAssertFalse(workspace.jsonEditing)
        workspace.requestJSONSave()
        XCTAssertNil(workspace.jsonSaveCommand)

        // Editing but pristine (not dirty): saving is a no-op (no command).
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertFalse(workspace.jsonEditDirty)
        workspace.requestJSONSave()
        XCTAssertNil(workspace.jsonSaveCommand)

        // Dirty but invalid JSON: saving is a no-op (no command).
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: false, error: "expected value")
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertFalse(workspace.jsonEditValid)
        workspace.requestJSONSave()
        XCTAssertNil(workspace.jsonSaveCommand)

        // Editing + dirty + valid: a save command is emitted with the current
        // document identity and render version.
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        workspace.requestJSONSave()
        XCTAssertNotNil(workspace.jsonSaveCommand)
        XCTAssertEqual(workspace.jsonSaveCommand?.documentID, workspace.documentID)
        XCTAssertEqual(workspace.jsonSaveCommand?.renderVersion, workspace.renderVersion)
    }

    @MainActor
    func testRequestJSONEditCancelDiscardsDraftAndEmitsExitCommand() async throws {
        // C7: cancelling an edit discards the in-progress draft without writing
        // anything: the native editing/dirty state resets and a one-shot
        // `editing: false` command is emitted carrying the current document
        // identity and render version, while the original file's bytes on disk
        // stay unchanged.
        let original = "{\"a\":1}"
        let doc = try write("data.json", original)
        let originalBytes = try Data(contentsOf: doc)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertTrue(workspace.canEditJSON)
        let payloadID = workspace.documentID?.payloadString

        // Enter edit mode and simulate the web editor reporting in-progress
        // (dirty) changes.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertEqual(workspace.jsonEditCommand?.editing, true)
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)

        // Cancel: editing and dirty reset, and an `editing: false` command is
        // emitted for the current document.
        workspace.requestJSONEditCancel()
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertFalse(workspace.jsonEditDirty)
        // E2(a): an explicit cancel is the user's own action, so the
        // "unsaved changes discarded" notice must not fire here (it is reserved
        // for implicit document/folder/paste switches).
        XCTAssertNil(workspace.jsonSaveNotice)
        XCTAssertNotNil(workspace.jsonEditCommand)
        XCTAssertEqual(workspace.jsonEditCommand?.editing, false)
        XCTAssertEqual(workspace.jsonEditCommand?.documentID, workspace.documentID)
        XCTAssertEqual(workspace.jsonEditCommand?.renderVersion, workspace.renderVersion)

        // No write happened: the original file's bytes are unchanged.
        XCTAssertEqual(try Data(contentsOf: doc), originalBytes)
    }

    @MainActor
    func testJSONEditorStateAppliesOnlyToCurrentDocumentID() async throws {
        // C8: a state report from the web editor is applied only when its
        // documentID matches the current document, so a stale async report
        // (delivered after the selection changed) cannot move the dirty/valid
        // state that enables "Save JSON…".
        let a = try write("a.json", "{\"a\":1}")
        let b = try write("b.json", "{\"b\":2}")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // Current document is A, in edit mode.
        workspace.select(a)
        XCTAssertEqual(workspace.documentKind, .json)
        let aID = workspace.documentID?.payloadString
        XCTAssertNotNil(aID)
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)

        // A stale report for another document (B) must not change A's state.
        let bID = Workspace.DocumentID.file(path: b.standardizedFileURL.path).payloadString
        XCTAssertNotEqual(bID, aID)
        workspace.handleJSONEditorState(documentID: bID, dirty: true, valid: false, error: "stale B")
        XCTAssertFalse(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertNil(workspace.jsonEditorError)

        // A report with no identity is ignored as well.
        workspace.handleJSONEditorState(documentID: nil, dirty: true, valid: false, error: "no id")
        XCTAssertFalse(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertNil(workspace.jsonEditorError)

        // A's own reports are applied (dirty + valid, then invalid with error).
        workspace.handleJSONEditorState(documentID: aID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertNil(workspace.jsonEditorError)
        workspace.handleJSONEditorState(documentID: aID, dirty: true, valid: false, error: "expected value")
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertFalse(workspace.jsonEditValid)
        XCTAssertEqual(workspace.jsonEditorError, "expected value")

        // After switching to B, a late report for A must not change B's dirty/valid
        // either (the stale async report the gate exists to stop).
        workspace.select(b)
        XCTAssertEqual(workspace.documentID?.payloadString, bID)
        XCTAssertFalse(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        // Switching ended the edit on A, so the syntax error A's editor reported
        // must not survive: `jsonEditorError` is documented nil when not editing.
        XCTAssertNil(workspace.jsonEditorError)
        workspace.handleJSONEditorState(documentID: aID, dirty: true, valid: false, error: "late A")
        XCTAssertFalse(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
    }

    @MainActor
    func testJSONSaveResultFailureShowsNoticeKeepsEditingAndDoesNotWrite() async throws {
        // C9: a failed save result (the web editor's validation rejected the text,
        // e.g. invalid JSON) surfaces an unable-to-save notice carrying the error,
        // retains the editing session (the user can fix the JSON and retry), and
        // writes nothing — the original file's bytes on disk stay unchanged.
        let original = "{\"a\":1}"
        let doc = try write("data.json", original)
        let originalBytes = try Data(contentsOf: doc)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertTrue(workspace.canEditJSON)
        let payloadID = workspace.documentID?.payloadString

        // Enter edit mode and simulate the web editor reporting in-progress
        // (dirty) changes, so a save failure would normally be visible.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)

        // A failed save: an unable-to-save notice with the reported error is shown.
        workspace.requestJSONSave()
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: false, text: nil, error: "x")
        XCTAssertEqual(workspace.jsonSaveNotice, "無法儲存：x")

        // Editing is retained: the editor stays open with its dirty state intact
        // so the user can fix the JSON and retry the save.
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)

        // No write happened: the original file's bytes are unchanged, and no save
        // request has been consumed.
        XCTAssertEqual(try Data(contentsOf: doc), originalBytes)
        XCTAssertNotNil(workspace.jsonSaveCommand)
    }

    @MainActor
    func testInvalidEditorStateNeverSavesAndKeepsValidSourceFileUnchanged() async throws {
        // D4 (integration over C6/C9): the full invalid-JSON flow must make it
        // impossible to overwrite a valid source file. Two layers, both asserted:
        // (1) web editor layer — locked in by B3/B4 in test/editor.test.js
        // (invalid input disables the Save button and an invalid `requestSave`
        // posts {kind:"save", ok:false, error} with NO `text` property, so the
        // native side never receives invalid text as a save payload);
        // (2) native layer — this test: with the editor reporting an invalid
        // state, `requestJSONSave` emits no save command (the C6 guard, so the
        // native menu path cannot start a save of an invalid draft), and even
        // when the ok:false save result the editor posts for invalid input
        // (B4's message shape) reaches native directly, it only surfaces a
        // notice (C9) — no write, no pending command, editing retained, and the
        // valid source file's bytes stay exactly as they were.
        let original = "{\"a\":1}"
        let doc = try write("data.json", original)
        let originalBytes = try Data(contentsOf: doc)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertTrue(workspace.canEditJSON)
        let payloadID = workspace.documentID?.payloadString

        // Enter edit mode; the user has typed an invalid draft, so the web
        // editor reports dirty + invalid (the B3/B4 scenario).
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: false, error: "expected value")
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertFalse(workspace.jsonEditValid)

        // Native layer 1 (C6): an invalid editor state means no save command —
        // the native save path cannot even start for an invalid draft.
        workspace.requestJSONSave()
        XCTAssertNil(workspace.jsonSaveCommand)

        // Native layer 2 (C9): the exact message the web editor posts for an
        // invalid `requestSave` (B4: ok:false, nonempty error, no text) may
        // still reach native directly; it must only surface a notice.
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: false, text: nil, error: "Expected property name or '}' in JSON at position 1")
        XCTAssertNil(workspace.jsonSaveNotice)

        // The editing session is retained (the user can fix the draft and
        // retry), no save command was emitted or left pending, and the valid
        // source file was never touched by the invalid draft.
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertFalse(workspace.jsonEditValid)
        XCTAssertNil(workspace.jsonSaveCommand)
        XCTAssertEqual(try Data(contentsOf: doc), originalBytes)
    }

    @MainActor
    func testJSONSaveFileHappyPathWritesReloadsAndLeavesEditing() async throws {
        // C10: file save happy path — selecting a JSON file, editing it, and saving
        // atomically writes the new bytes to the original file, reloads the document
        // content from disk, leaves edit mode with a success notice, and advances the
        // render version so the web layer re-renders the saved content.
        let original = "{\"a\":1}"
        let saved = "{\"a\":2}"
        let doc = try write("data.json", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertTrue(workspace.canEditJSON)
        let payloadID = workspace.documentID?.payloadString

        // Enter edit mode and report dirty+valid state, as the web editor would; the
        // render version before the save is captured so its increment is measurable.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)
        let versionBefore = workspace.renderVersion

        // The save request is emitted (editing+dirty+valid guard passes) and the web
        // layer's validation reports the full text back for the native write.
        workspace.requestJSONSave()
        XCTAssertNotNil(workspace.jsonSaveCommand)
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: saved, error: nil)

        // Atomic write: the original file now holds exactly the saved bytes.
        XCTAssertEqual(try Data(contentsOf: doc), Data(saved.utf8))

        // Document reloaded from disk: in-memory content matches the saved text and
        // no load error is reported.
        XCTAssertEqual(workspace.markdown, saved)
        XCTAssertNil(workspace.loadError)

        // Edit mode left: state reset, no pending save, and the success notice names
        // the file.
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertFalse(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertNil(workspace.jsonSaveCommand)
        XCTAssertEqual(workspace.jsonSaveNotice, "已儲存 data.json。")

        // Render version advanced exactly once for the reload, and the emitted exit
        // command is gated on the same document with the new version so the web
        // layer cannot act on a stale document.
        XCTAssertEqual(workspace.renderVersion, versionBefore + 1)
        XCTAssertEqual(workspace.jsonEditCommand?.editing, false)
        XCTAssertEqual(workspace.jsonEditCommand?.documentID, workspace.documentID)
        XCTAssertEqual(workspace.jsonEditCommand?.renderVersion, workspace.renderVersion)

        // D5 (integrates B11 + C10): a successful save must leave the document ready
        // for re-editing from the written content. Re-requesting the edit resumes on
        // the same document identity (the identity the web editor keys its store by,
        // so the re-entry must not be treated as a new document) and the editor's
        // source is the reloaded — saved — text, not a stale in-progress draft.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertEqual(workspace.jsonEditCommand?.editing, true)
        // Same document ID as before the save: the re-entry targets the same
        // identity, so the web layer re-enters for the same store key.
        XCTAssertEqual(workspace.jsonEditCommand?.documentID, workspace.documentID)
        XCTAssertEqual(workspace.jsonEditCommand?.documentID?.payloadString, payloadID)
        // The reloaded content is exactly the saved text — the source the web
        // editor seeds from on re-entry — and the new edit command is gated on the
        // post-save render version, so it cannot act on the pre-save render.
        XCTAssertEqual(workspace.markdown, saved)
        XCTAssertEqual(workspace.jsonEditCommand?.renderVersion, workspace.renderVersion)
    }

    @MainActor
    func testUnsolicitedSaveResultCannotWriteFile() async throws {
        // Save-result correlation (request identity): a save result reaching
        // handleJSONSaveResult that no pending save request produced must be
        // rejected, not applied. Today the bridge's save message is accepted
        // unconditionally, so an unsolicited result — a `kind:"save"` postMessage
        // arriving with no `requestJSONSave` in flight (forged, stale, or from a
        // different flow) — writes the file even though the user never asked for a
        // save and no `jsonSaveCommand` was ever emitted.
        let original = "{\"a\":1}"
        let forged = "{\"a\":2}"
        let doc = try write("data.json", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertTrue(workspace.canEditJSON)
        let payloadID = workspace.documentID?.payloadString

        // Enter edit mode and report dirty+valid state, as the web editor would.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)

        // No save request: the user never pressed Save, so no save command exists.
        XCTAssertNil(workspace.jsonSaveCommand)

        // An unsolicited save result arrives over the bridge, carrying valid text
        // for the current document — exactly the shape of a real save result, but
        // with no request to correlate it to.
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: forged, error: nil)

        // The result must be rejected: the source file's bytes stay exactly as they
        // were, no save command appears out of thin air, the editing session is
        // preserved so a real request can still be made and retried, and a
        // rejection notice is surfaced instead of a success one.
        XCTAssertEqual(try Data(contentsOf: doc), Data(original.utf8))
        XCTAssertNil(workspace.jsonSaveCommand)
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertNil(workspace.jsonSaveNotice)
    }

    @MainActor
    func testSaveResultRequiresCurrentUnconsumedRequest() async throws {
        let doc = try write("data.json", "{}")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        workspace.requestJSONEditStart()
        let docID = workspace.documentID?.payloadString
        workspace.handleJSONEditorState(documentID: docID, dirty: true, valid: true, error: nil)
        workspace.requestJSONSave()
        let oldID = workspace.jsonSaveCommand!.id.uuidString
        workspace.requestJSONSave()
        let currentID = workspace.jsonSaveCommand!.id.uuidString
        workspace.handleJSONSaveResult(requestID: oldID, documentID: docID, ok: true, text: "1", error: nil)
        workspace.handleJSONSaveResult(requestID: currentID, documentID: "other", ok: true, text: "1", error: nil)
        XCTAssertEqual(try String(contentsOf: doc, encoding: .utf8), "{}")
        workspace.handleJSONSaveResult(requestID: currentID, documentID: docID, ok: false, text: nil, error: "failure")
        workspace.handleJSONSaveResult(requestID: currentID, documentID: docID, ok: true, text: "1", error: nil)
        XCTAssertEqual(try String(contentsOf: doc, encoding: .utf8), "{}")
        workspace.requestJSONSave()
        let cancelledID = workspace.jsonSaveCommand!.id.uuidString
        workspace.requestJSONEditCancel()
        workspace.requestJSONEditStart()
        workspace.handleJSONEditorState(documentID: docID, dirty: true, valid: true, error: nil)
        workspace.handleJSONSaveResult(requestID: cancelledID, documentID: docID, ok: true, text: "1", error: nil)
        XCTAssertEqual(try String(contentsOf: doc, encoding: .utf8), "{}")
        workspace.requestJSONSave()
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand!.id.uuidString, documentID: docID, ok: true, text: "1", error: nil)
        XCTAssertEqual(try String(contentsOf: doc, encoding: .utf8), "1")
    }

    @MainActor
    func testJSONSaveRefusesSymlinkEscapingRoot() async throws {
        // C11: save boundary — a selection whose resolved symlink escapes the opened
        // folder is refused: no bytes are written (the external target stays
        // unchanged), an explicit refusal notice is shown, and the editing session is
        // retained so the user can fix and retry or cancel. The reachable state is a
        // race while editing: after edit mode starts, the selected in-root file is
        // replaced by a symlink whose target lies outside the opened folder.
        let original = "{\"a\":1}"
        let external = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".json")
        let externalBytes = Data(#"{"external":true}"#.utf8)
        try externalBytes.write(to: external)
        defer { try? FileManager.default.removeItem(at: external) }
        let doc = try write("data.json", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertTrue(workspace.canEditJSON)
        let payloadID = workspace.documentID?.payloadString
        let versionBefore = workspace.renderVersion

        // Enter edit mode and report dirty+valid state, as the web editor would.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)

        // While editing, an external actor replaces the selected in-root file with a
        // symlink that escapes the opened folder. The selection URL is unchanged.
        try FileManager.default.removeItem(at: doc)
        try FileManager.default.createSymbolicLink(at: doc, withDestinationURL: external)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: doc.path), external.path)

        // Save: the resolved target sits outside root, so the write must be refused.
        workspace.requestJSONSave()
        let pendingSave = workspace.jsonSaveCommand
        XCTAssertNotNil(pendingSave)
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: "{\"a\":2}", error: nil)

        // Explicit refusal notice naming the boundary violation.
        XCTAssertEqual(workspace.jsonSaveNotice, "已拒絕儲存：目標位於目前資料夾外。")

        // Nothing was written: the external target's bytes are unchanged, and the
        // in-root path is still the escaping symlink (not replaced or overwritten).
        XCTAssertEqual(try Data(contentsOf: external), externalBytes)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: doc.path), external.path)

        // The rejected save is not re-emitted as a new command.
        XCTAssertEqual(workspace.jsonSaveCommand, pendingSave)

        // The editing session is retained (retry or cancel remains possible), the
        // baseline content was not reloaded, and no render or load error happened.
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertEqual(workspace.markdown, original)
        XCTAssertNil(workspace.loadError)
        XCTAssertEqual(workspace.renderVersion, versionBefore)
    }

    @MainActor
    func testSaveRefusesBaselineDriftAndKeepsEditing() async throws {
        // D2: before writing, a file save must prove the source is unchanged since
        // edit start by comparing a fresh, bounded read of the current on-disk
        // content against the edit-start baseline digest. Every form of drift — an
        // external rewrite (even a same-size rewrite with the modification date
        // restored), a missing or unreadable file, a changed resolved path, or
        // growth beyond the editor text limit — refuses the save without writing;
        // the editing session and the baseline are preserved so the user can retry
        // or cancel, and no reload/render happens. The unchanged-file happy path
        // stays covered by C10.
        let original = "{\"a\":1}"
        let doc = try write("data.json", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.markdown, original)
        let payloadID = try XCTUnwrap(workspace.documentID).payloadString
        let versionBefore = workspace.renderVersion

        // Enter edit mode with a captured baseline and report dirty+valid, as the
        // web editor would.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        let baseline = try XCTUnwrap(workspace.jsonEditBaseline)
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)

        // Drive one save attempt and return the command that was pending when the
        // result arrived, so each phase can assert the refused save is not
        // re-emitted or cleared.
        let driveSave: () -> Workspace.JSONSaveCommand? = {
            workspace.requestJSONSave()
            let pending = workspace.jsonSaveCommand
            XCTAssertNotNil(pending)
            workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: "{\"a\":2}", error: nil)
            return pending
        }
        // The shared refusal assertions: drift notice, editing session and baseline
        // preserved, content not reloaded, no render advance.
        let assertRefused: () -> Void = {
            XCTAssertEqual(workspace.jsonSaveNotice, "檔案在編輯期間被外部修改，已取消儲存。")
            XCTAssertTrue(workspace.jsonEditing)
            XCTAssertTrue(workspace.jsonEditDirty)
            XCTAssertTrue(workspace.jsonEditValid)
            XCTAssertEqual(workspace.jsonEditBaseline, baseline)
            XCTAssertEqual(workspace.markdown, original)
            XCTAssertNil(workspace.loadError)
            XCTAssertEqual(workspace.renderVersion, versionBefore)
        }

        // Phase 1: an external rewrite with different content (and size) while
        // editing. The save is refused and nothing is written.
        let rewritten = "{\"b\":999}"
        try Data(rewritten.utf8).write(to: doc)
        let pending1 = driveSave()
        assertRefused()
        XCTAssertEqual(try Data(contentsOf: doc), Data(rewritten.utf8))
        XCTAssertEqual(workspace.jsonSaveCommand, pending1)

        // Phase 2: the hard case — a same-size external rewrite with the
        // modification date restored. Size is unchanged and the mtime is set back
        // to the original (the restoration is exact to the filesystem's second
        // granularity), so any size/mtime-based check considers the file
        // unchanged; only the content digest detects it, and the save must still
        // be refused.
        let sameSize = "{\"a\":2}"
        XCTAssertEqual(sameSize.utf8.count, original.utf8.count)
        try Data(original.utf8).write(to: doc)
        // Path-based reads: URL.resourceValues caches per URL instance, so the
        // before/after state is read fresh by path.
        let mtime = try XCTUnwrap(
            (try FileManager.default.attributesOfItem(atPath: doc.path))[.modificationDate] as? Date)
        try Data(sameSize.utf8).write(to: doc)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: doc.path)
        let after = try FileManager.default.attributesOfItem(atPath: doc.path)
        XCTAssertEqual(after[.size] as? Int, original.utf8.count)
        // The restored mtime is indistinguishable from the original at the
        // filesystem's resolution (same second).
        let afterMtime = try XCTUnwrap(after[.modificationDate] as? Date)
        XCTAssertEqual(afterMtime.timeIntervalSince(mtime).magnitude, 0,
                       accuracy: 1.0)
        let pending2 = driveSave()
        assertRefused()
        XCTAssertEqual(try Data(contentsOf: doc), Data(sameSize.utf8))
        XCTAssertEqual(workspace.jsonSaveCommand, pending2)

        // Phase 3: the source file is deleted while editing. The save is refused
        // before any write, so the file is not recreated, and the session is kept.
        try FileManager.default.removeItem(at: doc)
        let pending3 = driveSave()
        assertRefused()
        XCTAssertFalse(FileManager.default.fileExists(atPath: doc.path))
        XCTAssertEqual(workspace.jsonSaveCommand, pending3)

        // Phase 4: the source path is replaced by a symlink to a different
        // in-root file. The save boundary check still passes, but the resolved
        // path no longer matches the baseline's, so the save is refused and the
        // symlinked-to file is not written.
        let other = try write("other.json", "{\"other\":true}")
        let otherBytes = try Data(contentsOf: other)
        try FileManager.default.createSymbolicLink(at: doc, withDestinationURL: other)
        let pending4 = driveSave()
        assertRefused()
        XCTAssertEqual(try Data(contentsOf: other), otherBytes)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: doc.path), other.path)
        XCTAssertEqual(workspace.jsonSaveCommand, pending4)

        // Phase 5: the source grows beyond the editor text limit. The bounded
        // pre-save read cannot equal the editor's text, so the save is refused
        // without reading (or writing) past the limit.
        let oversizedSize = Workspace.editorTextLimit + 1
        try FileManager.default.removeItem(at: doc)
        try Data(repeating: 0x20, count: oversizedSize).write(to: doc)
        let pending5 = driveSave()
        assertRefused()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: doc.path)[.size] as? Int,
                       oversizedSize)
        XCTAssertEqual(workspace.jsonSaveCommand, pending5)
    }

    @MainActor
    func testSaveRefusesWhenBaselineMissingAfterEscapingEditStart() async throws {
        // D2 (missing-baseline path): the edit started while the selected source
        // already escaped the opened folder, so the baseline capture failed closed
        // (D1 follow-up) and no baseline exists. While editing, an external actor
        // then replaces the escaping symlink with a regular in-root file, so the
        // save boundary check now passes — but with no baseline to compare
        // against, the save must still be refused: drift cannot be verified.
        // Nothing is written and the editing session is preserved.
        let original = "{\"a\":1}"
        let external = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".json")
        let externalBytes = Data(#"{"external":true}"#.utf8)
        try externalBytes.write(to: external)
        defer { try? FileManager.default.removeItem(at: external) }
        let doc = try write("data.json", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.markdown, original)
        let payloadID = try XCTUnwrap(workspace.documentID).payloadString
        let versionBefore = workspace.renderVersion

        // Replace the in-root file with an escaping symlink, then start the edit:
        // the capture fails closed and no baseline is recorded.
        try FileManager.default.removeItem(at: doc)
        try FileManager.default.createSymbolicLink(at: doc, withDestinationURL: external)
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertNil(workspace.jsonEditBaseline)
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)

        // While editing, an external actor replaces the escaping symlink with a
        // regular in-root file. The resolved path now sits inside the opened
        // folder, so only the missing baseline stands between the write and the
        // source.
        let inRootBytes = Data(#"{"x":1}"#.utf8)
        try FileManager.default.removeItem(at: doc)
        try inRootBytes.write(to: doc)
        XCTAssertTrue(FileManager.default.fileExists(atPath: doc.path))

        workspace.requestJSONSave()
        let pending = workspace.jsonSaveCommand
        XCTAssertNotNil(pending)
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: "{\"a\":2}", error: nil)

        // Refused because the edit-start baseline is unavailable.
        XCTAssertEqual(workspace.jsonSaveNotice, "無法驗證檔案在編輯期間未被外部修改，已取消儲存。")
        XCTAssertEqual(workspace.jsonSaveCommand, pending)

        // Nothing was written: the in-root file keeps the bytes the external
        // actor placed there.
        XCTAssertEqual(try Data(contentsOf: doc), inRootBytes)

        // The editing session is preserved (retry or cancel), with no baseline and
        // no reload/render.
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertNil(workspace.jsonEditBaseline)
        XCTAssertEqual(workspace.markdown, original)
        XCTAssertNil(workspace.loadError)
        XCTAssertEqual(workspace.renderVersion, versionBefore)
    }

    @MainActor
    func testPreSaveDigestFailsClosedOnMidReadError() throws {
        // D2 fail-closed: a read error mid-way (not EOF) must produce a nil
        // digest, even when the bytes read before the error are exactly the
        // content the baseline digests. Digesting the partial read would claim
        // "unchanged" and let the save through. The reader seam only replaces
        // how bytes are obtained (same already-resolved URL, same cap), so it
        // does not expand the read boundary.
        let content = "{\"a\":1}"
        let doc = try write("data.json", content)
        let baseline = try XCTUnwrap(Workspace.currentContentDigest(of: doc))
        let bytes = Array(try Data(contentsOf: doc))

        // The reader serves exactly the current (baseline-matching) bytes and
        // then hits a read error: the partial read is indistinguishable from an
        // unchanged source.
        XCTAssertNil(
            Workspace.currentContentDigest(
                of: doc,
                reader: ScriptedSourceReader(serving: bytes, errorWhenExhausted: true)),
            "a mid-read error must fail closed (nil), not digest the partial bytes")

        // Control: the same bytes read to completion digest to the baseline, so
        // what fails above is the error path, not the seam.
        XCTAssertEqual(
            try XCTUnwrap(Workspace.currentContentDigest(
                of: doc,
                reader: ScriptedSourceReader(serving: bytes, errorWhenExhausted: false))),
            baseline)
    }

    @MainActor
    func testSelectingAnotherFileDiscardsInprogressEdit() async throws {
        // C12 + E2(a): unsaved changes are discarded when the active document
        // changes: selecting B while A is in edit mode resets the native editing
        // state (editing/dirty false, valid true), clears the editor error
        // (documented nil when not editing), loads B, and writes nothing — A's
        // bytes on disk stay unchanged. E2(a) refines the earlier silent behavior:
        // the discard surfaces a transient notice, but only when the discarded
        // edit had unsaved (dirty) changes; a pristine edit shows none. The normal
        // system window close (⌘W) is untouched — option (a) does not intercept it.
        let a = try write("a.json", "{\"a\":1}")
        let b = try write("b.json", "{\"b\":2}")
        let aBytes = try Data(contentsOf: a)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // Pristine control: enter edit mode on A and switch to B with no unsaved
        // changes — no discard notice fires.
        workspace.select(a)
        XCTAssertEqual(workspace.documentKind, .json)
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertFalse(workspace.jsonEditDirty)
        workspace.select(b)
        XCTAssertEqual(workspace.selection?.lastPathComponent, "b.json")
        XCTAssertEqual(workspace.markdown, "{\"b\":2}")
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertNil(workspace.jsonSaveNotice)
        XCTAssertEqual(try Data(contentsOf: a), aBytes)

        // Enter edit mode on A and simulate the web editor: dirty+valid, then the
        // user breaks the JSON (invalid with a reported error), then a save attempt
        // fails and leaves an unable-to-save notice.
        workspace.select(a)
        XCTAssertEqual(workspace.documentKind, .json)
        let aID = workspace.documentID?.payloadString
        XCTAssertNotNil(aID)
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(documentID: aID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)
        workspace.handleJSONEditorState(documentID: aID, dirty: true, valid: false, error: "expected value")
        XCTAssertFalse(workspace.jsonEditValid)
        XCTAssertEqual(workspace.jsonEditorError, "expected value")
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: false, text: nil, error: "bad save")
        XCTAssertNil(workspace.jsonSaveNotice)

        // Switch to B: the in-progress edit on A is discarded and B loads, with a
        // transient notice that unsaved changes were lost (replacing the older
        // save-failure notice).
        workspace.select(b)
        XCTAssertEqual(workspace.selection?.lastPathComponent, "b.json")
        XCTAssertEqual(workspace.markdown, "{\"b\":2}")

        // Native editing state fully reset, including the documented-nil editor
        // error.
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertFalse(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertNil(workspace.jsonEditorError)
        // E2(a): the dirty discard is surfaced, not silent.
        XCTAssertEqual(workspace.jsonSaveNotice, "有未儲存變更已丟棄。")

        // Nothing was written: A's bytes on disk are unchanged.
        XCTAssertEqual(try Data(contentsOf: a), aBytes)
    }

    @MainActor
    func testOpenFolderDiscardsInprogressEdit() async throws {
        // C13(a): opening another folder while a file (A) is in edit mode with a
        // dirty draft abandons the edit: the native editing state resets (including
        // the documented-nil editor error and any transient save notice), the new
        // folder's content loads, and nothing is written — A's bytes on disk stay
        // unchanged.
        let a = try write("a.json", "{\"a\":1}")
        let aBytes = try Data(contentsOf: a)
        let note = try write("other/note.md", "note")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // Enter edit mode on A and simulate the web editor reporting a dirty draft.
        workspace.select(a)
        XCTAssertEqual(workspace.documentKind, .json)
        let aID = workspace.documentID?.payloadString
        XCTAssertNotNil(aID)
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(documentID: aID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)

        // Open another folder: the in-progress edit on A is discarded and the new
        // folder's file loads.
        workspace.open(folder: root.appendingPathComponent("other"))
        try await waitForScan(workspace)
        XCTAssertEqual(workspace.rootURL?.lastPathComponent, "other")
        XCTAssertEqual(workspace.selection?.lastPathComponent, "note.md")
        XCTAssertEqual(workspace.markdown, "note")

        // Native editing state fully reset.
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertFalse(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertNil(workspace.jsonEditorError)
        // E2(a): the dirty discard is surfaced, and the notice survives the whole
        // switch — it is still present after the post-scan auto-selection of the
        // new folder's file.
        XCTAssertEqual(workspace.jsonSaveNotice, "有未儲存變更已丟棄。")

        // Nothing was written: A's bytes on disk are unchanged.
        XCTAssertEqual(try Data(contentsOf: a), aBytes)
    }

    @MainActor
    func testSubmitPastedJSONDiscardsInprogressEdit() async throws {
        // C13(b): submitting a new pasted JSON document while a file (A) is in edit
        // mode with a dirty draft abandons the edit: the native editing state
        // resets, the pasted document becomes the active one (fresh identity,
        // in-memory only), and nothing is written — A's bytes on disk stay
        // unchanged.
        let a = try write("a.json", "{\"a\":1}")
        let aBytes = try Data(contentsOf: a)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // Enter edit mode on A and simulate the web editor reporting a dirty draft.
        workspace.select(a)
        XCTAssertEqual(workspace.documentKind, .json)
        let aID = workspace.documentID?.payloadString
        XCTAssertNotNil(aID)
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(documentID: aID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)

        // Submit a new pasted document: the in-progress edit on A is discarded.
        workspace.submitPastedJSON("{\"p\":1}")

        // Native editing state fully reset.
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertFalse(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertNil(workspace.jsonEditorError)
        // E2(a): the dirty discard is surfaced, not silent.
        XCTAssertEqual(workspace.jsonSaveNotice, "有未儲存變更已丟棄。")

        // The pasted document is now the active one, served from memory under a
        // fresh identity, without touching the file selection or recents.
        XCTAssertTrue(workspace.isPastedSelected)
        XCTAssertNil(workspace.selection)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertEqual(workspace.markdown, "{\"p\":1}")
        switch workspace.documentID {
        case .pasted: break
        default: XCTFail("Expected the pasted document identity")
        }
        XCTAssertEqual(workspace.recentFiles.map(\.lastPathComponent), ["a.json"])

        // Nothing was written: A's bytes on disk are unchanged.
        XCTAssertEqual(try Data(contentsOf: a), aBytes)
    }

    @MainActor
    func testSelectPastedJSONDiscardsInprogressEdit() async throws {
        // C13(c): re-selecting the window's most recent pasted document while a file
        // (A) is in edit mode with a dirty draft abandons the edit: the native
        // editing state resets, the pasted document becomes active again (keeping
        // its identity), and nothing is written — A's bytes on disk stay unchanged.
        let a = try write("a.json", "{\"a\":1}")
        let aBytes = try Data(contentsOf: a)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // A pasted document exists in this window first, so re-selecting it is valid.
        workspace.submitPastedJSON("{\"p\":1}")
        let pasteID = workspace.documentID
        XCTAssertNotNil(pasteID)

        // Switch back to A and enter edit mode with a dirty draft.
        workspace.select(a)
        XCTAssertFalse(workspace.isPastedSelected)
        XCTAssertEqual(workspace.documentKind, .json)
        let aID = workspace.documentID?.payloadString
        XCTAssertNotNil(aID)
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(documentID: aID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)

        // Re-select the pasted document: the in-progress edit on A is discarded.
        workspace.selectPastedJSON()

        // Native editing state fully reset.
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertFalse(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertNil(workspace.jsonEditorError)
        // E2(a): the dirty discard is surfaced, not silent.
        XCTAssertEqual(workspace.jsonSaveNotice, "有未儲存變更已丟棄。")

        // The pasted document is active again with its original identity kept.
        XCTAssertTrue(workspace.isPastedSelected)
        XCTAssertNil(workspace.selection)
        XCTAssertEqual(workspace.documentID, pasteID)
        XCTAssertEqual(workspace.markdown, "{\"p\":1}")

        // Nothing was written: A's bytes on disk are unchanged.
        XCTAssertEqual(try Data(contentsOf: a), aBytes)
    }

    @MainActor
    func testFileSystemEventDoesNotReloadDuringEditing() async throws {
        // C14: while the selected file is in JSON edit mode, a folder-watch
        // event for that file must not reload its content: the in-memory
        // markdown stays the editor baseline (what was on disk when editing
        // started), so an external write cannot clobber the baseline the
        // editor compares against. The debounced tree rescan still runs while
        // editing so the sidebar stays fresh.
        let original = "{\"a\":1}"
        let doc = try write("data.json", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertEqual(workspace.markdown, original)

        // Control (not editing): the same event path reloads the selected file,
        // proving the event path exercised below is real and not vacuous.
        let firstExternal = "{\"a\":\"external-1\"}"
        try Data(firstExternal.utf8).write(to: doc)
        let controlVersion = workspace.renderVersion
        workspace.handleFileSystemEvents([doc.path])
        XCTAssertEqual(workspace.markdown, firstExternal)
        XCTAssertGreaterThan(workspace.renderVersion, controlVersion)

        // Enter edit mode; the reloaded content is now the editor baseline.
        let payloadID = workspace.documentID?.payloadString
        XCTAssertNotNil(payloadID)
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)
        let baseline = workspace.markdown
        let versionAtEditStart = workspace.renderVersion

        // An external actor rewrites the file while editing.
        let secondExternal = "{\"a\":\"external-2\"}"
        try Data(secondExternal.utf8).write(to: doc)
        XCTAssertEqual(try Data(contentsOf: doc), Data(secondExternal.utf8))

        // The folder-watch event fires for the selected file — the exact
        // entry point FolderWatcher's FSEvents callback uses. While editing,
        // the content must not be reloaded.
        workspace.handleFileSystemEvents([doc.path])

        // Baseline markdown intact: not replaced by the external content, no
        // reload happened (renderVersion unchanged), no load error, and the
        // editing session is unchanged.
        XCTAssertEqual(workspace.markdown, baseline)
        XCTAssertEqual(workspace.renderVersion, versionAtEditStart)
        XCTAssertNil(workspace.loadError)
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        // The external write is real and stays on disk (the test cannot rely
        // on the workspace to restore it).
        XCTAssertEqual(try Data(contentsOf: doc), Data(secondExternal.utf8))

        // The tree rescan path still runs while editing (the sidebar stays
        // fresh): a file created during editing appears after the debounced
        // rescan. The rescan re-binds by URL equality (a no-op for the same
        // path) and must not end the edit or reload the baseline.
        _ = try write("new-during-edit.md", "fresh")
        for _ in 0..<150 {
            if workspace.allFiles.contains(where: { $0.lastPathComponent == "new-during-edit.md" }) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(workspace.allFiles.contains(where: { $0.lastPathComponent == "new-during-edit.md" }))
        XCTAssertEqual(workspace.selection?.lastPathComponent, "data.json")
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertEqual(workspace.markdown, baseline)
    }

    @MainActor
    func testAtomicWriteJSON() throws {
        // A4: writeJSONData is the single atomic write seam for JSON saves. A successful
        // write leaves exactly the given bytes at the destination.
        let target = root.appendingPathComponent("a.json")
        try Workspace.writeJSONData(Data(#"{"a":1}"#.utf8), to: target)
        XCTAssertEqual(try Data(contentsOf: target), Data(#"{"a":1}"#.utf8))

        // When the destination is a directory the write must fail and leave no
        // half-written artifact behind (the atomic temp file is cleaned up).
        let dir = root.appendingPathComponent("partial-check")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertThrowsError(try Workspace.writeJSONData(Data(#"{"a":2}"#.utf8), to: dir))
        XCTAssertEqual(before, try FileManager.default.contentsOfDirectory(atPath: dir.path))
    }

    @MainActor
    func testSaveWriteFailurePreservesOriginalBytesNoticeAndEditing() async throws {
        // D3: a failed save write must leave the original file's bytes intact (no
        // partial artifact), surface a save-failure notice, and retain the editing
        // session — including its baseline — so the user can retry. The write
        // failure is injected through the deterministic JSONWriting seam: forcing a
        // real I/O failure via permissions is unreliable, and the seam leaves the
        // default (atomic) write untouched when unset.
        let original = "{\"a\":1}"
        let attempted = "{\"a\":2}"
        let doc = try write("data.json", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertTrue(workspace.canEditJSON)
        let payloadID = workspace.documentID?.payloadString
        let versionBefore = workspace.renderVersion

        // Enter edit mode and report dirty+valid state, as the web editor would.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        let baseline = workspace.jsonEditBaseline
        XCTAssertNotNil(baseline)
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: true, error: nil)
        XCTAssertTrue(workspace.jsonEditDirty)

        // Inject a writer that fails deterministically instead of performing the
        // default atomic write.
        let injected = FailingJSONWriter(error: DeterministicWriteError())
        workspace.jsonWriter = injected

        workspace.requestJSONSave()
        let pendingSave = workspace.jsonSaveCommand
        XCTAssertNotNil(pendingSave)
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: attempted, error: nil)

        // The write went through the seam exactly once, aimed at the exact resolved
        // destination and bytes the real atomic write would have used.
        XCTAssertEqual(injected.attempts, 1)
        XCTAssertEqual(injected.data, Data(attempted.utf8))
        XCTAssertEqual(injected.url, doc.resolvingSymlinksInPath())

        // The original file's bytes are preserved exactly (no partial artifact).
        XCTAssertEqual(try Data(contentsOf: doc), Data(original.utf8))

        // A save-failure notice carrying the write error is shown.
        XCTAssertEqual(workspace.jsonSaveNotice, "儲存失敗：test-write-failure")

        // The failed save is not re-emitted as a new command.
        XCTAssertEqual(workspace.jsonSaveCommand, pendingSave)

        // The editing session is retained (retry or cancel remains possible):
        // still editing with its dirty/valid state, the baseline kept for the next
        // pre-save check, and no reload of the source.
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertNil(workspace.jsonEditorError)
        XCTAssertEqual(workspace.jsonEditBaseline, baseline)
        XCTAssertEqual(workspace.markdown, original)
        XCTAssertNil(workspace.loadError)
        XCTAssertEqual(workspace.renderVersion, versionBefore)

        // A retry with the fault cleared (seam unset → default atomic write)
        // succeeds against the retained session.
        workspace.jsonWriter = nil
        workspace.requestJSONSave()
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: attempted, error: nil)
        XCTAssertEqual(try Data(contentsOf: doc), Data(attempted.utf8))
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertEqual(workspace.jsonSaveNotice, "已儲存 data.json。")
    }

    @MainActor
    func testForgedOKResultCannotOverwriteWithInvalidOrOversizedText() async throws {
        // Security fix (part 1): a save result reaching native must be treated as
        // untrusted. A forged ok:true result — invalid JSON text, or valid JSON
        // beyond the editor text limit — must be rejected BEFORE any write:
        // the original file's bytes stay exactly as they were, a notice is shown,
        // and the editing session is preserved so the user can retry. Conversely,
        // text the editor legitimately accepts must still save: the web editor's
        // JSON.parse-based validation accepts scalar fragments, so the native
        // re-validation must use fragment-allowing parsing.
        let original = "{\"a\":1}"
        let doc = try write("data.json", original)
        let originalBytes = try Data(contentsOf: doc)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertTrue(workspace.canEditJSON)
        let payloadID = workspace.documentID?.payloadString

        // Enter edit mode and report dirty+valid state, as the web editor would
        // for a good draft, so the forged results below plausibly follow a
        // legitimate save request.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        let baseline = workspace.jsonEditBaseline
        XCTAssertNotNil(baseline)
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: true, error: nil)
        let versionBefore = workspace.renderVersion

        workspace.requestJSONSave()
        let pendingSave = workspace.jsonSaveCommand
        XCTAssertNotNil(pendingSave)

        // A write seam that fails if any write is attempted: the rejections below
        // must happen before any write, so it must never be used.
        let writer = FailingJSONWriter(error: DeterministicWriteError())
        workspace.jsonWriter = writer

        // Forged result 1: ok:true with text that is NOT valid JSON.
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: "{not json", error: nil)
        XCTAssertEqual(workspace.jsonSaveNotice, "無法儲存：內容不是有效的 JSON。")
        XCTAssertEqual(writer.attempts, 0)
        XCTAssertEqual(try Data(contentsOf: doc), originalBytes)
        // The editing session is preserved (the user can retry) and the pending
        // save command is neither cleared nor re-emitted.
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertEqual(workspace.jsonEditBaseline, baseline)
        XCTAssertEqual(workspace.jsonSaveCommand, pendingSave)
        XCTAssertEqual(workspace.markdown, original)
        XCTAssertNil(workspace.loadError)
        XCTAssertEqual(workspace.renderVersion, versionBefore)

        // Forged result 2: ok:true with VALID JSON (a top-level string fragment)
        // one byte beyond the editor text limit.
        let oversized = "\"" + String(repeating: "1", count: Workspace.editorTextLimit - 1) + "\""
        XCTAssertEqual(oversized.utf8.count, Workspace.editorTextLimit + 1)
        // Premise: it is valid JSON, so only the size may reject it.
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(oversized.utf8), options: [.fragmentsAllowed]))
        workspace.requestJSONSave()
        let oversizedRequest = workspace.jsonSaveCommand
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: oversized, error: nil)
        XCTAssertEqual(workspace.jsonSaveNotice, "無法儲存：內容過大（\(oversized.utf8.count) 位元組），未儲存。")
        XCTAssertEqual(writer.attempts, 0)
        XCTAssertEqual(try Data(contentsOf: doc), originalBytes)
        XCTAssertTrue(workspace.jsonEditing)
        XCTAssertTrue(workspace.jsonEditDirty)
        XCTAssertTrue(workspace.jsonEditValid)
        XCTAssertEqual(workspace.jsonEditBaseline, baseline)
        XCTAssertEqual(workspace.jsonSaveCommand, oversizedRequest)
        XCTAssertEqual(workspace.markdown, original)
        XCTAssertEqual(workspace.renderVersion, versionBefore)

        // Legitimate saves still work: scalar fragments are accepted by the web
        // editor, so the fragment-allowing validation must not refuse them.
        workspace.jsonWriter = nil
        workspace.requestJSONSave()
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: "42", error: nil)
        XCTAssertEqual(try Data(contentsOf: doc), Data("42".utf8))
        XCTAssertEqual(workspace.jsonSaveNotice, "已儲存 data.json。")
        XCTAssertFalse(workspace.jsonEditing)
        XCTAssertEqual(workspace.markdown, "42")

        // A string fragment, on a re-entered edit session, is accepted too.
        workspace.requestJSONEditStart()
        XCTAssertTrue(workspace.jsonEditing)
        workspace.handleJSONEditorState(documentID: payloadID, dirty: true, valid: true, error: nil)
        workspace.requestJSONSave()
        XCTAssertNotNil(workspace.jsonSaveCommand)
        workspace.handleJSONSaveResult(requestID: workspace.jsonSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: #""hello""#, error: nil)
        XCTAssertEqual(try Data(contentsOf: doc), Data(#""hello""#.utf8))
        XCTAssertEqual(workspace.jsonSaveNotice, "已儲存 data.json。")
        XCTAssertEqual(workspace.markdown, #""hello""#)
    }

    // MARK: - Markdown edit (md_edit_plan.md P2/P3/P4)
    //
    // These tests are written against the plan before any implementation
    // exists: they are EXPECTED TO FAIL (red) because the referenced API —
    // canEditMarkdown / markdownEditing / markdownEditDirty / mdEditCommand /
    // mdSaveCommand / requestMDEditStart / requestMDEditCancel / requestMDSave
    // / handleMDEditorState / handleMDSaveResult / markdownEditBaseline /
    // markdownEOL / normalizeEOL — does not exist yet. They mirror the JSON
    // edit test group above (C1–D5, E2) one-to-one, per the plan's mapping
    // table (§3) and test plan (§6).

    @MainActor
    func testMarkdownEditEnableConditions() async throws {
        // P2: canEditMarkdown covers the editable markdown extensions (.md
        // .markdown .mdown .mkd .mkdn .mdx), excludes .mmd (mermaid is
        // preview-only; saving would round-trip through the ```mermaid fence),
        // and requires a loaded document within the editor text limit. .json
        // selections, pasted documents, and a missing selection are never
        // offered for markdown editing.
        let md = try write("README.md", "# hello")
        let alt = try write("alt.markdown", "alt")
        let mmd = try write("diagram.mmd", "graph TD; A-->B")
        let json = try write("data.json", "{\"a\":1}")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // No selection: nothing to edit.
        workspace.selection = nil
        XCTAssertNil(workspace.documentID)
        XCTAssertNil(workspace.documentKind)
        XCTAssertFalse(workspace.canEditMarkdown)
        workspace.requestMDEditStart()
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertNil(workspace.mdEditCommand)

        // A regular .md file is editable.
        workspace.select(md)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertNil(workspace.loadError)
        XCTAssertTrue(workspace.canEditMarkdown)

        // Alternate markdown extensions are editable too.
        workspace.select(alt)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertTrue(workspace.canEditMarkdown)

        // .mmd is previewed as markdown but is never editable (fence round-trip).
        workspace.select(mmd)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertFalse(workspace.canEditMarkdown)
        workspace.requestMDEditStart()
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertNil(workspace.mdEditCommand)

        // JSON selection: not a markdown document.
        workspace.select(json)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertFalse(workspace.canEditMarkdown)
        workspace.requestMDEditStart()
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertNil(workspace.mdEditCommand)

        // A missing file fails to load: there is no content to edit.
        workspace.select(root.appendingPathComponent("missing.md"))
        XCTAssertNotNil(workspace.loadError)
        XCTAssertFalse(workspace.canEditMarkdown)

        // Pasted document: always JSON, never a markdown file.
        workspace.submitPastedJSON("{\"p\":1}")
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertFalse(workspace.canEditMarkdown)
        workspace.requestMDEditStart()
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertNil(workspace.mdEditCommand)
    }

    @MainActor
    func testOversizedMarkdownCannotEdit() async throws {
        // §2.1: a markdown file above the editor text limit (5 MiB) loads
        // normally but is never offered for editing; requestMDEditStart is a
        // no-op (mirrors canEditJSON's behavior for editorTextLimit).
        let text = String(repeating: "a", count: Workspace.editorTextLimit + 1)
        let large = try write("large.md", text)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(large)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertNil(workspace.loadError)
        XCTAssertNil(workspace.jsonSizeLimitExceeded)
        XCTAssertEqual(workspace.markdown.utf8.count, Workspace.editorTextLimit + 1)
        XCTAssertFalse(workspace.canEditMarkdown)
        workspace.requestMDEditStart()
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertNil(workspace.mdEditCommand)
    }

    @MainActor
    func testRequestMDEditStartSetsStateAndCommand() async throws {
        // P2 (mirrors C4): entering edit mode on a markdown selection sets the
        // native editing state and emits a one-shot `editing: true` command
        // whose identity and render version match the current document.
        let doc = try write("notes.md", "# hello\n")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertNil(workspace.loadError)
        XCTAssertTrue(workspace.canEditMarkdown)
        // Before starting: no edit state, no pending command.
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertNil(workspace.mdEditCommand)
        let expectedID = workspace.documentID
        let expectedVersion = workspace.renderVersion
        workspace.requestMDEditStart()
        // After starting: native state flips to editing and the one-shot
        // command carries the current document identity and render version.
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertEqual(workspace.mdEditCommand?.editing, true)
        XCTAssertEqual(workspace.mdEditCommand?.documentID, expectedID)
        XCTAssertEqual(workspace.mdEditCommand?.renderVersion, expectedVersion)
        // The command still matches the current document (nothing reloaded in
        // between).
        XCTAssertEqual(workspace.mdEditCommand?.documentID, workspace.documentID)
        XCTAssertEqual(workspace.mdEditCommand?.renderVersion, workspace.renderVersion)
    }

    @MainActor
    func testRequestMDEditStartIsIdempotentAndNonMarkdownNoop() async throws {
        // P2 (mirrors C5): requestMDEditStart is idempotent while editing —
        // repeated calls do not emit a new command or change its id — and it
        // is a no-op for a non-markdown document.
        let json = try write("data.json", "{\"a\":1}")
        let doc = try write("notes.md", "# hello\n")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // Non-markdown selection: start is a no-op (no edit state, no command).
        workspace.select(json)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertFalse(workspace.canEditMarkdown)
        workspace.requestMDEditStart()
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertNil(workspace.mdEditCommand)

        // Markdown selection: the first call starts editing and emits one command.
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertTrue(workspace.canEditMarkdown)
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        let first = workspace.mdEditCommand
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.editing, true)
        XCTAssertEqual(first?.documentID, workspace.documentID)
        XCTAssertEqual(first?.renderVersion, workspace.renderVersion)

        // Repeated calls while editing: the same command (same id) is preserved;
        // no new command is emitted.
        workspace.requestMDEditStart()
        workspace.requestMDEditStart()
        XCTAssertEqual(workspace.mdEditCommand, first)
        XCTAssertEqual(workspace.mdEditCommand?.id, first?.id)
        XCTAssertEqual(workspace.mdEditCommand?.documentID, workspace.documentID)
        XCTAssertEqual(workspace.mdEditCommand?.renderVersion, workspace.renderVersion)
        XCTAssertTrue(workspace.markdownEditing)
    }

    @MainActor
    func testMDEditStartCapturesBaselineAndEOL() async throws {
        // P2/P4 (mirrors D1 + plan §4.2): entering markdown edit mode records
        // the shared edit-start baseline (symlink-resolved path, size,
        // modification date, and the authoritative SHA-256 content digest of
        // the loaded text) and captures the file's dominant EOL
        // (markdownEOL) so a later save can normalize the edited text back to
        // the file's style.
        let original = "# A\nline 1\nline 2\n"
        let doc = try write("notes.md", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.markdown, original)
        XCTAssertNil(workspace.markdownEditBaseline)

        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        let baseline = try XCTUnwrap(workspace.markdownEditBaseline)

        // The baseline targets the symlink-resolved source file.
        let resolved = doc.resolvingSymlinksInPath()
        XCTAssertEqual(baseline.resolvedPath, resolved.path)
        // Size and modification date match the file on disk at edit start.
        let onDisk = try resolved.resourceValues(forKeys: [.totalFileSizeKey, .contentModificationDateKey])
        XCTAssertEqual(baseline.size, onDisk.totalFileSize)
        XCTAssertEqual(baseline.modificationDate, onDisk.contentModificationDate)
        // The content digest is the SHA-256 of the content the editor started from.
        XCTAssertEqual(baseline.contentDigest, Data(SHA256.hash(data: Data(original.utf8))))

        // A pure LF file captures "\n".
        XCTAssertEqual(workspace.markdownEOL, "\n")

        // Leaving edit mode releases the baseline (no stale snapshot lingers).
        workspace.requestMDEditCancel()
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertNil(workspace.markdownEditBaseline)

        // A pure CRLF file captures "\r\n".
        let crlf = try write("crlf.md", "# A\r\nline 1\r\n")
        workspace.select(crlf)
        XCTAssertEqual(workspace.markdown, "# A\r\nline 1\r\n")
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertEqual(workspace.markdownEOL, "\r\n")
        XCTAssertNotNil(workspace.markdownEditBaseline)
        workspace.requestMDEditCancel()

        // A mixed file captures the majority style (3 CRLF vs 1 LF).
        let mixed = try write("mixed.md", "a\r\nb\r\nc\nd\r\n")
        workspace.select(mixed)
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertEqual(workspace.markdownEOL, "\r\n")
        workspace.requestMDEditCancel()
    }

    @MainActor
    func testRequestMDSaveOnlyWhenEditingDirty() async throws {
        // P3 (mirrors C6, minus validity): requestMDSave emits a one-shot save
        // command only while the editor is active and dirty. Markdown has no
        // validity concept (plan §2.2), so there is no valid gate.
        let doc = try write("notes.md", "# hello\n")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertTrue(workspace.canEditMarkdown)
        let payloadID = workspace.documentID?.payloadString

        // Not editing yet: saving is a no-op (no command).
        XCTAssertFalse(workspace.markdownEditing)
        workspace.requestMDSave()
        XCTAssertNil(workspace.mdSaveCommand)

        // Editing but pristine (not dirty): saving is a no-op (no command).
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertFalse(workspace.markdownEditDirty)
        workspace.requestMDSave()
        XCTAssertNil(workspace.mdSaveCommand)

        // Editing + dirty: a save command is emitted with the current document
        // identity and render version.
        workspace.handleMDEditorState(documentID: payloadID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)
        workspace.requestMDSave()
        XCTAssertNotNil(workspace.mdSaveCommand)
        XCTAssertEqual(workspace.mdSaveCommand?.documentID, workspace.documentID)
        XCTAssertEqual(workspace.mdSaveCommand?.renderVersion, workspace.renderVersion)
    }

    @MainActor
    func testMDEditCancelDiscardsDraftAndEmitsExitCommand() async throws {
        // P2 (mirrors C7): cancelling a markdown edit discards the in-progress
        // draft without writing anything: the native editing/dirty state resets
        // and a one-shot `editing: false` command is emitted carrying the
        // current document identity and render version, while the original
        // file's bytes on disk stay unchanged.
        let original = "# A\nbefore\n"
        let doc = try write("notes.md", original)
        let originalBytes = try Data(contentsOf: doc)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertTrue(workspace.canEditMarkdown)
        let payloadID = workspace.documentID?.payloadString

        // Enter edit mode and simulate the web editor reporting a dirty draft.
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertEqual(workspace.mdEditCommand?.editing, true)
        workspace.handleMDEditorState(documentID: payloadID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)

        // Cancel: editing and dirty reset, and an `editing: false` command is
        // emitted for the current document.
        workspace.requestMDEditCancel()
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertFalse(workspace.markdownEditDirty)
        // An explicit cancel is the user's own action, so the "unsaved changes
        // discarded" notice must not fire here (it is reserved for implicit
        // document/folder/paste switches).
        XCTAssertNil(workspace.jsonSaveNotice)
        XCTAssertNotNil(workspace.mdEditCommand)
        XCTAssertEqual(workspace.mdEditCommand?.editing, false)
        XCTAssertEqual(workspace.mdEditCommand?.documentID, workspace.documentID)
        XCTAssertEqual(workspace.mdEditCommand?.renderVersion, workspace.renderVersion)

        // No write happened: the original file's bytes are unchanged.
        XCTAssertEqual(try Data(contentsOf: doc), originalBytes)
    }

    @MainActor
    func testMDEditorStateAppliesOnlyToCurrentDocumentID() async throws {
        // P2 (mirrors C8): a state report from the web editor is applied only
        // when its documentID matches the current document, so a stale async
        // report (delivered after the selection changed) cannot move the dirty
        // state that enables "Save Markdown…".
        let a = try write("a.md", "# A\n")
        let b = try write("b.md", "# B\n")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // Current document is A, in edit mode.
        workspace.select(a)
        XCTAssertEqual(workspace.documentKind, .markdown)
        let aID = workspace.documentID?.payloadString
        XCTAssertNotNil(aID)
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)

        // A stale report for another document (B) must not change A's state.
        let bID = Workspace.DocumentID.file(path: b.standardizedFileURL.path).payloadString
        XCTAssertNotEqual(bID, aID)
        workspace.handleMDEditorState(documentID: bID, dirty: true)
        XCTAssertFalse(workspace.markdownEditDirty)

        // A report with no identity is ignored as well.
        workspace.handleMDEditorState(documentID: nil, dirty: true)
        XCTAssertFalse(workspace.markdownEditDirty)

        // A's own report is applied.
        workspace.handleMDEditorState(documentID: aID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)

        // After switching to B, a late report for A must not change B's dirty
        // state either (the stale async report the gate exists to stop).
        workspace.select(b)
        XCTAssertEqual(workspace.documentID?.payloadString, bID)
        XCTAssertFalse(workspace.markdownEditDirty)
        workspace.handleMDEditorState(documentID: aID, dirty: true)
        XCTAssertFalse(workspace.markdownEditDirty)
    }

    @MainActor
    func testMDSaveResultFailureShowsNoticeKeepsEditingAndDoesNotWrite() async throws {
        // P3 (mirrors C9): a failed save result (ok:false or missing text)
        // surfaces an unable-to-save notice, retains the editing session (the
        // user can retry), and writes nothing — the original file's bytes on
        // disk stay unchanged.
        let original = "# A\nbefore\n"
        let doc = try write("notes.md", original)
        let originalBytes = try Data(contentsOf: doc)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertTrue(workspace.canEditMarkdown)
        let payloadID = workspace.documentID?.payloadString

        // Enter edit mode and simulate the web editor reporting a dirty draft.
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        workspace.handleMDEditorState(documentID: payloadID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)

        // A failed save: an unable-to-save notice is shown.
        workspace.requestMDSave()
        workspace.handleMDSaveResult(requestID: workspace.mdSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: false, text: nil)
        XCTAssertNotNil(workspace.jsonSaveNotice)
        XCTAssertEqual(workspace.jsonSaveNotice?.hasPrefix("無法儲存："), true,
                       "unexpected failure notice: \(workspace.jsonSaveNotice ?? "nil")")

        // Editing is retained so the user can retry; nothing was written, and
        // the save request was consumed (no write happened for it).
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertTrue(workspace.markdownEditDirty)
        XCTAssertEqual(try Data(contentsOf: doc), originalBytes)
        XCTAssertNil(workspace.mdSaveCommand)
    }

    @MainActor
    func testMDSaveFileHappyPathWritesReloadsAndLeavesEditing() async throws {
        // P3 (mirrors C10 + D5): the file save happy path writes the edited
        // text atomically to the original file, reloads the document content
        // from disk, leaves edit mode with a success notice, and advances the
        // render version so the web layer re-renders the saved content.
        let original = "# A\nbefore\n"
        let saved = "# A\nafter\n"
        let doc = try write("notes.md", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertTrue(workspace.canEditMarkdown)
        let payloadID = workspace.documentID?.payloadString

        // Enter edit mode and report dirty state, as the web editor would; the
        // render version before the save is captured so its increment is measurable.
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        workspace.handleMDEditorState(documentID: payloadID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)
        let versionBefore = workspace.renderVersion

        // The save request is emitted (editing+dirty guard passes) and the web
        // layer reports the full text back for the native write.
        workspace.requestMDSave()
        XCTAssertNotNil(workspace.mdSaveCommand)
        workspace.handleMDSaveResult(requestID: workspace.mdSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: saved)

        // Atomic write: the original file now holds exactly the saved bytes.
        XCTAssertEqual(try Data(contentsOf: doc), Data(saved.utf8))

        // Document reloaded from disk: in-memory content matches the saved text
        // and no load error is reported.
        XCTAssertEqual(workspace.markdown, saved)
        XCTAssertNil(workspace.loadError)

        // Edit mode left: state reset, no pending save, the baseline released,
        // and the success notice names the file.
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertFalse(workspace.markdownEditDirty)
        XCTAssertNil(workspace.mdSaveCommand)
        XCTAssertNil(workspace.markdownEditBaseline)
        XCTAssertEqual(workspace.jsonSaveNotice, "已儲存 notes.md。")

        // Render version advanced exactly once for the reload, and the emitted
        // exit command is gated on the same document with the new version so
        // the web layer cannot act on a stale document.
        XCTAssertEqual(workspace.renderVersion, versionBefore + 1)
        XCTAssertEqual(workspace.mdEditCommand?.editing, false)
        XCTAssertEqual(workspace.mdEditCommand?.documentID, workspace.documentID)
        XCTAssertEqual(workspace.mdEditCommand?.renderVersion, workspace.renderVersion)

        // Re-editing resumes on the same document identity (the identity the
        // web editor keys its store by), seeded from the reloaded — saved —
        // text, gated on the post-save render version.
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertEqual(workspace.mdEditCommand?.editing, true)
        XCTAssertEqual(workspace.mdEditCommand?.documentID?.payloadString, payloadID)
        XCTAssertEqual(workspace.markdown, saved)
        XCTAssertEqual(workspace.mdEditCommand?.renderVersion, workspace.renderVersion)
    }

    @MainActor
    func testMDSaveRefusesSymlinkEscapingRoot() async throws {
        // P3 (mirrors C11): save boundary — a selection whose resolved symlink
        // escapes the opened folder is refused: no bytes are written (the
        // external target stays unchanged), an explicit refusal notice is
        // shown, and the editing session is retained so the user can retry or
        // cancel.
        let original = "# A\n"
        let external = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".md")
        let externalBytes = Data("# external\n".utf8)
        try externalBytes.write(to: external)
        defer { try? FileManager.default.removeItem(at: external) }
        let doc = try write("notes.md", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertTrue(workspace.canEditMarkdown)
        let payloadID = workspace.documentID?.payloadString
        let versionBefore = workspace.renderVersion

        // Enter edit mode and report a dirty draft, as the web editor would.
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        workspace.handleMDEditorState(documentID: payloadID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)

        // While editing, an external actor replaces the selected in-root file
        // with a symlink that escapes the opened folder. The selection URL is
        // unchanged.
        try FileManager.default.removeItem(at: doc)
        try FileManager.default.createSymbolicLink(at: doc, withDestinationURL: external)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: doc.path), external.path)

        // Save: the resolved target sits outside root, so the write must be
        // refused.
        workspace.requestMDSave()
        let pendingSave = workspace.mdSaveCommand
        XCTAssertNotNil(pendingSave)
        workspace.handleMDSaveResult(requestID: workspace.mdSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: "# A\nchanged\n")

        // Explicit refusal notice naming the boundary violation.
        XCTAssertEqual(workspace.jsonSaveNotice, "已拒絕儲存：目標位於目前資料夾外。")

        // Nothing was written: the external target's bytes are unchanged, and
        // the in-root path is still the escaping symlink (not replaced or
        // overwritten).
        XCTAssertEqual(try Data(contentsOf: external), externalBytes)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: doc.path), external.path)

        // The rejected save is not re-emitted as a new command; the editing
        // session is retained; no reload or render advance happened.
        XCTAssertEqual(workspace.mdSaveCommand, pendingSave)
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertTrue(workspace.markdownEditDirty)
        XCTAssertEqual(workspace.markdown, original)
        XCTAssertNil(workspace.loadError)
        XCTAssertEqual(workspace.renderVersion, versionBefore)
    }

    @MainActor
    func testMDSaveRefusesBaselineDriftAndKeepsEditing() async throws {
        // P3 (mirrors D2): before writing, a file save must prove the source is
        // unchanged since edit start by comparing a fresh, bounded read of the
        // current on-disk content against the edit-start baseline digest. Every
        // form of drift — an external rewrite (even a same-size rewrite with
        // the modification date restored), a missing or unreadable file, a
        // changed resolved path, or growth beyond the editor text limit —
        // refuses the save without writing; the editing session and the
        // baseline are preserved so the user can retry or cancel, and no
        // reload/render happens.
        let original = "# A\n"
        let doc = try write("notes.md", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.markdown, original)
        let payloadID = try XCTUnwrap(workspace.documentID).payloadString
        let versionBefore = workspace.renderVersion

        // Enter edit mode with a captured baseline and report dirty, as the
        // web editor would.
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        let baseline = try XCTUnwrap(workspace.markdownEditBaseline)
        workspace.handleMDEditorState(documentID: payloadID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)

        // Drive one save attempt and return the command that was pending when
        // the result arrived, so each phase can assert the refused save is not
        // re-emitted or cleared.
        let driveSave: () -> Workspace.MDSaveCommand? = {
            workspace.requestMDSave()
            let pending = workspace.mdSaveCommand
            XCTAssertNotNil(pending)
            workspace.handleMDSaveResult(requestID: workspace.mdSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: "# A\nchanged\n")
            return pending
        }
        // The shared refusal assertions: drift notice, editing session and
        // baseline preserved, content not reloaded, no render advance.
        let assertRefused: () -> Void = {
            XCTAssertEqual(workspace.jsonSaveNotice, "檔案在編輯期間被外部修改，已取消儲存。")
            XCTAssertTrue(workspace.markdownEditing)
            XCTAssertTrue(workspace.markdownEditDirty)
            XCTAssertEqual(workspace.markdownEditBaseline, baseline)
            XCTAssertEqual(workspace.markdown, original)
            XCTAssertNil(workspace.loadError)
            XCTAssertEqual(workspace.renderVersion, versionBefore)
        }

        // Phase 1: an external rewrite with different content (and size) while
        // editing. The save is refused and nothing is written.
        let rewritten = "# B\nmuch longer\n"
        try Data(rewritten.utf8).write(to: doc)
        let pending1 = driveSave()
        assertRefused()
        XCTAssertEqual(try Data(contentsOf: doc), Data(rewritten.utf8))
        XCTAssertEqual(workspace.mdSaveCommand, pending1)

        // Phase 2: the hard case — a same-size external rewrite with the
        // modification date restored. Size is unchanged and the mtime is set
        // back to the original (exact to the filesystem's second granularity),
        // so any size/mtime-based check considers the file unchanged; only the
        // content digest detects it, and the save must still be refused.
        let sameSize = "# A2\n"
        XCTAssertEqual(sameSize.utf8.count, original.utf8.count)
        try Data(original.utf8).write(to: doc)
        let mtime = try XCTUnwrap(
            (try FileManager.default.attributesOfItem(atPath: doc.path))[.modificationDate] as? Date)
        try Data(sameSize.utf8).write(to: doc)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: doc.path)
        let after = try FileManager.default.attributesOfItem(atPath: doc.path)
        XCTAssertEqual(after[.size] as? Int, original.utf8.count)
        let afterMtime = try XCTUnwrap(after[.modificationDate] as? Date)
        XCTAssertEqual(afterMtime.timeIntervalSince(mtime).magnitude, 0, accuracy: 1.0)
        let pending2 = driveSave()
        assertRefused()
        XCTAssertEqual(try Data(contentsOf: doc), Data(sameSize.utf8))
        XCTAssertEqual(workspace.mdSaveCommand, pending2)

        // Phase 3: the source file is deleted while editing. The save is refused
        // before any write, so the file is not recreated, and the session is kept.
        try FileManager.default.removeItem(at: doc)
        let pending3 = driveSave()
        assertRefused()
        XCTAssertFalse(FileManager.default.fileExists(atPath: doc.path))
        XCTAssertEqual(workspace.mdSaveCommand, pending3)

        // Phase 4: the source path is replaced by a symlink to a different
        // in-root file. The save boundary check still passes, but the resolved
        // path no longer matches the baseline's, so the save is refused and the
        // symlinked-to file is not written.
        let other = try write("other.md", "# other\n")
        let otherBytes = try Data(contentsOf: other)
        try FileManager.default.createSymbolicLink(at: doc, withDestinationURL: other)
        let pending4 = driveSave()
        assertRefused()
        XCTAssertEqual(try Data(contentsOf: other), otherBytes)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: doc.path), other.path)
        XCTAssertEqual(workspace.mdSaveCommand, pending4)

        // Phase 5: the source grows beyond the editor text limit. The bounded
        // pre-save read cannot equal the editor's text, so the save is refused
        // without reading (or writing) past the limit.
        let oversizedSize = Workspace.editorTextLimit + 1
        try FileManager.default.removeItem(at: doc)
        try Data(repeating: 0x20, count: oversizedSize).write(to: doc)
        let pending5 = driveSave()
        assertRefused()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: doc.path)[.size] as? Int,
                       oversizedSize)
        XCTAssertEqual(workspace.mdSaveCommand, pending5)
    }

    @MainActor
    func testMDSaveRefusesOversizedText() async throws {
        // P3 (mirrors the oversized branch of the forged-result security fix):
        // text beyond the editor text limit is rejected BEFORE any write: the
        // original file's bytes stay exactly as they were, a notice is shown,
        // and the editing session is preserved so the user can retry.
        let original = "# A\n"
        let doc = try write("notes.md", original)
        let originalBytes = try Data(contentsOf: doc)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertTrue(workspace.canEditMarkdown)
        let payloadID = workspace.documentID?.payloadString
        let versionBefore = workspace.renderVersion

        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        let baseline = workspace.markdownEditBaseline
        XCTAssertNotNil(baseline)
        workspace.handleMDEditorState(documentID: payloadID, dirty: true)

        // A write seam that fails if any write is attempted: the rejection must
        // happen before any write, so it must never be used.
        let writer = FailingJSONWriter(error: DeterministicWriteError())
        workspace.jsonWriter = writer
        defer { workspace.jsonWriter = nil }

        let oversized = String(repeating: "x", count: Workspace.editorTextLimit + 1)
        XCTAssertEqual(oversized.utf8.count, Workspace.editorTextLimit + 1)
        workspace.requestMDSave()
        let pending = workspace.mdSaveCommand
        XCTAssertNotNil(pending)
        workspace.handleMDSaveResult(requestID: workspace.mdSaveCommand?.id.uuidString, documentID: payloadID, ok: true, text: oversized)
        XCTAssertEqual(workspace.jsonSaveNotice, "無法儲存：內容過大（\(Workspace.editorTextLimit + 1) 位元組），未儲存。")
        XCTAssertEqual(writer.attempts, 0)
        XCTAssertEqual(try Data(contentsOf: doc), originalBytes)
        // The editing session is preserved (retry remains possible) and the
        // pending save command is neither cleared nor re-emitted.
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertTrue(workspace.markdownEditDirty)
        XCTAssertEqual(workspace.markdownEditBaseline, baseline)
        XCTAssertEqual(workspace.mdSaveCommand, pending)
        XCTAssertEqual(workspace.markdown, original)
        XCTAssertNil(workspace.loadError)
        XCTAssertEqual(workspace.renderVersion, versionBefore)
    }

    @MainActor
    func testMDSaveWriteFailurePreservesOriginalBytesNoticeAndEditing() async throws {
        // P3 (mirrors D3): a failed save write must leave the original file's
        // bytes intact (no partial artifact), surface a save-failure notice,
        // and retain the editing session — including its baseline — so the
        // user can retry. The write failure is injected through the
        // JSONWriting seam (reused by the markdown save path per plan §3).
        let original = "# A\nbefore\n"
        let attempted = "# A\nafter\n"
        let doc = try write("notes.md", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertTrue(workspace.canEditMarkdown)
        let payloadID = workspace.documentID?.payloadString
        let versionBefore = workspace.renderVersion

        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        let baseline = workspace.markdownEditBaseline
        XCTAssertNotNil(baseline)
        workspace.handleMDEditorState(documentID: payloadID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)

        // Inject a writer that fails deterministically instead of performing
        // the default atomic write.
        let injected = FailingJSONWriter(error: DeterministicWriteError())
        workspace.jsonWriter = injected

        workspace.requestMDSave()
        let pendingSave = workspace.mdSaveCommand
        XCTAssertNotNil(pendingSave)
        workspace.handleMDSaveResult(requestID: workspace.mdSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: attempted)

        // The write went through the seam exactly once, aimed at the exact
        // resolved destination and bytes the real atomic write would have used.
        XCTAssertEqual(injected.attempts, 1)
        XCTAssertEqual(injected.data, Data(attempted.utf8))
        XCTAssertEqual(injected.url, doc.resolvingSymlinksInPath())

        // The original file's bytes are preserved exactly (no partial artifact).
        XCTAssertEqual(try Data(contentsOf: doc), Data(original.utf8))

        // A save-failure notice carrying the write error is shown.
        XCTAssertEqual(workspace.jsonSaveNotice, "儲存失敗：test-write-failure")

        // The failed save is not re-emitted as a new command.
        XCTAssertEqual(workspace.mdSaveCommand, pendingSave)

        // The editing session is retained (retry or cancel remains possible):
        // still editing with its dirty state, the baseline kept for the next
        // pre-save check, and no reload of the source.
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertTrue(workspace.markdownEditDirty)
        XCTAssertEqual(workspace.markdownEditBaseline, baseline)
        XCTAssertEqual(workspace.markdown, original)
        XCTAssertNil(workspace.loadError)
        XCTAssertEqual(workspace.renderVersion, versionBefore)

        // A retry with the fault cleared (seam unset → default atomic write)
        // succeeds against the retained session.
        workspace.jsonWriter = nil
        workspace.requestMDSave()
        workspace.handleMDSaveResult(requestID: workspace.mdSaveCommand?.id.uuidString, documentID: workspace.documentID?.payloadString, ok: true, text: attempted)
        XCTAssertEqual(try Data(contentsOf: doc), Data(attempted.utf8))
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertEqual(workspace.jsonSaveNotice, "已儲存 notes.md。")
    }

    @MainActor
    func testMDSaveResultRequiresCurrentUnconsumedRequest() async throws {
        // P3 (mirrors testSaveResultRequiresCurrentUnconsumedRequest): a save
        // result reaching handleMDSaveResult is applied only when it matches
        // the current pending request identity, document identity, and render
        // version; stale, foreign, consumed, or cancelled requests are inert.
        let doc = try write("notes.md", "# A\n")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        workspace.requestMDEditStart()
        let docID = workspace.documentID?.payloadString
        workspace.handleMDEditorState(documentID: docID, dirty: true)
        workspace.requestMDSave()
        let oldID = workspace.mdSaveCommand!.id.uuidString
        workspace.requestMDSave()
        let currentID = workspace.mdSaveCommand!.id.uuidString
        workspace.handleMDSaveResult(requestID: oldID, documentID: docID, ok: true, text: "1")
        workspace.handleMDSaveResult(requestID: currentID, documentID: "other", ok: true, text: "1")
        XCTAssertEqual(try String(contentsOf: doc, encoding: .utf8), "# A\n")
        workspace.handleMDSaveResult(requestID: currentID, documentID: docID, ok: false, text: nil)
        workspace.handleMDSaveResult(requestID: currentID, documentID: docID, ok: true, text: "1")
        XCTAssertEqual(try String(contentsOf: doc, encoding: .utf8), "# A\n")
        workspace.requestMDSave()
        let cancelledID = workspace.mdSaveCommand!.id.uuidString
        workspace.requestMDEditCancel()
        workspace.requestMDEditStart()
        workspace.handleMDEditorState(documentID: docID, dirty: true)
        workspace.handleMDSaveResult(requestID: cancelledID, documentID: docID, ok: true, text: "1")
        XCTAssertEqual(try String(contentsOf: doc, encoding: .utf8), "# A\n")
        workspace.requestMDSave()
        workspace.handleMDSaveResult(requestID: workspace.mdSaveCommand!.id.uuidString, documentID: docID, ok: true, text: "1")
        XCTAssertEqual(try String(contentsOf: doc, encoding: .utf8), "1")
    }

    @MainActor
    func testSelectingAnotherFileDiscardsInprogressMDEdit() async throws {
        // P2 (mirrors C12 + E2(a)): unsaved changes are discarded when the
        // active document changes: selecting B while A is in edit mode resets
        // the native editing state (editing/dirty false), loads B, and writes
        // nothing — A's bytes on disk stay unchanged. The discard surfaces a
        // transient notice, but only when the discarded edit had unsaved
        // (dirty) changes; a pristine edit shows none.
        let a = try write("a.md", "# A\n")
        let b = try write("b.md", "# B\n")
        let aBytes = try Data(contentsOf: a)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // Pristine control: enter edit mode on A and switch to B with no
        // unsaved changes — no discard notice fires.
        workspace.select(a)
        XCTAssertEqual(workspace.documentKind, .markdown)
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertFalse(workspace.markdownEditDirty)
        workspace.select(b)
        XCTAssertEqual(workspace.selection?.lastPathComponent, "b.md")
        XCTAssertEqual(workspace.markdown, "# B\n")
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertNil(workspace.jsonSaveNotice)
        XCTAssertEqual(try Data(contentsOf: a), aBytes)

        // Enter edit mode on A and simulate the web editor reporting a dirty
        // draft, then switch to B.
        workspace.select(a)
        XCTAssertEqual(workspace.documentKind, .markdown)
        let aID = workspace.documentID?.payloadString
        XCTAssertNotNil(aID)
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        workspace.handleMDEditorState(documentID: aID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)

        workspace.select(b)
        XCTAssertEqual(workspace.selection?.lastPathComponent, "b.md")
        XCTAssertEqual(workspace.markdown, "# B\n")

        // Native editing state fully reset.
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertFalse(workspace.markdownEditDirty)
        // The dirty discard is surfaced, not silent.
        XCTAssertEqual(workspace.jsonSaveNotice, "有未儲存變更已丟棄。")

        // Nothing was written: A's bytes on disk are unchanged.
        XCTAssertEqual(try Data(contentsOf: a), aBytes)
    }

    @MainActor
    func testOpenFolderDiscardsInprogressMDEdit() async throws {
        // P2 (mirrors C13(a)): opening another folder while a file is in
        // markdown edit mode with a dirty draft abandons the edit: the native
        // editing state resets, the new folder's content loads, and nothing is
        // written — the previous file's bytes on disk stay unchanged.
        let a = try write("a.md", "# A\n")
        let aBytes = try Data(contentsOf: a)
        let note = try write("other/note.md", "note")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // Enter edit mode on A and simulate the web editor reporting a dirty
        // draft.
        workspace.select(a)
        XCTAssertEqual(workspace.documentKind, .markdown)
        let aID = workspace.documentID?.payloadString
        XCTAssertNotNil(aID)
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        workspace.handleMDEditorState(documentID: aID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)

        // Open another folder: the in-progress edit on A is discarded and the
        // new folder's file loads.
        workspace.open(folder: root.appendingPathComponent("other"))
        try await waitForScan(workspace)
        XCTAssertEqual(workspace.rootURL?.lastPathComponent, "other")
        XCTAssertEqual(workspace.selection?.lastPathComponent, "note.md")
        XCTAssertEqual(workspace.markdown, "note")

        // Native editing state fully reset.
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertFalse(workspace.markdownEditDirty)
        // The dirty discard is surfaced, and the notice survives the whole
        // switch — it is still present after the post-scan auto-selection of
        // the new folder's file.
        XCTAssertEqual(workspace.jsonSaveNotice, "有未儲存變更已丟棄。")

        // Nothing was written: A's bytes on disk are unchanged.
        XCTAssertEqual(try Data(contentsOf: a), aBytes)
    }

    @MainActor
    func testSubmitPastedJSONDiscardsInprogressMDEdit() async throws {
        // P2 (mirrors C13(b)): submitting a new pasted JSON document while a
        // file is in markdown edit mode with a dirty draft abandons the edit:
        // the native editing state resets, the pasted document becomes the
        // active one (fresh identity, in-memory only), and nothing is written.
        let a = try write("a.md", "# A\n")
        let aBytes = try Data(contentsOf: a)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // Enter edit mode on A and simulate the web editor reporting a dirty
        // draft.
        workspace.select(a)
        let aID = workspace.documentID?.payloadString
        XCTAssertNotNil(aID)
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        workspace.handleMDEditorState(documentID: aID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)

        // Submit a new pasted document: the in-progress edit on A is discarded.
        workspace.submitPastedJSON("{\"p\":1}")

        // Native editing state fully reset; the dirty discard is surfaced.
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertFalse(workspace.markdownEditDirty)
        XCTAssertEqual(workspace.jsonSaveNotice, "有未儲存變更已丟棄。")

        // The pasted document is now the active one, served from memory under a
        // fresh identity, without touching the file selection or recents.
        XCTAssertTrue(workspace.isPastedSelected)
        XCTAssertNil(workspace.selection)
        XCTAssertEqual(workspace.documentKind, .json)
        XCTAssertEqual(workspace.markdown, "{\"p\":1}")
        switch workspace.documentID {
        case .pasted: break
        default: XCTFail("Expected the pasted document identity")
        }

        // Nothing was written: A's bytes on disk are unchanged.
        XCTAssertEqual(try Data(contentsOf: a), aBytes)
    }

    @MainActor
    func testSelectPastedJSONDiscardsInprogressMDEdit() async throws {
        // P2 (mirrors C13(c)): re-selecting the window's most recent pasted
        // document while a file is in markdown edit mode with a dirty draft
        // abandons the edit: the native editing state resets, the pasted
        // document becomes active again (keeping its identity), and nothing is
        // written.
        let a = try write("a.md", "# A\n")
        let aBytes = try Data(contentsOf: a)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)

        // A pasted document exists in this window first, so re-selecting it is
        // valid.
        workspace.submitPastedJSON("{\"p\":1}")
        let pasteID = workspace.documentID
        XCTAssertNotNil(pasteID)

        // Switch back to A and enter edit mode with a dirty draft.
        workspace.select(a)
        XCTAssertFalse(workspace.isPastedSelected)
        let aID = workspace.documentID?.payloadString
        XCTAssertNotNil(aID)
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        workspace.handleMDEditorState(documentID: aID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)

        // Re-select the pasted document: the in-progress edit on A is discarded.
        workspace.selectPastedJSON()

        // Native editing state fully reset; the dirty discard is surfaced.
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertFalse(workspace.markdownEditDirty)
        XCTAssertEqual(workspace.jsonSaveNotice, "有未儲存變更已丟棄。")

        // The pasted document is active again with its original identity kept.
        XCTAssertTrue(workspace.isPastedSelected)
        XCTAssertNil(workspace.selection)
        XCTAssertEqual(workspace.documentID, pasteID)
        XCTAssertEqual(workspace.markdown, "{\"p\":1}")

        // Nothing was written: A's bytes on disk are unchanged.
        XCTAssertEqual(try Data(contentsOf: a), aBytes)
    }

    @MainActor
    func testFileSystemEventDoesNotReloadDuringMDEditing() async throws {
        // P2 (mirrors C14): while the selected file is in markdown edit mode,
        // a folder-watch event for that file must not reload its content: the
        // in-memory markdown stays the editor baseline (what was on disk when
        // editing started), so an external write cannot clobber the baseline
        // the editor compares against. The debounced tree rescan still runs
        // while editing so the sidebar stays fresh.
        let original = "# A\n"
        let doc = try write("notes.md", original)
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(doc)
        XCTAssertEqual(workspace.documentKind, .markdown)
        XCTAssertEqual(workspace.markdown, original)

        // Control (not editing): the same event path reloads the selected file,
        // proving the event path exercised below is real and not vacuous.
        let firstExternal = "# A\nexternal-1\n"
        try Data(firstExternal.utf8).write(to: doc)
        let controlVersion = workspace.renderVersion
        workspace.handleFileSystemEvents([doc.path])
        XCTAssertEqual(workspace.markdown, firstExternal)
        XCTAssertGreaterThan(workspace.renderVersion, controlVersion)

        // Enter edit mode; the reloaded content is now the editor baseline.
        let payloadID = workspace.documentID?.payloadString
        XCTAssertNotNil(payloadID)
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        workspace.handleMDEditorState(documentID: payloadID, dirty: true)
        XCTAssertTrue(workspace.markdownEditDirty)
        let baseline = workspace.markdown
        let versionAtEditStart = workspace.renderVersion

        // An external actor rewrites the file while editing.
        let secondExternal = "# A\nexternal-2\n"
        try Data(secondExternal.utf8).write(to: doc)
        XCTAssertEqual(try Data(contentsOf: doc), Data(secondExternal.utf8))

        // The folder-watch event fires for the selected file — the exact entry
        // point FolderWatcher's FSEvents callback uses. While editing, the
        // content must not be reloaded.
        workspace.handleFileSystemEvents([doc.path])

        // Baseline markdown intact: not replaced by the external content, no
        // reload happened (renderVersion unchanged), no load error, and the
        // editing session is unchanged.
        XCTAssertEqual(workspace.markdown, baseline)
        XCTAssertEqual(workspace.renderVersion, versionAtEditStart)
        XCTAssertNil(workspace.loadError)
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertTrue(workspace.markdownEditDirty)
        // The external write is real and stays on disk.
        XCTAssertEqual(try Data(contentsOf: doc), Data(secondExternal.utf8))

        // The tree rescan path still runs while editing (the sidebar stays
        // fresh): a file created during editing appears after the debounced
        // rescan. The rescan must not end the edit or reload the baseline.
        _ = try write("new-during-edit.md", "fresh")
        for _ in 0..<150 {
            if workspace.allFiles.contains(where: { $0.lastPathComponent == "new-during-edit.md" }) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(workspace.allFiles.contains(where: { $0.lastPathComponent == "new-during-edit.md" }))
        XCTAssertEqual(workspace.selection?.lastPathComponent, "notes.md")
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertTrue(workspace.markdownEditDirty)
        XCTAssertEqual(workspace.markdown, baseline)
    }

    @MainActor
    func testEOLNormalizationPureFunction() throws {
        // P4: normalizeEOL is a pure function: it converts every newline in
        // the text to the target style, replacing the longer sequence first so
        // a CRLF→CRLF pass is a byte-for-byte no-op and an LF→CRLF pass does
        // not double-convert. Lone CR (neither \r\n nor \n) is out of scope
        // and stays untouched.
        XCTAssertEqual(Workspace.normalizeEOL(Data("a\nb\n".utf8), to: "\n"), Data("a\nb\n".utf8))
        XCTAssertEqual(Workspace.normalizeEOL(Data("a\r\nb\r\n".utf8), to: "\n"), Data("a\nb\n".utf8))
        XCTAssertEqual(Workspace.normalizeEOL(Data("a\nb".utf8), to: "\r\n"), Data("a\r\nb".utf8))
        XCTAssertEqual(Workspace.normalizeEOL(Data("a\r\nb".utf8), to: "\r\n"), Data("a\r\nb".utf8))
        XCTAssertEqual(Workspace.normalizeEOL(Data("a\r\nb\nc".utf8), to: "\r\n"), Data("a\r\nb\r\nc".utf8))
        XCTAssertEqual(Workspace.normalizeEOL(Data("a\r\nb\nc".utf8), to: "\n"), Data("a\nb\nc".utf8))
        XCTAssertEqual(Workspace.normalizeEOL(Data("a\rb".utf8), to: "\r\n"), Data("a\rb".utf8))
        XCTAssertEqual(Workspace.normalizeEOL(Data("a\rb".utf8), to: "\n"), Data("a\rb".utf8))
        XCTAssertEqual(Workspace.normalizeEOL(Data(), to: "\r\n"), Data())
    }

    @MainActor
    func testMDSaveNormalizesEOLToDominantStyle() async throws {
        // P4 (integration): the edited text is normalized to the file's
        // dominant EOL before the write — a CRLF file whose edit introduced
        // LF line endings is written back CRLF; an LF file stays LF.
        let crlfDoc = try write("crlf.md", "line1\r\nline2\r\n")
        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitForScan(workspace)
        workspace.select(crlfDoc)
        XCTAssertEqual(workspace.markdown, "line1\r\nline2\r\n")
        XCTAssertTrue(workspace.canEditMarkdown)
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertEqual(workspace.markdownEOL, "\r\n")
        let payloadID = workspace.documentID?.payloadString
        workspace.handleMDEditorState(documentID: payloadID, dirty: true)
        workspace.requestMDSave()
        workspace.handleMDSaveResult(requestID: workspace.mdSaveCommand?.id.uuidString, documentID: payloadID, ok: true, text: "line1\nline2\n")
        XCTAssertEqual(try Data(contentsOf: crlfDoc), Data("line1\r\nline2\r\n".utf8))
        XCTAssertFalse(workspace.markdownEditing)
        XCTAssertEqual(workspace.jsonSaveNotice, "已儲存 crlf.md。")

        // LF file: stays LF.
        let lfDoc = try write("lf.md", "line1\nline2\n")
        workspace.select(lfDoc)
        workspace.requestMDEditStart()
        XCTAssertTrue(workspace.markdownEditing)
        XCTAssertEqual(workspace.markdownEOL, "\n")
        let lfID = workspace.documentID?.payloadString
        workspace.handleMDEditorState(documentID: lfID, dirty: true)
        workspace.requestMDSave()
        workspace.handleMDSaveResult(requestID: workspace.mdSaveCommand?.id.uuidString, documentID: lfID, ok: true, text: "line1\nline2\n")
        XCTAssertEqual(try Data(contentsOf: lfDoc), Data("line1\nline2\n".utf8))
        XCTAssertFalse(workspace.markdownEditing)
    }

}

/// A deterministic error with a locale-independent message, so the save-failure
/// notice it produces can be asserted exactly.
private struct DeterministicWriteError: LocalizedError {
    var errorDescription: String? { "test-write-failure" }
}

/// Test seam for `Workspace.writeJSONData`'s `writer:` parameter (plan D3): records
/// each write attempt (bytes and destination) and throws the configured error without
/// touching the file system, so the save-failure path is testable deterministically
/// without relying on unstable permission states.
private final class FailingJSONWriter: Workspace.JSONWriting {
    let error: Error
    private(set) var attempts = 0
    private(set) var data: Data?
    private(set) var url: URL?

    init(error: Error) {
        self.error = error
    }

    func write(_ data: Data, to url: URL) throws {
        attempts += 1
        self.data = data
        self.url = url
        throw error
    }
}

/// Test seam for `Workspace.currentContentDigest`'s `reader:` parameter: serves
/// `bytes` across successive reads; when exhausted it either reports EOF (empty
/// read) or throws (simulating a mid-read I/O error after a partial read).
private final class ScriptedSourceReader: Workspace.JSONSourceReading {
    private let bytes: [UInt8]
    private var position = 0
    private let errorWhenExhausted: Bool

    init(serving bytes: [UInt8], errorWhenExhausted: Bool) {
        self.bytes = bytes
        self.errorWhenExhausted = errorWhenExhausted
    }

    func read(upTo count: Int) throws -> Data {
        guard position < bytes.count else {
            if errorWhenExhausted { throw CocoaError(.fileReadUnknown) }
            return Data()
        }
        let end = min(position + count, bytes.count)
        defer { position = end }
        return Data(bytes[position..<end])
    }

    func close() {}
}
