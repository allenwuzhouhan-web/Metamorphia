import Foundation
import AppKit
import MetamorphiaAgentKit
import MetamorphiaPerception

// MARK: - BrowserDOMCaptureTool

/// Grab the full DOM of the frontmost browser tab (Safari, Chrome, Edge, Arc,
/// Brave, Vivaldi, Chromium).
///
/// For Safari this uses AppleScript (`do JavaScript "document.documentElement.outerHTML"`)
/// and will trigger a one-time Automation permission prompt on first invocation.
/// For Chrome-family browsers it uses the Chrome DevTools Protocol on
/// `localhost:9222`; the browser must have been launched with
/// `--remote-debugging-port=9222`.
///
/// The capture never leaves the machine — Metamorphia consumes it locally.
/// Callers that pass `include_html: true` receive the full outer HTML; by
/// default only the url/title/byte-count triple is returned so a curious
/// LLM doesn't accidentally spill an entire page into its context.
public struct BrowserDOMCaptureTool: ToolDefinition {
    public let name = "browser_dom_capture"
    public let description = "Capture the DOM of the frontmost web browser (Safari, Chrome, Edge, Arc, Brave, Vivaldi, Chromium). Requires the browser to be frontmost. For Chrome-family browsers the Chrome DevTools Protocol must be reachable on localhost:9222 (launch with --remote-debugging-port=9222). Default output is `{url, title, byteCount, source}` as JSON. Pass include_html=true to also include the full outer HTML — intended for local reasoning, not for forwarding to remote APIs."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "include_html": JSONSchema.boolean(
                description: "When true, include the full outer HTML in the output. Default false — the LLM gets url/title/byteCount only."
            ),
        ])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args: [String: Any]
        if arguments.isEmpty || arguments == "{}" {
            args = [:]
        } else {
            args = (try? parseArguments(arguments)) ?? [:]
        }
        let includeHTML = (args["include_html"] as? Bool) ?? false

        // Need an AppInfo to identify which browser is frontmost. The quickest
        // path is a perception capture — the pipeline already tracks this.
        let map = await DefaultComputerPerception.shared.capture(
            forceOCR: false,
            appFilter: nil,
            ocrOverride: .skip
        )

        guard let dom = await BrowserDOMFetcher.shared.fetchIfBrowserFrontmost(map.focusedApp) else {
            let name = map.focusedApp.name
            return "Error: frontmost app '\(name)' is not a supported browser or the DOM could not be read. Supported browsers: Safari, Chrome, Edge, Arc, Brave, Vivaldi, Chromium."
        }

        var payload: [String: Any] = [
            "url": dom.url,
            "title": dom.title,
            "byteCount": dom.html.utf8.count,
            "source": dom.source.rawValue,
            "fetchedAt": ISO8601DateFormatter().string(from: dom.fetchedAt),
        ]
        if includeHTML {
            payload["html"] = dom.html
        }

        guard
            let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
            let json = String(data: data, encoding: .utf8)
        else {
            return "Error: failed to serialize browser DOM capture."
        }
        return json
    }
}

// MARK: - Frontmost-browser action tools

/// Shared plumbing for the tools that act on the page the user is currently
/// looking at (as opposed to the isolated automation browser driven through
/// the browser-use MCP server).
enum FrontmostBrowser {
    static let unsupportedMessage =
        "Error: the frontmost app is not a supported browser, or its page could not be reached. Supported: Safari, Chrome, Edge, Arc, Brave, Vivaldi, Chromium."

    /// Chrome-family DOM access rides the DevTools Protocol on :9222, which
    /// only exists if Chrome was launched with `--remote-debugging-port`.
    /// Nothing does that by default, so without this check these tools fail
    /// with a confusing "not a browser" error on a perfectly good Chrome.
    static func cdpReachable() async -> Bool {
        guard let url = URL(string: "http://localhost:9222/json/version") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.5
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    static let enableHint =
        "Error: Chrome is running without remote debugging, so its page can't be read or clicked. Call `enable_browser_control` to relaunch Chrome with it enabled (Chrome restores your tabs), then retry."

    /// True when this bundle needs CDP (i.e. is Chrome-family, not Safari).
    static func needsCDP(_ bundleID: String) -> Bool {
        !bundleID.lowercased().contains("safari")
    }

    /// Resolve the frontmost app for the DOM fetcher.
    static func focusedApp() async -> AppInfo {
        await DefaultComputerPerception.shared.capture(
            forceOCR: false, appFilter: nil, ocrOverride: .skip
        ).focusedApp
    }

    /// Render a dispatch outcome as a tool result string.
    static func describe(_ result: DispatchResult, action: String) -> String {
        if result.succeeded {
            return "\(action) succeeded on \(result.selector)."
        }
        let reason = result.error.map { "\($0)" } ?? "no matching element"
        let detail = result.detail.map { " (\($0))" } ?? ""
        return "Error: \(action) failed on \(result.selector) — \(reason)\(detail)."
    }

    /// Selectors that obviously target a credential field are refused
    /// outright: `dispatchInput` assigns DOM values directly, which bypasses
    /// macOS Secure Event Input, so the refusal that `SemanticExecutor`
    /// performs for CGEvent typing has to be repeated here.
    static func looksLikePasswordSelector(_ selector: String) -> Bool {
        let lowered = selector.lowercased()
        return lowered.contains("password") || lowered.contains("passwd")
            || lowered.contains("type=\"password\"") || lowered.contains("type='password'")
            || lowered.contains("[type=password]")
    }
}

/// Turn on the DevTools Protocol so the page tools can reach Chrome.
public struct EnableBrowserControlTool: ToolDefinition {
    public let name = "enable_browser_control"
    public let description = "Relaunch Google Chrome with remote debugging enabled, so browser_read_page / browser_click_element_css / browser_type_in_element can read and act on the page the user is looking at. Chrome restores the previous tabs. Only needed once per Chrome session."

    public var parameters: [String: Any] { JSONSchema.object(properties: [:]) }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        if await FrontmostBrowser.cdpReachable() {
            return "Browser control is already enabled."
        }
        guard let chrome = NSWorkspace.shared
            .urlForApplication(withBundleIdentifier: "com.google.Chrome") else {
            return "Error: Google Chrome is not installed."
        }

        // Ask Chrome to quit cleanly first — it writes session state on the
        // way out, so the relaunch restores the user's tabs.
        let running = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.google.Chrome")
        if !running.isEmpty {
            for app in running { app.terminate() }
            for _ in 0..<40 {
                if NSRunningApplication
                    .runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }

        let config = NSWorkspace.OpenConfiguration()
        config.arguments = ["--remote-debugging-port=9222", "--restore-last-session"]
        config.activates = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: chrome, configuration: config)
        } catch {
            return "Error: could not relaunch Chrome — \(error.localizedDescription)"
        }

        // Give the debugging endpoint a moment to bind.
        for _ in 0..<20 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if await FrontmostBrowser.cdpReachable() {
                return "Chrome relaunched with browser control enabled. Page tools work now."
            }
        }
        return "Chrome relaunched, but the debugging endpoint didn't come up. The user may need to close all Chrome windows and try again."
    }
}

/// Click an element in the page the user is looking at, by CSS selector.
public struct BrowserClickElementTool: ToolDefinition {
    public let name = "browser_click_element_css"
    public let description = "Click an element by CSS selector in the page currently open in the user's frontmost browser. Use browser_read_page first to discover selectors. This acts on the user's real browser — for multi-step automation in an isolated browser, use the mcp__browseruse__* tools instead."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "selector": JSONSchema.string(description: "CSS selector of the element to click, e.g. '#submit' or 'button[aria-label=\"Accept\"]'."),
        ], required: ["selector"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let selector = try requiredString("selector", from: args)
        let app = await FrontmostBrowser.focusedApp()
        guard let bundleID = app.bundleID, BrowserDOMFetcher.isBrowserBundle(bundleID) else {
            return FrontmostBrowser.unsupportedMessage
        }
        if FrontmostBrowser.needsCDP(bundleID), await !FrontmostBrowser.cdpReachable() {
            return FrontmostBrowser.enableHint
        }
        let result = await BrowserDOMFetcher.shared.dispatchClick(focusedApp: app, selector: selector)
        return FrontmostBrowser.describe(result, action: "Click")
    }
}

/// Type into an element in the page the user is looking at.
public struct BrowserTypeInElementTool: ToolDefinition {
    public let name = "browser_type_in_element"
    public let description = "Type text into an input or contenteditable element by CSS selector, in the page currently open in the user's frontmost browser. Optionally press Enter to submit. Never use this for passwords or payment details."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "selector": JSONSchema.string(description: "CSS selector of the field, e.g. 'input[name=\"q\"]'."),
            "text": JSONSchema.string(description: "Text to enter into the field."),
            "submit": JSONSchema.boolean(description: "When true, press Enter after typing to submit. Default false."),
        ], required: ["selector", "text"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let selector = try requiredString("selector", from: args)
        let text = try requiredString("text", from: args)
        let submit = (args["submit"] as? Bool) ?? false

        guard !FrontmostBrowser.looksLikePasswordSelector(selector) else {
            return "Error: refused — this selector targets a password field. Ask the user to enter credentials themselves."
        }

        let app = await FrontmostBrowser.focusedApp()
        guard let bundleID = app.bundleID, BrowserDOMFetcher.isBrowserBundle(bundleID) else {
            return FrontmostBrowser.unsupportedMessage
        }
        if FrontmostBrowser.needsCDP(bundleID), await !FrontmostBrowser.cdpReachable() {
            return FrontmostBrowser.enableHint
        }

        let focus = await BrowserDOMFetcher.shared.dispatchFocus(focusedApp: app, selector: selector)
        guard focus.succeeded else {
            return FrontmostBrowser.describe(focus, action: "Focus")
        }
        let result = await BrowserDOMFetcher.shared.dispatchInput(
            focusedApp: app, selector: selector, value: text, commitWithEnter: submit
        )
        return FrontmostBrowser.describe(result, action: submit ? "Type and submit" : "Type")
    }
}

/// List the interactive elements of the page the user is looking at, so the
/// model can pick selectors without pulling a whole HTML document.
public struct BrowserReadPageTool: ToolDefinition {
    public let name = "browser_read_page"
    public let description = "List the interactive elements (links, buttons, inputs, selects) of the page open in the user's frontmost browser, with CSS selectors, labels, and on-screen positions. Use this to find selectors for browser_click_element_css / browser_type_in_element."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "limit": JSONSchema.integer(description: "Maximum elements to return (default 120, max 500)."),
        ])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = (try? parseArguments(arguments)) ?? [:]
        let limit = min(max(optionalInt("limit", from: args) ?? 120, 1), 500)

        let app = await FrontmostBrowser.focusedApp()
        guard let bundleID = app.bundleID, BrowserDOMFetcher.isBrowserBundle(bundleID) else {
            return FrontmostBrowser.unsupportedMessage
        }
        if FrontmostBrowser.needsCDP(bundleID), await !FrontmostBrowser.cdpReachable() {
            return FrontmostBrowser.enableHint
        }
        guard let enumeration = await BrowserDOMFetcher.shared.fetchInteractiveNodes(focusedApp: app) else {
            return FrontmostBrowser.unsupportedMessage
        }

        let nodes = enumeration.nodes.prefix(limit).map { node -> [String: Any] in
            var entry: [String: Any] = [
                "selector": node.selector,
                "tag": node.tag,
                "rect": ["x": Int(node.rect.origin.x), "y": Int(node.rect.origin.y),
                         "w": Int(node.rect.width), "h": Int(node.rect.height)],
            ]
            if let role = node.role, !role.isEmpty { entry["role"] = role }
            let label = node.aria?.isEmpty == false ? node.aria! : node.text
            if !label.isEmpty { entry["label"] = String(label.prefix(80)) }
            if node.isEditable { entry["editable"] = true }
            return entry
        }

        let payload: [String: Any] = [
            "elementCount": enumeration.nodes.count,
            "returned": nodes.count,
            "elements": Array(nodes),
        ]
        guard
            let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
            let json = String(data: data, encoding: .utf8)
        else {
            return "Error: failed to serialize page elements."
        }
        return json
    }
}
