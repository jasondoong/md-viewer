import AppKit
import CryptoKit
import Observation
import SwiftUI

/// All state for one window: the opened folder, its markdown tree, and the current file.
@MainActor
@Observable
final class Workspace {
    // Folder + tree
    private(set) var rootURL: URL?
    private(set) var tree: [FileNode] = []
    private(set) var allFiles: [URL] = []
    private(set) var isScanning = false

    // Current document
    var selection: URL? {
        didSet {
            guard selection != oldValue else { return }
            // Selecting a file ends any active pasted-document selection.
            if selection != nil { isPastedSelected = false }
            // Switching documents abandons any in-progress JSON or Markdown edit.
            endJSONEditing()
            endMarkdownEditing()
            loadSelection()
        }
    }
    private(set) var markdown = ""
    /// Bumped every time the content is (re)loaded so the web view knows to re-render.
    private(set) var renderVersion = 0
    private(set) var loadError: String?
    /// Set only when the current JSON selection exceeds the size limit and the full
    /// content was not read; `nil` otherwise.
    private(set) var jsonSizeLimitExceeded: JSONSizeLimitInfo?

    // Pasted document: an in-memory JSON document with no file location, kept
    // separately per window. A new submission replaces it and gets a fresh identity;
    // re-selecting the same item keeps that identity. It is not persisted and does not
    // touch recent files. `selection` stays `nil` while a paste is active (no fake path).
    private(set) var pastedText: String?
    private(set) var pastedID: UUID?
    /// Whether the current document is the pasted one rather than a file.
    private(set) var isPastedSelected = false

    /// Reset any in-progress JSON edit when the active document changes. The web layer
    /// tears the live editor down on the next (non-edit) render, discarding in-progress
    /// text for the old identity. A command is not sent because the new document's
    /// identity/version already makes any stale edit command inert.
    ///
    /// E2 (option a): the implicit discard surfaces a transient notice, but only when
    /// the discarded edit had unsaved (dirty) changes; a pristine edit shows none, and
    /// an older notice is still cleared in that case. Normal window close (⌘W) keeps
    /// its system behavior and is not intercepted here. Explicit user actions keep
    /// their own notices: cancel clears the notice, and a save result sets its own
    /// success/failure notice — neither goes through this path.
    private func endJSONEditing() {
        pendingJSONSaveID = nil
        guard jsonEditing || jsonEditDirty else { return }
        jsonSaveNotice = jsonEditDirty ? "有未儲存變更已丟棄。" : nil
        jsonEditing = false
        jsonEditDirty = false
        jsonEditValid = true
        // The live editor is gone, so its reported syntax error no longer applies
        // (documented nil when not editing); a stale error would otherwise leak
        // into the next document.
        jsonEditorError = nil
        jsonEditBaseline = nil
    }

    /// Reset any in-progress Markdown edit when the active document changes, a new
    /// folder is opened, or a JSON paste is submitted. Mirrors `endJSONEditing`:
    /// discards dirty state, fires a transient notice only when the edit was
    /// dirty, and clears the baseline. Does not fire an `editing:false` command
    /// because the new document's identity/version already makes stale commands inert.
    private func endMarkdownEditing() {
        pendingMDSaveID = nil
        guard markdownEditing || markdownEditDirty else { return }
        jsonSaveNotice = markdownEditDirty ? "有未儲存變更已丟棄。" : nil
        markdownEditing = false
        markdownEditDirty = false
        jsonSaveNotice = jsonSaveNotice // transient notice already set above
        markdownEditBaseline = nil
    }

    /// The kind of the current document, derived from the selection's extension.
    /// Mermaid (`.mmd`) is previewed as Markdown, so it reports `.markdown`.
    enum DocumentKind: Equatable {
        case markdown
        case json
    }

    /// A stable identity for the current document, deliberately kept separate from
    /// `renderVersion`. The path is the selection's standardized path, which preserves the
    /// symlink location the user selected rather than resolving it.
    enum DocumentID: Hashable {
        case file(path: String)
        case pasted(UUID)

        /// The identity string sent to the web layer. A file document encodes as
        /// "file:" + the standardized selection path; a pasted document encodes as
        /// "paste:" + a UUID. This is the identity the web layer uses to decide when to
        /// reset the scroll position (on an identity change) versus keep the position
        /// (same identity, content re-rendered).
        var payloadString: String {
            switch self {
            case let .file(path):
                return "file:" + path
            case let .pasted(id):
                return "paste:" + id.uuidString
            }
        }
    }

    /// When the current selection is a JSON file that exceeds `FileScanner.jsonSizeLimit`,
    /// this holds the actual size and the limit so the UI can display them. `nil`
    /// otherwise (including Markdown and JSON that is within the limit).
    struct JSONSizeLimitInfo: Equatable {
        let actualSize: Int
        let limit: Int

        /// A human-readable "actual / limit" pair, e.g. "50.0 MiB / 50.0 MiB". Uses a
        /// deterministic 1024-based formatter so the size/limit shown in the UI are stable
        /// (and testable) regardless of locale.
        var sizeSummary: String {
            "\(ByteFormat.humanReadableBytes(actualSize)) / \(ByteFormat.humanReadableBytes(limit))"
        }

        /// The full prompt shown when a JSON file is too large to read. It states both the
        /// actual size and the limit so the user can tell an oversized file apart from a
        /// generic read error (which goes through `loadError` instead).
        var message: String {
            "JSON 檔案過大（\(sizeSummary)；\(actualSize) / \(limit) 位元組），超過上限，為避免載入超大檔案未讀取全文。"
        }
    }

    /// The kind of the current selection. `nil` when nothing is selected; even when the
    /// selected file fails to load, this still reflects the selection.
    var documentKind: DocumentKind? {
        if isPastedSelected { return .json }
        guard let selection else { return nil }
        return FileScanner.isJSON(selection) ? .json : .markdown
    }

    /// The identity of the current document, separate from `renderVersion`. `nil` when
    /// nothing is selected; still present when the selected file fails to load.
    var documentID: DocumentID? {
        if isPastedSelected {
            guard let pastedID else { return nil }
            return .pasted(pastedID)
        }
        guard let selection else { return nil }
        return .file(path: selection.standardizedFileURL.path)
    }

    // JSON tree expand/collapse command state
    struct JSONTreeCommand: Equatable, Identifiable {
        let id: UUID
        let documentID: DocumentID?
        let renderVersion: Int
        let expanded: Bool
    }
    private(set) var jsonTreeCommand: JSONTreeCommand? = nil

    func requestJSONTreeExpandAll() {
        jsonTreeCommand = JSONTreeCommand(id: UUID(), documentID: documentID, renderVersion: renderVersion, expanded: true)
    }

    func requestJSONTreeCollapseAll() {
        jsonTreeCommand = JSONTreeCommand(id: UUID(), documentID: documentID, renderVersion: renderVersion, expanded: false)
    }

    // MARK: - JSON edit / save

    /// Maximum UTF-8 byte length that may be edited in-memory and sent to the save
    /// bridge. A document larger than this is not offered for editing (a textarea
    /// over an unbounded payload would be unresponsive and the bridge would carry an
    /// unbounded string). Matches the paste input limit.
    static let editorTextLimit = 5 * 1024 * 1024

    // Whether the current JSON document is in edit mode, plus the validity/dirtiness
    // the web editor reports so the menu can enable or disable Save. These track the
    // live editor only and reset on a non-JSON selection or an edit-mode exit.
    private(set) var jsonEditing = false
    private(set) var jsonEditDirty = false
    private(set) var jsonEditValid = true
    /// The current JSON syntax error reported by the live editor (when invalid), shown
    /// in the editor; `nil` when valid or not editing.
    private(set) var jsonEditorError: String?
    /// Last save outcome shown transiently to the user (success or a refusal/error).
    private(set) var jsonSaveNotice: String?

    /// A snapshot of the source file of the current JSON edit, captured when edit
    /// mode starts, so a later save can detect external changes made while the
    /// editor was open (plan D1; the pre-save comparison is a separate step).
    ///
    /// The content digest is the authoritative field: an external rewrite can
    /// preserve both the size and the modification date (especially on
    /// coarse-resolution filesystems), but not the content hash. Size and
    /// modification date are kept as cheap, inspectable pre-filters.
    struct JSONEditBaseline: Equatable {
        /// The symlink-resolved path of the source file — the same resolution the
        /// JSON read and save paths use — so the later comparison targets the exact
        /// file that was read.
        let resolvedPath: String
        /// The file size at edit start, when the file's metadata could be read.
        let size: Int?
        /// The file modification date at edit start, when the metadata could be read.
        let modificationDate: Date?
        /// SHA-256 of the content the editor started from — the loaded document
        /// text, not a fresh read. Deriving it from already-loaded text means
        /// capturing the baseline performs no additional file reads and does not
        /// expand the read boundary; the editor's initial text is exactly this.
        let contentDigest: Data
    }
    /// The source-file baseline for the current JSON edit. `nil` while not editing,
    /// for pasted documents (no source file to drift from), and when the resolved
    /// source file sits outside the opened folder at edit start: the capture then
    /// fails closed without reading the external target's metadata, and a later
    /// pre-save check sees an unavailable baseline.
    private(set) var jsonEditBaseline: JSONEditBaseline?

    /// A one-shot request to toggle edit mode in the web layer. Dispatched like
    /// `jsonTreeCommand`, gated on the current document identity and render version so
    /// it cannot act on a stale document.
    struct JSONEditCommand: Equatable, Identifiable {
        let id: UUID
        let documentID: DocumentID?
        let renderVersion: Int
        let editing: Bool
    }
    private(set) var jsonEditCommand: JSONEditCommand? = nil

    /// A one-shot request to validate the live editor and write its content. The web
    /// layer validates first and reports the result (and full text when valid) back
    /// through the `jsonEditor` message handler; native performs the file write.
    struct JSONSaveCommand: Equatable, Identifiable {
        let id: UUID
        let documentID: DocumentID?
        let renderVersion: Int
    }
    private(set) var jsonSaveCommand: JSONSaveCommand? = nil
    private var pendingJSONSaveID: UUID?

    /// The user-chosen destination for saving a pasted document. When set (e.g. by a
    /// test) it is called — on the main actor — with the default file name and returns
    /// the chosen URL and whether the user cancelled; when `nil` the default
    /// `NSSavePanel` is shown (on the main thread), preserving the original modal
    /// behavior.
    @ObservationIgnored var jsonSavePanelHandler: ((String) -> (url: URL?, cancelled: Bool))?

    /// The writer used for file-document JSON saves (plan D3). When set (e.g. by a
    /// test) it performs the write instead of the default; when `nil` the atomic
    /// write is used, preserving the original behavior. It only replaces how the
    /// bytes are written — the destination is the same already-resolved, within-root
    /// URL the atomic write would use, so it does not expand the write boundary.
    @ObservationIgnored var jsonWriter: JSONWriting?

    /// Whether the current document can enter edit mode: it must be JSON, must have
    /// been read (an oversized file's content was not read), and its text must be
    /// within the editable limit.
    var canEditJSON: Bool {
        guard documentKind == .json, jsonSizeLimitExceeded == nil else { return false }
        return markdown.utf8.count <= Self.editorTextLimit
    }

    // MARK: - Markdown edit

    /// Whether the current Markdown document is in edit mode, plus the dirtiness
    /// the web editor reports so the menu can enable or disable Save.
    private(set) var markdownEditing = false
    private(set) var markdownEditDirty = false

    /// A snapshot of the source file of the current Markdown edit.
    private(set) var markdownEditBaseline: JSONEditBaseline?
    /// The dominant line-ending style at edit start ("\r\n" or "\n").
    private(set) var markdownEOL: String = "\n"

    struct MDEditCommand: Equatable, Identifiable {
        let id: UUID
        let documentID: DocumentID?
        let renderVersion: Int
        let editing: Bool
    }
    private(set) var mdEditCommand: MDEditCommand? = nil

    struct MDSaveCommand: Equatable, Identifiable {
        let id: UUID
        let documentID: DocumentID?
        let renderVersion: Int
    }
    private(set) var mdSaveCommand: MDSaveCommand? = nil
    private var pendingMDSaveID: UUID?

    /// Whether the current document can enter Markdown edit mode.
    var canEditMarkdown: Bool {
        guard let selection, let kind = documentKind, kind == .markdown,
              loadError == nil else { return false }
        guard !FileScanner.mermaidExtensions.contains(selection.pathExtension.lowercased()) else { return false }
        return markdown.utf8.count <= Self.editorTextLimit
    }

    func requestMDEditStart() {
        guard canEditMarkdown, !markdownEditing else { return }
        markdownEditBaseline = captureMDEditBaseline()
        markdownEOL = detectDominantEOL(from: markdown)
        markdownEditing = true
        jsonSaveNotice = nil
        mdEditCommand = MDEditCommand(id: UUID(), documentID: documentID, renderVersion: renderVersion, editing: true)
    }

    private func captureMDEditBaseline() -> JSONEditBaseline? {
        guard !isPastedSelected, let selection else { return nil }
        let resolved = selection.resolvingSymlinksInPath()
        guard let root = rootURL,
              isDescendant(resolved.path, of: root.resolvingSymlinksInPath().path) else { return nil }
        let keys: Set<URLResourceKey> = [.totalFileSizeKey, .contentModificationDateKey]
        let values = try? resolved.resourceValues(forKeys: keys)
        return JSONEditBaseline(
            resolvedPath: resolved.path,
            size: values?.totalFileSize,
            modificationDate: values?.contentModificationDate,
            contentDigest: Data(SHA256.hash(data: Data(markdown.utf8)))
        )
    }

    func requestMDEditCancel() {
        guard markdownEditing else { return }
        pendingMDSaveID = nil
        markdownEditing = false
        markdownEditDirty = false
        jsonSaveNotice = nil
        markdownEditBaseline = nil
        mdEditCommand = MDEditCommand(id: UUID(), documentID: documentID, renderVersion: renderVersion, editing: false)
    }

    func requestMDSave() {
        guard markdownEditing, markdownEditDirty else { return }
        mdSaveCommand = MDSaveCommand(id: UUID(), documentID: documentID, renderVersion: renderVersion)
        pendingMDSaveID = mdSaveCommand?.id
    }

    func handleMDEditorState(documentID payloadID: String?, dirty: Bool) {
        guard let current = documentID, payloadID == current.payloadString else { return }
        markdownEditDirty = dirty
    }

    func handleMDSaveResult(requestID: String?, documentID payloadID: String?, ok: Bool, text: String?) {
        guard markdownEditing, let currentDocument = documentID, let pending = pendingMDSaveID,
              requestID == pending.uuidString,
              let command = mdSaveCommand, command.id == pending,
              command.documentID == currentDocument, command.renderVersion == renderVersion,
              payloadID == currentDocument.payloadString else { return }
        pendingMDSaveID = nil
        // If the web editor reported failure (ok:false), consume the command.
        // If the web reported success but native save fails later, keep the
        // command so the user can retry.
        guard let text else {
            mdSaveCommand = nil
            jsonSaveNotice = "無法儲存：Markdown 編輯器回報儲存失敗。"
            return
        }
        saveMarkdown(text: text)
    }

    private func saveMarkdown(text: String) {
        let data = Data(text.utf8)
        guard data.count <= Self.editorTextLimit else {
            jsonSaveNotice = "無法儲存：內容過大（\(data.count) 位元組），未儲存。"
            return
        }
        let normalized = Self.normalizeEOL(data, to: markdownEOL)
        guard let selection else {
            jsonSaveNotice = "沒有可存取的檔案。"
            return
        }
        let resolved = selection.resolvingSymlinksInPath()
        guard let root = rootURL else {
            jsonSaveNotice = "尚未開啟資料夾。"
            return
        }
        guard isDescendant(resolved.path, of: root.resolvingSymlinksInPath().path) else {
            jsonSaveNotice = "已拒絕儲存：目標位於目前資料夾外。"
            return
        }
        switch verifySourceBeforeWrite(resolved: resolved) {
        case .unchanged:
            break
        case .noBaseline:
            jsonSaveNotice = "無法驗證檔案在編輯期間未被外部修改，已取消儲存。"
            return
        case .externallyChanged:
            jsonSaveNotice = "檔案在編輯期間被外部修改，已取消儲存。"
            return
        }
        do {
            try Workspace.writeJSONData(normalized, to: resolved, writer: jsonWriter)
            markdownEditing = false
            markdownEditDirty = false
            mdSaveCommand = nil
            markdownEditBaseline = nil
            loadContent(of: selection)
            jsonSaveNotice = "已儲存 \(resolved.lastPathComponent)。"
            mdEditCommand = MDEditCommand(id: UUID(), documentID: documentID, renderVersion: renderVersion, editing: false)
        } catch {
            jsonSaveNotice = "儲存失敗：\(error.localizedDescription)"
        }
    }

    private func detectDominantEOL(from text: String) -> String {
        let crlfCount = text.components(separatedBy: "\r\n").count - 1
        let lfOnlyCount = text.components(separatedBy: "\n").count - 1 - crlfCount
        let total = crlfCount + lfOnlyCount
        if total == 0 { return "\n" }
        if crlfCount > lfOnlyCount { return "\r\n" }
        return "\n"
    }

    /// Normalize line endings in `data` to the target style `target`.
    /// Converts CRLF→LF, then LFs→target; bare CRs are preserved as-is.
    static func normalizeEOL(_ data: Data, to target: String) -> Data {
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        // Step 1: CRLF → LF (normalizes CRLF to LF)
        var normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        // Step 2: LF → target (converts remaining LFs to target)
        normalized = normalized.replacingOccurrences(of: "\n", with: target)
        // Bare CRs are preserved as-is.
        return Data(normalized.utf8)
    }

    func requestJSONEditStart() {
        guard canEditJSON, !jsonEditing else { return }
        // Record the source-file baseline for later external-change detection.
        // Pasted documents have no source file, so their baseline stays nil.
        jsonEditBaseline = captureJSONEditBaseline()
        jsonEditing = true
        jsonSaveNotice = nil
        jsonEditCommand = JSONEditCommand(id: UUID(), documentID: documentID, renderVersion: renderVersion, editing: true)
    }

    /// Capture the source-file baseline for a new JSON edit. File documents get a
    /// baseline only while their symlink-resolved source stays inside the opened
    /// folder: the digest is derived from the already-loaded text (no new file
    /// reads, so no read boundary is expanded and no read can fail). The metadata
    /// fields degrade to `nil` when the file's attributes cannot be read (e.g. the
    /// file was removed between selection and edit start) instead of aborting the
    /// edit. Returns `nil` — failing closed without touching the target — when no
    /// folder is open or the resolved source escapes the opened folder (e.g. the
    /// file was replaced by an escaping symlink after load): reading that target's
    /// metadata would expand access outside root. Pasted documents return `nil`.
    private func captureJSONEditBaseline() -> JSONEditBaseline? {
        guard !isPastedSelected, let selection else { return nil }
        let resolved = selection.resolvingSymlinksInPath()
        // Boundary guard, mirroring the JSON read and save paths: if the resolved
        // source no longer sits inside the opened folder, do not read its metadata.
        guard let root = rootURL,
              isDescendant(resolved.path, of: root.resolvingSymlinksInPath().path) else { return nil }
        let keys: Set<URLResourceKey> = [.totalFileSizeKey, .contentModificationDateKey]
        let values = try? resolved.resourceValues(forKeys: keys)
        return JSONEditBaseline(
            resolvedPath: resolved.path,
            size: values?.totalFileSize,
            modificationDate: values?.contentModificationDate,
            contentDigest: Data(SHA256.hash(data: Data(markdown.utf8)))
        )
    }

    /// Leave edit mode and discard in-progress edits without writing anything.
    func requestJSONEditCancel() {
        guard jsonEditing else { return }
        pendingJSONSaveID = nil
        jsonEditing = false
        jsonEditDirty = false
        jsonEditValid = true
        jsonSaveNotice = nil
        jsonEditBaseline = nil
        jsonEditCommand = JSONEditCommand(id: UUID(), documentID: documentID, renderVersion: renderVersion, editing: false)
    }

    /// Save the live editor's content. Proceeds only while the editor is active,
    /// dirty and valid — the same condition that enables "Save JSON…" in the JSON
    /// menu (MDPreviewApp.swift), which shows Save only while editing. This keeps
    /// the guard and the menu in lock-step (C6).
    func requestJSONSave() {
        guard jsonEditing, jsonEditDirty, jsonEditValid else { return }
        jsonSaveCommand = JSONSaveCommand(id: UUID(), documentID: documentID, renderVersion: renderVersion)
        pendingJSONSaveID = jsonSaveCommand?.id
    }

    /// Dismiss the transient save-notice banner. The notice is otherwise cleared on
    /// the next edit action (start / cancel / save / document switch).
    func dismissJSONSaveNotice() {
        jsonSaveNotice = nil
    }

    // MARK: - JSON editor bridge callbacks

    /// Called from the web layer when the editor's state changes. Only the current
    /// document's reports are applied so a stale async report cannot move the menu.
    func handleJSONEditorState(documentID payloadID: String?, dirty: Bool, valid: Bool, error: String?) {
        guard let current = documentID, payloadID == current.payloadString else { return }
        jsonEditDirty = dirty
        jsonEditValid = valid
        jsonEditorError = (error ?? "").isEmpty ? nil : error
    }

    /// Called from the web layer after `requestSave` validation. On success the text
    /// is written (to the source file for a file document, or a user-chosen path for a
    /// pasted document); on failure the notice is surfaced and the editor is left open.
    func handleJSONSaveResult(requestID: String?, documentID payloadID: String?, ok: Bool, text: String?, error: String?) {
        guard jsonEditing, let currentDocument = documentID, let pending = pendingJSONSaveID,
              requestID == pending.uuidString,
              let command = jsonSaveCommand, command.id == pending,
              command.documentID == currentDocument, command.renderVersion == renderVersion,
              payloadID == currentDocument.payloadString else { return }
        pendingJSONSaveID = nil
        guard ok, let text else {
            jsonSaveNotice = "無法儲存：" + (error ?? "JSON 無效。")
            return
        }
        saveJSON(text: text)
    }

    /// Write validated edited JSON. The bridge result's text is re-validated here
    /// before any write (treated as untrusted, see below). For a file document the
    /// write is confined to the exact resolved path that was read (the same
    /// symlink-resolved, within-root check the read path uses), so it never escapes
    /// the opened folder. A pasted document has no file location, so it is written
    /// only to a user-chosen path and never auto-persisted or added to recents.
    /// Both branches are atomic.
    private func saveJSON(text: String) {
        let data = Data(text.utf8)
        // Native re-validation of the bridge result (security fix, part 1): the web
        // editor validates before posting, but a forged or stale ok:true result must
        // not be able to write text the editor could not have produced. Reject before
        // any write — (1) text beyond the editor text limit, and (2) text that is not
        // valid JSON — showing a notice and preserving the editing session (dirty/
        // valid state, baseline, and the pending save command) so the user can retry,
        // exactly like a failed save result. The web editor's own validation accepts
        // scalar fragments (JSON.parse of a lone value succeeds), so this check must
        // use fragment-allowing parsing or legitimate fragment saves would be
        // refused here. Size is checked first so an oversized payload is never parsed.
        guard data.count <= Self.editorTextLimit else {
            jsonSaveNotice = "無法儲存：內容過大（\(data.count) 位元組），未儲存。"
            return
        }
        guard (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil else {
            jsonSaveNotice = "無法儲存：內容不是有效的 JSON。"
            return
        }
        if isPastedSelected {
            writePastedJSON(data: data, text: text)
            return
        }
        guard let selection else {
            jsonSaveNotice = "沒有可存取的檔案。"
            return
        }
        let resolved = selection.resolvingSymlinksInPath()
        guard let root = rootURL else {
            jsonSaveNotice = "尚未開啟資料夾。"
            return
        }
        // Re-assert the read-path boundary: resolve symlinks and require the target to
        // sit inside the opened folder. This is a single path-prefix check, not a
        // complete security boundary (see AGENTS.md); it prevents writing outside root
        // via a symlinked selection.
        guard isDescendant(resolved.path, of: root.resolvingSymlinksInPath().path) else {
            jsonSaveNotice = "已拒絕儲存：目標位於目前資料夾外。"
            return
        }
        // D2: before writing, prove the source is exactly the file the editor started
        // from: the edit-start baseline must exist, the symlink-resolved path must be
        // unchanged, and a fresh — bounded — read of the current on-disk content must
        // digest to the baseline digest. An external rewrite (even a same-size rewrite
        // with the mtime restored), a missing or unreadable file, growth beyond the
        // editor limit, or a changed resolved path all refuse the save; the order is
        // compare → write → reload → clear baseline, so a just-written save can never
        // be misread as drift. The editing session and the baseline are preserved on
        // refusal so the user can retry or cancel.
        switch verifySourceBeforeWrite(resolved: resolved) {
        case .unchanged:
            break
        case .noBaseline:
            jsonSaveNotice = "無法驗證檔案在編輯期間未被外部修改，已取消儲存。"
            return
        case .externallyChanged:
            jsonSaveNotice = "檔案在編輯期間被外部修改，已取消儲存。"
            return
        }
        do {
            try Workspace.writeJSONData(data, to: resolved, writer: jsonWriter)
            // Reload from disk so the tree reflects the saved content, then leave edit
            // mode and clear the web editor's in-progress text for this identity.
            // The baseline belongs to the edit session, so it goes with it (a failed
            // save keeps the baseline so the user can retry with the same snapshot).
            jsonEditing = false
            jsonEditDirty = false
            jsonEditValid = true
            jsonSaveCommand = nil
            jsonEditBaseline = nil
            loadContent(of: selection)
            jsonSaveNotice = "已儲存 \(resolved.lastPathComponent)。"
            jsonEditCommand = JSONEditCommand(id: UUID(), documentID: documentID, renderVersion: renderVersion, editing: false)
        } catch {
            jsonSaveNotice = "儲存失敗：\(error.localizedDescription)"
        }
    }

    /// The outcome of the pre-save source check (plan D2) that compares the current
    /// on-disk source against the edit-start baseline before any write.
    private enum SourceCheck {
        /// The source is exactly the file the editor started from.
        case unchanged
        /// No baseline was captured at edit start (e.g. the source already escaped
        /// the opened folder then), so drift cannot be verified.
        case noBaseline
        /// The source changed externally: the resolved path no longer matches the
        /// baseline, the content digest differs (covering same-size and
        /// restored-mtime rewrites), the file is missing or unreadable, or the
        /// content grew beyond the editor text limit.
        case externallyChanged
    }

    /// Compare the current on-disk source (already symlink-resolved and verified
    /// inside the opened folder by the caller) against the edit-start baseline.
    private func verifySourceBeforeWrite(resolved: URL) -> SourceCheck {
        // Check whichever editing baseline is currently active.
        let baseline: JSONEditBaseline?
        if jsonEditing {
            baseline = jsonEditBaseline
        } else {
            baseline = markdownEditBaseline
        }
        guard let bl = baseline else { return .noBaseline }
        guard bl.resolvedPath == resolved.path else { return .externallyChanged }
        guard let digest = Self.currentContentDigest(of: resolved) else { return .externallyChanged }
        return digest == bl.contentDigest ? .unchanged : .externallyChanged
    }

    /// A sequential reader over the pre-save drift check's source file (plan D2).
    /// Production reads via `FileHandleSourceReader`; the seam exists so the
    /// fail-closed path — a read error mid-way must refuse the save even when the
    /// bytes read so far digest to the baseline — is testable without forcing a
    /// real I/O error. The seam only replaces how bytes are obtained: the same
    /// already-resolved URL and the same `editorTextLimit` bound apply, so it
    /// does not expand the read boundary.
    protocol JSONSourceReading {
        /// Reads up to `count` more bytes; an empty result is EOF.
        func read(upTo count: Int) throws -> Data
        /// Releases the underlying resource.
        func close()
    }

    private struct FileHandleSourceReader: JSONSourceReading {
        private let handle: FileHandle
        init(url: URL) throws {
            handle = try FileHandle(forReadingFrom: url)
        }
        func read(upTo count: Int) throws -> Data {
            // `read(upToCount:)` returns nil at EOF and throws on an I/O error;
            // map EOF to the empty (EOF) result and propagate the error.
            (try handle.read(upToCount: count)) ?? Data()
        }
        func close() {
            try? handle.close()
        }
    }

    /// The content digest used by the pre-save drift check. Reads at most
    /// `editorTextLimit + 1` bytes of the already symlink-resolved, within-root
    /// source — the read is bounded by the same limit that bounds the editor text
    /// (the editor's initial text came from a read of at most that size), and no
    /// further path resolution happens, so the read cannot expand the symlink
    /// boundary. The bytes are decoded and re-encoded exactly the way `loadContent`
    /// produces the editor text at edit start, so an unchanged file always digests
    /// to the baseline even in the lossy-UTF-8 fallback case. Returns `nil` when
    /// the file is missing, unreadable, or not a regular file, when a read error
    /// occurs mid-way (fail closed: the bytes read before the error could
    /// coincidentally match the baseline digest, so the content cannot be
    /// verified), and when the content exceeds the editor limit (it then cannot
    /// equal the editor's text, so the save must be refused).
    static func currentContentDigest(
        of url: URL,
        reader: JSONSourceReading? = nil
    ) -> Data? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true else { return nil }
        let cap = Self.editorTextLimit + 1
        let active: JSONSourceReading
        do {
            if let reader {
                active = reader
            } else {
                active = try FileHandleSourceReader(url: url)
            }
        } catch {
            return nil
        }
        defer { active.close() }
        var data = Data()
        while data.count < cap {
            do {
                let chunk = try active.read(upTo: cap - data.count)
                if chunk.isEmpty { break }
                data.append(chunk)
            } catch {
                // A read error mid-way (as opposed to EOF) fails closed: a digest
                // of the partial read could coincidentally match the baseline and
                // wrongly pass the check, so any error means "cannot verify".
                return nil
            }
        }
        guard data.count <= Self.editorTextLimit else { return nil }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return Data(SHA256.hash(data: Data(text.utf8)))
    }

    /// Write pasted JSON to a user-chosen location (no boundary constraint: the user
    /// picks the destination). The pasted document stays in memory, untouched, and is
    /// never added to recents or persisted.
    private func writePastedJSON(data: Data, text: String) {
        let (url, cancelled) = runSavePanel(defaultName: "pasted.json")
        guard !cancelled, let url else {
            // The user cancelled: reset the editing state the same way a document
            // switch does, so the menu does not stay in "editing/dirty" with no save in
            // flight. The `editing:false` command also reclaims the web editor and
            // restores the tree, mirroring an explicit cancel.
            endJSONEditing()
            jsonEditCommand = JSONEditCommand(id: UUID(), documentID: documentID, renderVersion: renderVersion, editing: false)
            jsonSaveNotice = "未儲存（已取消）。"
            return
        }
        do {
            try Workspace.writeJSONData(data, to: url)
            // Update the in-memory pasted document to what was written, refresh the
            // preview, and leave edit mode. The document remains memory-only.
            jsonEditing = false
            jsonEditDirty = false
            jsonEditValid = true
            jsonSaveCommand = nil
            pastedText = text
            markdown = text
            jsonSaveNotice = "已存到 \(url.lastPathComponent)。"
            renderVersion += 1
            jsonEditCommand = JSONEditCommand(id: UUID(), documentID: documentID, renderVersion: renderVersion, editing: false)
        } catch {
            jsonSaveNotice = "儲存失敗：\(error.localizedDescription)"
        }
    }

    /// Run the save panel for a pasted document. Uses the injected
    /// `jsonSavePanelHandler` when one is set; otherwise the default `NSSavePanel`
    /// (a modal panel pre-filled with `defaultName`, with directory creation enabled),
    /// exactly as before the seam was introduced.
    private func runSavePanel(defaultName: String) -> (url: URL?, cancelled: Bool) {
        if let handler = jsonSavePanelHandler { return handler(defaultName) }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = defaultName
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else {
            return (url: nil, cancelled: true)
        }
        return (url: url, cancelled: false)
    }

    // UI state
    /// Expanded folders, keyed by path (URL equality is fussy about trailing slashes).
    var expanded: Set<String> = []
    var filter = ""
    var showQuickOpen = false
    /// Whether this window's "Paste JSON" input sheet is presented. Held per window so
    /// each window has its own request/sheet state; usable even with no folder open.
    var showPasteInput = false
    var zoomLevel: Double = 1.0
    private(set) var recentFiles: [URL] = []

    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var scanGeneration = 0
    @ObservationIgnored private var treeReloadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingAutoSelect = false

    private enum DefaultsKey {
        static let lastFolder = "lastFolder"
        static let lastFile = "lastFile"
        static let zoom = "zoomLevel"
    }

    init() {
        let defaults = UserDefaults.standard
        let savedZoom = defaults.double(forKey: DefaultsKey.zoom)
        if savedZoom > 0 { zoomLevel = savedZoom }

        if let path = defaults.string(forKey: DefaultsKey.lastFolder),
           isDirectory(URL(fileURLWithPath: path)) {
            // Read before open(folder:), which clears the saved file.
            let lastFile = defaults.string(forKey: DefaultsKey.lastFile)
            open(folder: URL(fileURLWithPath: path))
            if let filePath = lastFile,
               FileManager.default.fileExists(atPath: filePath),
               filePath.hasPrefix(path) {
                select(URL(fileURLWithPath: filePath))
            }
        }
    }

    // MARK: - Opening

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose a folder containing Markdown files"
        if let rootURL { panel.directoryURL = rootURL }
        if panel.runModal() == .OK, let url = panel.url {
            open(folder: url)
        }
    }

    func open(folder: URL) {
        let folder = folder.standardizedFileURL
        rootURL = folder
        tree = []
        allFiles = []
        expanded = []
        recentFiles = []
        filter = ""
        // A new folder abandons any in-progress JSON or Markdown edit on the previous folder.
        endJSONEditing()
        endMarkdownEditing()
        selection = nil
        pendingAutoSelect = true

        UserDefaults.standard.set(folder.path, forKey: DefaultsKey.lastFolder)
        UserDefaults.standard.removeObject(forKey: DefaultsKey.lastFile)

        watcher = FolderWatcher(url: folder) { [weak self] paths in
            MainActor.assumeIsolated {
                self?.handleFileSystemEvents(paths)
            }
        }
        reloadTree()
    }

    /// Handles folders or previewable files (Markdown/Mermaid or JSON) dropped onto the window.
    func handleDrop(_ urls: [URL]) -> Bool {
        guard let url = urls.first else { return false }
        if isDirectory(url) {
            open(folder: url)
            return true
        }
        if FileScanner.isPreviewable(url) {
            let parent = url.deletingLastPathComponent()
            if let rootURL, isDescendant(url.standardizedFileURL.path, of: rootURL.path) {
                select(url)
            } else {
                open(folder: parent)
                pendingAutoSelect = false
                select(url)
            }
            return true
        }
        return false
    }

    // MARK: - Selection

    func select(_ url: URL) {
        let normalized = url.standardizedFileURL
        // Prefer the exact URL instance from the scan so List selection highlights correctly.
        selection = allFiles.first { $0.path == normalized.path } ?? normalized
    }

    func selectAdjacent(_ offset: Int) {
        guard !allFiles.isEmpty else { return }
        let current = selection.flatMap { sel in allFiles.firstIndex { $0.path == sel.path } }
        let next: Int
        if let current {
            next = (current + offset + allFiles.count) % allFiles.count
        } else {
            next = offset >= 0 ? 0 : allFiles.count - 1
        }
        selection = allFiles[next]
    }

    private func loadSelection() {
        // A pasted document is served from memory; never read a file while it is active.
        if isPastedSelected { return }
        guard let url = selection else {
            markdown = ""
            loadError = nil
            renderVersion += 1
            return
        }
        loadContent(of: url)
        expandAncestors(of: url)

        recentFiles.removeAll { $0.path == url.path }
        recentFiles.insert(url, at: 0)
        if recentFiles.count > 20 { recentFiles.removeLast(recentFiles.count - 20) }

        UserDefaults.standard.set(url.path, forKey: DefaultsKey.lastFile)
    }

    private func loadContent(of url: URL) {
        jsonSizeLimitExceeded = nil
        let readURL: URL
        if FileScanner.isJSON(url) {
            let resolvedURL = url.resolvingSymlinksInPath()
            guard let rootURL, isDescendant(resolvedURL.path, of: rootURL.resolvingSymlinksInPath().path) else {
                markdown = ""
                loadError = "該 JSON 檔案為指向目前資料夾外的符號連結，已拒絕讀取。"
                renderVersion += 1
                return
            }
            // Check the size before reading. Over the limit: do NOT read the full
            // content — record the actual size and the limit and surface a read error
            // (reusing the existing loadError path).
            switch FileScanner.checkJSONSize(resolvedURL) {
            case .withinLimit:
                break
            case .exceedsLimit(let actualSize, let limit):
                markdown = ""
                loadError = "JSON 檔案過大（\(actualSize) 位元組），超過 \(limit) 位元組的上限，未載入全文。"
                jsonSizeLimitExceeded = JSONSizeLimitInfo(actualSize: actualSize, limit: limit)
                renderVersion += 1
                return
            }
            readURL = resolvedURL
        } else {
            readURL = url
        }
        do {
            var text = try FileScanner.readText(readURL)
            if FileScanner.mermaidExtensions.contains(url.pathExtension.lowercased()) {
                text = "```mermaid\n" + text + "\n```"
            }
            markdown = text
            loadError = nil
        } catch {
            markdown = ""
            loadError = error.localizedDescription
        }
        renderVersion += 1
    }

    func reloadAll() {
        if isPastedSelected {
            // Re-send the pasted content from memory and bump the version; never read a file.
            markdown = pastedText ?? ""
            loadError = nil
            jsonSizeLimitExceeded = nil
            renderVersion += 1
        } else if let selection {
            loadContent(of: selection)
        }
        reloadTree()
    }

    // MARK: - Pasted document

    /// Maximum UTF-8 byte length accepted for a pasted JSON submission. Beyond this the
    /// submission is refused with a visible limit notice and the content is NOT truncated.
    static let pasteInputSizeLimit = 5 * 1024 * 1024

    /// Whether `text` exceeds the paste size limit. Decided with a bounded UTF-8 scan
    /// (at most `limit + 1` bytes are inspected) so the validation work stays bounded
    /// even for very large input.
    static func exceedsPasteSizeLimit(_ text: String) -> Bool {
        text.utf8.prefix(pasteInputSizeLimit + 1).count > pasteInputSizeLimit
    }

    /// Accept a new pasted JSON submission. Each accepted submission replaces the window's
    /// in-memory paste and gets a fresh identity. The content is served from memory (no file,
    /// no base URL), is not persisted, and does not touch recent files. It is JSON so the
    /// web layer renders it as JSON.
    func submitPastedJSON(_ text: String) {
        // A new submission abandons any in-progress edit on a previous document.
        endJSONEditing()
        endMarkdownEditing()
        let id = UUID()
        pastedText = text
        pastedID = id
        // Switch to the pasted document. Setting `selection` to nil triggers
        // `loadSelection`, but the just-set `isPastedSelected` makes it skip the file path.
        isPastedSelected = true
        selection = nil
        markdown = text
        loadError = nil
        jsonSizeLimitExceeded = nil
        renderVersion += 1
    }

    /// Re-select this window's most recent pasted document, keeping its identity (no new
    /// UUID). No-op when nothing has been pasted yet.
    func selectPastedJSON() {
        guard let text = pastedText, pastedID != nil else { return }
        // Re-selecting the pasted document abandons any in-progress edit elsewhere.
        endJSONEditing()
        endMarkdownEditing()
        isPastedSelected = true
        selection = nil
        markdown = text
        loadError = nil
        jsonSizeLimitExceeded = nil
        renderVersion += 1
    }

    // MARK: - Tree

    func reloadTree() {
        guard let root = rootURL else { return }
        scanGeneration += 1
        let generation = scanGeneration
        isScanning = true

        Task.detached(priority: .userInitiated) { [weak self] in
            let result = FileScanner.scan(root)
            await self?.apply(result, generation: generation)
        }
    }

    private func apply(_ result: FileScanner.Result, generation: Int) {
        guard generation == scanGeneration else { return }
        tree = result.tree
        allFiles = result.files
        isScanning = false

        if pendingAutoSelect {
            pendingAutoSelect = false
            // Don't override an active pasted-document selection with an auto-selected file.
            if selection == nil, !isPastedSelected, let first = preferredInitialFile() {
                selection = first
            }
        }
        if let selection {
            // Re-bind to the freshly scanned URL instance (keeps List highlight stable).
            if let match = allFiles.first(where: { $0.path == selection.path }), match != selection {
                self.selection = match
            }
        }
    }

    private func preferredInitialFile() -> URL? {
        guard let rootURL else { return allFiles.first }
        let topLevel = allFiles.filter { $0.deletingLastPathComponent().path == rootURL.path }
        let preferred = ["readme.md", "index.md", "readme.markdown"]
        for name in preferred {
            if let hit = topLevel.first(where: { $0.lastPathComponent.lowercased() == name }) { return hit }
        }
        return topLevel.first ?? allFiles.first
    }

    func expandAncestors(of url: URL) {
        guard let rootURL else { return }
        var dir = url.deletingLastPathComponent().standardizedFileURL
        while dir.path.count > rootURL.path.count, dir.path.hasPrefix(rootURL.path) {
            expanded.insert(dir.path)
            dir = dir.deletingLastPathComponent().standardizedFileURL
        }
    }

    func isExpanded(_ url: URL) -> Bool {
        expanded.contains(url.standardizedFileURL.path)
    }

    func toggleExpanded(_ url: URL) {
        let key = url.standardizedFileURL.path
        if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
    }

    /// The tree flattened into the rows currently visible in the sidebar (respecting `expanded`).
    var visibleRows: [SidebarRow] {
        var rows: [SidebarRow] = []
        appendVisible(tree, depth: 0, into: &rows)
        return rows
    }

    private func appendVisible(_ nodes: [FileNode], depth: Int, into rows: inout [SidebarRow]) {
        for node in nodes {
            rows.append(SidebarRow(node: node, depth: depth))
            if let children = node.children, isExpanded(node.url) {
                appendVisible(children, depth: depth + 1, into: &rows)
            }
        }
    }

    // MARK: - File system events

    /// Entry point for folder-watch events (FolderWatcher's FSEvents callback
    /// dispatches here on the main queue). Exposed at module level so tests can
    /// exercise the event path deterministically without waiting on FSEvents.
    func handleFileSystemEvents(_ paths: [String]) {
        // While editing, a folder-watch event for the current file must not reload its
        // content: that would clobber the on-disk source baseline the editor compares
        // against. The tree rescan below still runs so the sidebar stays fresh.
        if let selection, !jsonEditing, !markdownEditing {
            let selectedPath = selection.resolvingSymlinksInPath().path
            let touched = paths.contains { path in
                path == selection.path || URL(fileURLWithPath: path).resolvingSymlinksInPath().path == selectedPath
            }
            if touched { loadContent(of: selection) }
        }

        // Debounce tree rescans (editors often fire several events per save).
        treeReloadTask?.cancel()
        treeReloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.reloadTree()
        }
    }

    // MARK: - Search

    func relativePath(of url: URL) -> String {
        guard let rootURL else { return url.lastPathComponent }
        let path = url.path
        let prefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    func relativeDirectory(of url: URL) -> String {
        let rel = relativePath(of: url)
        let dir = (rel as NSString).deletingLastPathComponent
        return dir.isEmpty ? "/" : dir
    }

    var filteredFiles: [URL] {
        let query = filter.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return allFiles }
        return allFiles.filter { relativePath(of: $0).localizedCaseInsensitiveContains(query) }
    }

    /// Fuzzy-ranked results for Quick Open.
    func quickOpenResults(for query: String, limit: Int = 60) -> [URL] {
        let q = query.replacingOccurrences(of: " ", with: "")
        if q.isEmpty {
            var seen = Set<String>()
            let ordered = (recentFiles + allFiles).filter { seen.insert($0.path).inserted }
            return Array(ordered.prefix(limit))
        }

        var scored: [(url: URL, score: Int, length: Int)] = []
        for url in allFiles {
            let rel = relativePath(of: url)
            let nameScore = FuzzyMatcher.score(q, in: url.lastPathComponent).map { $0 * 2 + 10 }
            let pathScore = FuzzyMatcher.score(q, in: rel)
            if let best = [nameScore, pathScore].compactMap({ $0 }).max() {
                scored.append((url, best, rel.count))
            }
        }
        scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.length < $1.length }
        return scored.prefix(limit).map { $0.url }
    }

    // MARK: - Links & external actions

    /// Called when a link inside the preview is clicked.
    func handleLink(_ url: URL) {
        switch url.scheme?.lowercased() {
        case LocalSchemeHandler.scheme:
            guard url.host == LocalSchemeHandler.fileHost else { return }
            let fileURL = URL(fileURLWithPath: url.path(percentEncoded: false))
            guard FileManager.default.fileExists(atPath: fileURL.path) else { NSSound.beep(); return }
            let insideRoot = rootURL.map { isDescendant(fileURL.standardizedFileURL.path, of: $0.path) } ?? false
            // Resolve the actual directory first so a directory named `*.json` takes
            // the Finder reveal branch instead of being treated as a previewable file.
            if isDirectory(fileURL) {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            } else if FileScanner.isPreviewable(fileURL), insideRoot {
                select(fileURL)
            } else {
                NSWorkspace.shared.open(fileURL)
            }
        case "http", "https", "mailto":
            NSWorkspace.shared.open(url)
        default:
            break
        }
    }

    func revealSelectionInFinder() {
        guard let selection else { return }
        NSWorkspace.shared.activateFileViewerSelecting([selection])
    }

    func openSelectionExternally() {
        guard let selection else { return }
        NSWorkspace.shared.open(selection)
    }

    func resetZoom() {
        zoomLevel = 1.0
        UserDefaults.standard.set(zoomLevel, forKey: DefaultsKey.zoom)
    }

    func zoom(by delta: Double) {
        zoomLevel = min(3.0, max(0.5, ((zoomLevel + delta) * 10).rounded() / 10))
        UserDefaults.standard.set(zoomLevel, forKey: DefaultsKey.zoom)
    }

    // MARK: - Helpers

    /// A writer over a JSON save destination (plan D3). Production writes atomically
    /// via `AtomicJSONWriter`; the seam exists so the write-failure path is testable
    /// without forcing an unstable permission state (read-only files and the like
    /// are unreliable across volumes and CI). The seam only replaces how the bytes
    /// are written: it receives the same already-resolved, within-root URL the
    /// atomic write would use, so it does not expand the write boundary.
    protocol JSONWriting {
        /// Writes `data` to `url`.
        func write(_ data: Data, to url: URL) throws
    }

    private struct AtomicJSONWriter: JSONWriting {
        func write(_ data: Data, to url: URL) throws {
            try data.write(to: url, options: [.atomic])
        }
    }

    /// Atomic write seam for JSON saves (file document and pasted document). With no
    /// writer injected the data is written to the destination via a temporary file in
    /// the same directory, renamed into place, so a failed write never leaves a
    /// half-written file at the destination; an injected `JSONWriting` seam replaces
    /// how the bytes are written (the destination URL is unchanged). Note: `.atomic`
    /// guarantees "not a partial file" on failure, not crash durability (no fsync);
    /// that is out of scope here.
    static func writeJSONData(_ data: Data, to url: URL, writer: JSONWriting? = nil) throws {
        try (writer ?? AtomicJSONWriter()).write(data, to: url)
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private func isDescendant(_ path: String, of root: String) -> Bool {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path != root && path.hasPrefix(prefix)
    }
}

/// A non-isolated helper so the byte-count formatting used by the oversized-JSON prompt
/// can be called synchronously from `JSONSizeLimitInfo` (which lives inside the `@MainActor`
/// `Workspace`).
enum ByteFormat {
    /// Human-readable byte count using 1024-based units (B, KiB, MiB, GiB, TiB). Deterministic
    /// and locale-independent so the size/limit shown in the UI are stable (and testable).
    /// Whole bytes are shown exactly; larger units keep one fractional digit.
    static func humanReadableBytes(_ bytes: Int) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB"]
        var value = Double(bytes)
        var index = 0
        while value >= 1024, index < units.count - 1 {
            value /= 1024
            index += 1
        }
        if index == 0 { return "\(bytes) B" }
        return String(format: "%.1f %@", value, units[index])
    }
}

enum FuzzyMatcher {
    /// Case-insensitive subsequence match. Returns nil if `query` isn't a subsequence of `candidate`.
    /// Rewards consecutive characters and matches at word boundaries.
    static func score(_ query: String, in candidate: String) -> Int? {
        let q = Array(query.lowercased())
        let c = Array(candidate.lowercased())
        guard !q.isEmpty, q.count <= c.count else { return q.isEmpty ? 0 : nil }

        var qi = 0
        var score = 0
        var last = -2
        let boundaries: Set<Character> = ["/", " ", "-", "_", "."]

        for (ci, ch) in c.enumerated() {
            guard qi < q.count else { break }
            guard ch == q[qi] else { continue }
            score += 1
            if ci == last + 1 { score += 5 }
            if ci == 0 || boundaries.contains(c[ci - 1]) { score += 3 }
            last = ci
            qi += 1
        }
        return qi == q.count ? score : nil
    }
}
