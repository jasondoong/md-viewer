import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Renders markdown in a WKWebView. The HTML shell + JS (marked, highlight.js) is loaded once;
/// switching files or reloading only swaps the content via JavaScript, so it's fast and keeps
/// the scroll position on live reload.
struct MarkdownWebView: NSViewRepresentable {
    /// `nil` for an in-memory pasted document, which has no file location. The web layer
    /// uses this only to derive the resource base URL; a pasted JSON document has no base
    /// (no file, no local resource URL) and never loads one.
    let fileURL: URL?
    let rootURL: URL?
    let markdown: String
    /// The current document kind (`.markdown` or `.json`). The same `markdown` field
    /// carries the raw content for both kinds; the web layer routes JSON to its own
    /// branch and Markdown to the marked pipeline.
    let documentKind: Workspace.DocumentKind?
    /// The document identity sent to the web layer ("file:" + path). A change to this
    /// string resets the scroll position; the same identity with a new version keeps it.
    let documentID: Workspace.DocumentID?
    let version: Int
    let zoom: Double
    let jsonTreeCommand: Workspace.JSONTreeCommand?
    /// Whether the current JSON document is in edit mode (drives the editor vs. tree).
    var jsonEditing: Bool = false
    var jsonEditCommand: Workspace.JSONEditCommand? = nil
    var jsonSaveCommand: Workspace.JSONSaveCommand? = nil
    let onLinkClicked: (URL) -> Void
    /// Called with a zoom step (±0.1) when the user does Ctrl + scroll-wheel, so the host
    /// can update its persisted `zoomLevel`. Plain scroll scrolls natively; Shift scrolls horizontally.
    let onZoomBy: (Double) -> Void
    /// The live JSON editor's state (dirty/valid/error) for the current document. Defaults to a
    /// no-op so the synthesized memberwise init stays usable for hosts/tests that don't wire the
    /// editor bridge. Positional args: (documentID, dirty, valid, error).
    var onJSONEditorState: ((String?, Bool, Bool, String?) -> Void) = { _, _, _, _ in }
    /// The result of a `requestSave`: `ok` with `text` when valid, else `error`. No-op by default.
    /// Positional args: (request ID, document ID, ok, text, error).
    var onJSONSaveResult: ((String?, String?, Bool, String?, String?) -> Void) = { _, _, _, _, _ in }
    var onJSONSaveRequested: ((String?) -> Void) = { _ in }
    /// Requested by the live editor's Cancel button: native leaves edit mode for
    /// the given document and replies with an `editing:false` command that tears
    /// the editor down and restores the tree. Default no-op so the synthesized
    /// memberwise init stays usable for hosts/tests that don't wire the bridge.
    var onJSONEditCancel: ((String?) -> Void) = { _ in }

    // MARK: - Markdown editor bridge

    /// Whether the current Markdown document is in edit mode.
    var markdownEditing: Bool = false
    var mdEditCommand: Workspace.MDEditCommand? = nil
    var mdSaveCommand: Workspace.MDSaveCommand? = nil
    /// The live Markdown editor's state (dirty) for the current document.
    var onMDEditorState: ((String?, Bool) -> Void) = { _, _ in }
    /// The result of a Markdown save request.
    var onMDSaveResult: ((String?, String?, Bool, String?) -> Void) = { _, _, _, _ in }
    /// Requested by the live editor's Save toolbar button.
    var onMDSaveRequested: ((String?) -> Void) = { _ in }
    /// Requested by the live editor's Cancel button.
    var onMDEditCancel: ((String?) -> Void) = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> ZoomScrollWebView {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: LocalSchemeHandler.scheme)
        config.userContentController.add(context.coordinator, name: "linkClicked")
        // The live JSON editor reports state (dirty/valid) and save results back to
        // the host through this handler; it is a no-op when the editor is absent.
        config.userContentController.add(context.coordinator, name: "jsonEditor")
        config.userContentController.add(context.coordinator, name: "mdEditor")

        let webView = ZoomScrollWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsMagnification = true
        // Let folder/file drops fall through to SwiftUI's .dropDestination instead of WebKit.
        webView.unregisterDraggedTypes()
        webView.pageZoom = zoom
        // Ctrl + scroll-wheel reports a zoom step to the host's persisted zoomLevel.
        webView.onZoomBy = { [weak coordinator = context.coordinator] delta in
            coordinator?.onZoomBy?(delta)
        }
        context.coordinator.webView = webView

        webView.load(URLRequest(url: LocalSchemeHandler.pageURL))
        return webView
    }

    func updateNSView(_ webView: ZoomScrollWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.schemeHandler.rootURL = rootURL
        if webView.pageZoom != zoom {
            webView.pageZoom = zoom
            webView.evaluateJavaScript("window.MDP?.setControlScale(\(zoom))", completionHandler: nil)
        }
        coordinator.onZoomBy = { [weak coordinator] delta in
            coordinator?.parent.onZoomBy(delta)
        }
        coordinator.onJSONEditorState = { documentID, dirty, valid, error in
            self.onJSONEditorState(documentID, dirty, valid, error)
        }
        coordinator.render(
            fileURL: fileURL,
            markdown: markdown,
            documentKind: documentKind,
            documentID: documentID,
            version: version,
            jsonTreeCommand: jsonTreeCommand,
            jsonEditing: jsonEditing,
            jsonEditCommand: jsonEditCommand,
            jsonSaveCommand: jsonSaveCommand,
            markdownEditing: markdownEditing,
            mdEditCommand: mdEditCommand,
            mdSaveCommand: mdSaveCommand
        )
    }

    static func dismantleNSView(_ webView: ZoomScrollWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "linkClicked")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "jsonEditor")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "mdEditor")
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: MarkdownWebView
        weak var webView: WKWebView?
        var onZoomBy: ((Double) -> Void)?
        /// Live JSON editor state reported through the `jsonEditor` message channel.
        var onJSONEditorState: ((String?, Bool, Bool, String?) -> Void)?
        let schemeHandler = LocalSchemeHandler()

        private var pageLoaded = false
        private var pending: (
            url: URL?,
            markdown: String,
            kind: Workspace.DocumentKind?,
            id: Workspace.DocumentID?,
            version: Int,
            jsonTreeCommand: Workspace.JSONTreeCommand?,
            jsonEditing: Bool,
            jsonEditCommand: Workspace.JSONEditCommand?,
            jsonSaveCommand: Workspace.JSONSaveCommand?,
            markdownEditing: Bool,
            mdEditCommand: Workspace.MDEditCommand?,
            mdSaveCommand: Workspace.MDSaveCommand?
        )?
        private var renderedDocumentID: String?
        private var renderedVersion = -1
        private var lastJSONTreeCommandID: UUID?
        private var lastJSONEditCommandID: UUID?
        private var lastJSONSaveCommandID: UUID?
        private var lastMDEditCommandID: UUID?
        private var lastMDSaveCommandID: UUID?

        init(parent: MarkdownWebView) {
            self.parent = parent
            super.init()
            schemeHandler.rootURL = parent.rootURL
        }

        /// The markdown editing parameters have NO defaults on purpose: a caller
        /// that forgets to forward them must fail at compile time, not silently
        /// no-op. Regression this guards: "Edit Markdown" menu item did nothing
        /// because updateNSView dropped the parameters and the defaults masked it.
        func render(fileURL: URL?, markdown: String, documentKind: Workspace.DocumentKind?, documentID: Workspace.DocumentID?, version: Int, jsonTreeCommand: Workspace.JSONTreeCommand?, jsonEditing: Bool = false, jsonEditCommand: Workspace.JSONEditCommand? = nil, jsonSaveCommand: Workspace.JSONSaveCommand? = nil, markdownEditing: Bool, mdEditCommand: Workspace.MDEditCommand?, mdSaveCommand: Workspace.MDSaveCommand?) {
            pending = (fileURL, markdown, documentKind, documentID, version, jsonTreeCommand, jsonEditing, jsonEditCommand, jsonSaveCommand, markdownEditing, mdEditCommand, mdSaveCommand)
            flush()
        }

        private func flush() {
            guard pageLoaded, let webView, let job = pending else { return }
            pending = nil
            // Identity (documentID) drives both the dedup and the scroll reset: a new
            // identity resets scroll; the same identity re-rendered (version bump) keeps
            // the position. Falls back to nil when no document is selected.
            let id = job.id?.payloadString
            if id != renderedDocumentID || job.version != renderedVersion {
                let isNewIdentity = id != renderedDocumentID
                renderedDocumentID = id
                renderedVersion = job.version

                // Keep the legacy web payload fields (base / resetScroll / markdown) and add
                // the new kind + documentID + json fields. Web with an old payload (no kind)
                // takes the Markdown path, so this stays backward compatible.
                let kind = (job.kind == .json) ? "json" : "markdown"
                // A pasted document has no file, hence no base. Markdown derives its base from
                // the file's directory; JSON never loads a base, so an empty base is correct.
                let base = job.url.map { LocalSchemeHandler.baseURL(forDirectoryOf: $0) } ?? ""
                var payload: [String: Any] = [
                    "kind": kind,
                    "base": base,
                    "resetScroll": isNewIdentity,
                ]
                if let id {
                    payload["documentID"] = id
                }
                if kind == "json" {
                    payload["json"] = job.markdown
                    // Carry the live edit-mode flag so a version-bumped re-render keeps the
                    // editor (or restores the tree) in sync with native's jsonEditing.
                    payload["editMode"] = job.jsonEditing
                } else {
                    payload["markdown"] = job.markdown
                    payload["mdEditing"] = job.markdownEditing
                }
                guard let data = try? JSONSerialization.data(withJSONObject: payload),
                      let json = String(data: data, encoding: .utf8) else { return }
                webView.evaluateJavaScript("window.MDP.render(\(json));") { _, error in
                    if let error { NSLog("MDPreview render error: \(error)") }
                }
            }

            // Dispatch JSON tree expand/collapse command if the command state changed.
            if let cmd = job.jsonTreeCommand, cmd.id != self.lastJSONTreeCommandID {
                self.lastJSONTreeCommandID = cmd.id
                // Gate on document identity and render version to ensure we target the correct view
                if cmd.documentID?.payloadString == id && cmd.renderVersion == job.version {
                    webView.evaluateJavaScript("window.MDP?.setJSONTreeExpanded(\(cmd.expanded));", completionHandler: nil)
                }
            }

            // Dispatch JSON edit-mode command if the command state changed. Toggling edit
            // mode does not bump the render version, so it is driven by its own command,
            // gated on document identity and render version like the tree command.
            if let cmd = job.jsonEditCommand, cmd.id != self.lastJSONEditCommandID {
                self.lastJSONEditCommandID = cmd.id
                if cmd.documentID?.payloadString == id && cmd.renderVersion == job.version {
                    webView.evaluateJavaScript("window.MDP?.setJSONEdit(\(cmd.editing));", completionHandler: nil)
                }
            }

            // Dispatch JSON save command if the command state changed. The web layer
            // validates first and reports the result back through the `jsonEditor`
            // handler; native performs the actual file write.
            if let cmd = job.jsonSaveCommand, cmd.id != self.lastJSONSaveCommandID {
                self.lastJSONSaveCommandID = cmd.id
                if cmd.documentID?.payloadString == id && cmd.renderVersion == job.version {
                    webView.evaluateJavaScript("window.MDP?.requestSave('\(cmd.id.uuidString)');", completionHandler: nil)
                }
            }

            // Dispatch Markdown edit-mode command if the command state changed.
            if let cmd = job.mdEditCommand, cmd.id != self.lastMDEditCommandID {
                self.lastMDEditCommandID = cmd.id
                if cmd.documentID?.payloadString == id && cmd.renderVersion == job.version {
                    webView.evaluateJavaScript("window.MDP?.setMDEdit(\(cmd.editing));", completionHandler: nil)
                }
            }

            // Dispatch Markdown save command if the command state changed.
            if let cmd = job.mdSaveCommand, cmd.id != self.lastMDSaveCommandID {
                self.lastMDSaveCommandID = cmd.id
                if cmd.documentID?.payloadString == id && cmd.renderVersion == job.version {
                    webView.evaluateJavaScript("window.MDP?.requestSaveMD('\(cmd.id.uuidString)');", completionHandler: nil)
                }
            }
        }

        // Only the bundled shell page may load in the frame; everything else is handled natively.
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else { return decisionHandler(.cancel) }
            if url.scheme == LocalSchemeHandler.scheme, url.host == LocalSchemeHandler.appHost {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                if navigationAction.navigationType == .linkActivated {
                    parent.onLinkClicked(url)
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageLoaded = true
            webView.evaluateJavaScript("window.MDP?.setControlScale(\(webView.pageZoom))", completionHandler: nil)
            // Force a render after (re)load even if the version didn't change.
            renderedDocumentID = nil
            renderedVersion = -1
            if pending == nil {
                pending = (
                    parent.fileURL,
                    parent.markdown,
                    parent.documentKind,
                    parent.documentID,
                    parent.version,
                    parent.jsonTreeCommand,
                    parent.jsonEditing,
                    parent.jsonEditCommand,
                    parent.jsonSaveCommand,
                    parent.markdownEditing,
                    parent.mdEditCommand,
                    parent.mdSaveCommand
                )
            }
            flush()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            pageLoaded = false
            webView.load(URLRequest(url: LocalSchemeHandler.pageURL))
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            switch message.name {
            case "linkClicked":
                guard let string = message.body as? String,
                      let url = URL(string: string) else { return }
                parent.onLinkClicked(url)
            case "jsonEditor":
                // The live JSON editor reports through this channel:
                //   { kind:"state", documentID, dirty, valid, error }  (throttled on change)
                //   { kind:"saveRequest", documentID }                (toolbar Save)
                //   { kind:"save", requestID, documentID, ok, text?, error? }
                //   { kind:"cancel", documentID }                     (toolbar Cancel —
                //     native leaves edit mode and replies with setJSONEdit(false))
                // A host without the handler simply never sends these (no-op by design).
                guard let dict = message.body as? [String: Any] else { return }
                let kind = dict["kind"] as? String ?? "state"
                let payloadID = dict["documentID"] as? String
                if kind == "save" {
                    let ok = (dict["ok"] as? Bool) ?? false
                    let text = ok ? (dict["text"] as? String) : nil
                    let error = dict["error"] as? String
                    parent.onJSONSaveResult(dict["requestID"] as? String, payloadID, ok, text, error)
                } else if kind == "saveRequest" {
                    parent.onJSONSaveRequested(payloadID)
                } else if kind == "cancel" {
                    parent.onJSONEditCancel(payloadID)
                } else {
                    let dirty = (dict["dirty"] as? Bool) ?? false
                    let valid = (dict["valid"] as? Bool) ?? true
                    let error = dict["error"] as? String
                    parent.onJSONEditorState(payloadID, dirty, valid, error)
                }
            case "mdEditor":
                // The live Markdown editor reports through this channel:
                //   { kind:"state", documentID, dirty, length }           (throttled on change)
                //   { kind:"saveRequest", documentID }                    (toolbar Save)
                //   { kind:"save", requestID, documentID, ok, text }      (always ok:true)
                //   { kind:"cancel", documentID }                         (toolbar Cancel)
                guard let dict = message.body as? [String: Any] else { return }
                let kind = dict["kind"] as? String ?? "state"
                let payloadID = dict["documentID"] as? String
                if kind == "save" {
                    let ok = (dict["ok"] as? Bool) ?? false
                    let text = dict["text"] as? String
                    parent.onMDSaveResult(dict["requestID"] as? String, payloadID, ok, text)
                } else if kind == "saveRequest" {
                    parent.onMDSaveRequested(payloadID)
                } else if kind == "cancel" {
                    parent.onMDEditCancel(payloadID)
                } else {
                    let dirty = (dict["dirty"] as? Bool) ?? false
                    parent.onMDEditorState(payloadID, dirty)
                }
            default:
                return
            }
        }
    }
}

// MARK: - Scroll/zoom web view

/// Routes scroll-wheel gestures by modifier key so the preview offers editor-like
/// navigation without needing a trackpad:
///   - plain wheel    → vertical scroll (WebKit-native, keeps momentum)
///   - Shift + wheel  → horizontal scroll
///   - Control + wheel→ zoom in/out (reported via `onZoomBy` to the host's zoomLevel)
final class ZoomScrollWebView: WKWebView {
    /// Invoked with a zoom step (positive = in, negative = out) on Ctrl + scroll-wheel.
    var onZoomBy: ((Double) -> Void)?

    private enum ScrollMode {
        case normal, horizontal, zoom
    }

    // Remember the mode for momentum events, which may no longer carry modifier flags.
    private var gestureMode: ScrollMode = .normal
    private var zoomAccumulator = 0.0

    private func zoom(at event: NSEvent, steps: Int) {
        let point = convert(event.locationInWindow, from: nil)
        let x = point.x / pageZoom
        let y = (isFlipped ? point.y : bounds.height - point.y) / pageZoom
        evaluateJavaScript("window.MDP?.zoomMermaidAt(\(x), \(y), \(steps)) ?? false") { [weak self] result, _ in
            if (result as? Bool) != true {
                self?.onZoomBy?(Double(steps) * 0.1)
            }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.phase.contains(.began) {
            gestureMode = .normal
            zoomAccumulator = 0
        }

        let mode: ScrollMode
        if !event.momentumPhase.isEmpty {
            mode = gestureMode
        } else if event.modifierFlags.contains(.control) {
            mode = .zoom
        } else if event.modifierFlags.contains(.shift) {
            mode = .horizontal
        } else {
            mode = .normal
        }

        if event.momentumPhase.isEmpty {
            if mode != gestureMode { zoomAccumulator = 0 }
            gestureMode = mode
        }

        switch mode {
        case .normal:
            super.scrollWheel(with: event)
        case .zoom:
            // Do not continue zooming after the fingers leave the trackpad.
            guard event.momentumPhase.isEmpty else { return }
            let delta = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.scrollingDeltaX
            guard delta != 0 else { return }
            if event.hasPreciseScrollingDeltas {
                zoomAccumulator += delta
                let pointsPerStep = 20.0
                let steps = Int(zoomAccumulator / pointsPerStep)
                if steps != 0 {
                    zoomAccumulator -= Double(steps) * pointsPerStep
                    zoom(at: event, steps: steps)
                }
            } else {
                zoom(at: event, steps: delta > 0 ? 1 : -1)
            }
        case .horizontal:
            let delta = event.scrollingDeltaX != 0 ? event.scrollingDeltaX : event.scrollingDeltaY
            guard delta != 0 else { return }
            // AppKit deltas describe content movement; DOM scroll offsets have the opposite sign.
            // Non-precise mouse wheels report lines rather than points.
            let distance = -delta * (event.hasPreciseScrollingDeltas ? 1 : 40) / pageZoom
            let point = convert(event.locationInWindow, from: nil)
            let x = point.x / pageZoom
            let y = (isFlipped ? point.y : bounds.height - point.y) / pageZoom
            evaluateJavaScript("""
                (() => {
                  let element = document.elementFromPoint(\(x), \(y));
                  while (element && element !== document.documentElement) {
                    const overflow = getComputedStyle(element).overflowX;
                    if ((overflow === 'auto' || overflow === 'scroll') &&
                        element.scrollWidth > element.clientWidth) {
                      element.scrollLeft += \(distance);
                      return;
                    }
                    element = element.parentElement;
                  }
                  window.scrollBy(\(distance), 0);
                })();
                """, completionHandler: nil)
        }
    }

}

// MARK: - Custom URL scheme

/// Serves `mdpreview://app/<name>` from the bundled Web folder and
/// `mdpreview://file/<absolute path>` from disk (restricted to the opened folder),
/// so relative image paths in markdown just work.
@MainActor
final class LocalSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "mdpreview"
    static let appHost = "app"
    static let fileHost = "file"
    static let pageURL = URL(string: "\(scheme)://\(appHost)/index.html")!

    /// Files outside this folder are not served. `nil` = serve nothing from disk.
    var rootURL: URL?

    static func baseURL(forDirectoryOf fileURL: URL) -> String {
        var components = URLComponents()
        components.scheme = scheme
        components.host = fileHost
        let dir = fileURL.deletingLastPathComponent().path
        components.path = dir.hasSuffix("/") ? dir : dir + "/"
        return components.url?.absoluteString ?? "\(scheme)://\(fileHost)/"
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else {
            return task.didFailWithError(URLError(.badURL))
        }

        let fileURL: URL?
        switch url.host {
        case Self.appHost:
            fileURL = Bundle.main.url(forResource: url.lastPathComponent, withExtension: nil, subdirectory: "Web")
        case Self.fileHost:
            let candidate = URL(fileURLWithPath: url.path(percentEncoded: false)).standardizedFileURL.resolvingSymlinksInPath()
            if let root = rootURL?.standardizedFileURL.resolvingSymlinksInPath() {
                let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
                fileURL = candidate.path.hasPrefix(prefix) ? candidate : nil
            } else {
                fileURL = nil
            }
        default:
            fileURL = nil
        }

        guard let fileURL, let data = try? Data(contentsOf: fileURL) else {
            return task.didFailWithError(URLError(.fileDoesNotExist))
        }

        let mime = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let headers = [
            "Content-Type": mime,
            "Content-Length": String(data.count),
            "Cache-Control": "no-store",
        ]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
