/*
 * Metamorphia
 * Browser-use MCP server provisioning.
 *
 * Owns the lifecycle of the `browseruse` stdio MCP server — the isolated
 * Playwright browser that powers multi-step browser tasks. Lazy by design:
 * nothing is installed or spawned until the user's first browser task, so
 * the Chromium download is always attributable to an action they took.
 */

import Foundation
import MetamorphiaAgentKit

actor BrowserUseServerProvisioner {

    enum ProvisionOutcome {
        case ready
        case uvMissing
        case installFailed(String)
        case connectFailed(String)

        /// User-facing message for the error turn; nil when ready.
        var failureMessage: String? {
            switch self {
            case .ready:
                return nil
            case .uvMissing:
                return "Browser tasks need the `uv` tool. Install it with `brew install uv`, then try again."
            case .installFailed(let detail):
                return "Setting up the browser engine failed: \(detail)"
            case .connectFailed(let detail):
                return "The browser engine didn't start: \(detail). If this mentions an API key, add your Anthropic key in Settings and retry."
            }
        }
    }

    static let serverName = "browseruse"
    static let toolPrefix = "mcp__browseruse__"

    private let manager: MCPServerManager
    private let registry: ToolRegistry

    /// Headless state of the currently-connected server; nil = not connected
    /// by this provisioner yet. BROWSER_USE_HEADLESS is process env, fixed at
    /// spawn — switching Watch ↔ Background restarts the server (~seconds,
    /// amortized over a multi-minute task); an unchanged mode never restarts.
    private var connectedHeadless: Bool?

    init(manager: MCPServerManager, registry: ToolRegistry) {
        self.manager = manager
        self.registry = registry
    }

    // MARK: - uv detection

    /// Absolute paths only: the MCP child environment's PATH is deliberately
    /// scrubbed (security posture — keep it that way), and uv's default
    /// install dir `~/.local/bin` isn't on it anyway.
    static func detectUVX() -> String? {
        let home = NSHomeDirectory()
        let candidates = [
            "\(home)/.local/bin/uvx",
            "/opt/homebrew/bin/uvx",
            "/usr/local/bin/uvx",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: - Entry point

    /// The single entry point, called from the browser-task submit path.
    /// uv check → one-time engine install → connect (or mode-switch
    /// restart) → tool-category fixups.
    func ensureProvisioned(visible: Bool) async -> ProvisionOutcome {
        guard let uvx = Self.detectUVX() else { return .uvMissing }

        if let installError = await ensureEngineInstalled(uvx: uvx) {
            return .installFailed(installError)
        }

        let headless = !visible
        if connectedHeadless == headless, await manager.isConnected(Self.serverName) {
            syncToolCategories(await manager.getDiscoveredTools())
            return .ready
        }

        if await manager.isConnected(Self.serverName) {
            print("[BrowserUse] mode switch (headless=\(headless)) — restarting server")
            await manager.disconnectSingle(named: Self.serverName)
        }

        clearStaleProfileLocks()

        let toolCount = await manager.connectSingle(serverConfig(uvx: uvx, headless: headless))
        guard toolCount > 0 else {
            connectedHeadless = nil
            let status = await manager.status(for: Self.serverName)
            let detail: String
            if case .error(let message) = status { detail = message } else { detail = "no tools discovered" }
            return .connectFailed(detail)
        }

        connectedHeadless = headless
        syncToolCategories(await manager.getDiscoveredTools())
        print("[BrowserUse] ready — \(toolCount) tools, headless=\(headless)")
        return .ready
    }

    /// Names of the currently-registered browseruse tools, for programmatic
    /// promotion at submit time (skips the model's search_tools round-trip).
    func registeredToolNames() async -> Set<String> {
        Set(
            await manager.getDiscoveredTools()
                .map(\.name)
                .filter { $0.hasPrefix(Self.toolPrefix) }
        )
    }

    /// Best-effort teardown of the server's browser sessions (run cancel,
    /// app quit). Process teardown on `shutdownAll` is the backstop.
    func cleanupSessions() async {
        guard await manager.isConnected(Self.serverName) else { return }
        _ = try? await registry.execute(
            toolName: Self.toolPrefix + "browser_close_all",
            arguments: "{}"
        )
    }

    // MARK: - Internals

    private func serverConfig(uvx: String, headless: Bool) -> MCPServerManager.ServerConfig {
        var env: [String: String] = [
            "BROWSER_USE_HEADLESS": headless ? "true" : "false",
        ]
        // The inner autonomous agent stays off — Metamorphia's own loop is
        // the brain. extract_content runs an LLM server-side, so it needs
        // the key; deny it when none exists rather than letting it error.
        var denylist = ["retry_with_browser_use_agent"]
        // Reuse a key the app already holds — the same provider the main
        // loop already sends page content to, so no new trust boundary.
        // hideSecrets moves it to Keychain on persist, leaving a sentinel
        // in mcp_servers.json. browser-use accepts either provider.
        if let claudeKey = APIKeyManager.shared.getKey(for: .claude), !claudeKey.isEmpty {
            env["ANTHROPIC_API_KEY"] = claudeKey
        } else if let openAIKey = APIKeyManager.shared.getKey(for: .openai), !openAIKey.isEmpty {
            env["OPENAI_API_KEY"] = openAIKey
        } else {
            // extract_content runs an LLM server-side; without a key it can
            // only fail, so hide it rather than let the agent call it.
            denylist.append("browser_extract_content")
        }
        return MCPServerManager.ServerConfig(
            name: Self.serverName,
            transport: .stdio,
            command: uvx,
            args: ["--from", "browser-use[cli]", "browser-use", "--mcp"],
            env: env,
            toolTimeoutSeconds: 120,
            toolDenylist: denylist,
            // browser-use answers Content-Length framing with an internal
            // error, so the client would probe, wait 8s, and respawn —
            // orphaning the first Python process every single connect.
            rawJSON: true,
            // Never auto-connect at launch: a headless Chromium is far too
            // heavy to start for a user who may never ask for a browser task,
            // and a boot-time connection races this provisioner (which then
            // restarts it, orphaning the first server).
            lazy: true
        )
    }

    /// MCP tools land in category `.mcp`, which intent routing never emits —
    /// left there, the browser tools would vanish from the NEXT run's tool
    /// set after promotion expires. `.browser` is exactly the category that
    /// browse/fill-form/login/checkout prompts select.
    private func syncToolCategories(_ tools: [MCPToolWrapper]) {
        for wrapper in tools where wrapper.name.hasPrefix(Self.toolPrefix) {
            registry.setCategory(.browser, forTool: wrapper.name)
        }
    }

    /// Remove Chromium's single-instance lock files from the automation
    /// profile. A force-quit (or a killed app) leaves `SingletonLock` behind,
    /// and the next launch then can't claim the profile — every
    /// `browser_get_state` comes back "Expected at least one handler to
    /// return a non-None result". Only the lock files are removed; cookies,
    /// logins, and the rest of the profile survive, which is the whole point
    /// of a persistent automation profile.
    ///
    /// Safe because it runs only when no server of ours is connected — we are
    /// about to start the one process that should own this profile.
    private func clearStaleProfileLocks() {
        let profile = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".config/browseruse/profiles/default", isDirectory: true)
        for name in ["SingletonLock", "SingletonSocket", "SingletonCookie"] {
            let url = profile.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
                print("[BrowserUse] cleared stale \(name)")
            }
        }
    }

    /// One-time `uvx browser-use install` (Playwright + Chromium download,
    /// can take minutes on first run). Marker-gated; returns an error
    /// description on failure, nil on success.
    private func ensureEngineInstalled(uvx: String) async -> String? {
        let marker = URL.applicationSupportDirectory
            .appendingPathComponent("Metamorphia", isDirectory: true)
            .appendingPathComponent(".browseruse-installed")
        if FileManager.default.fileExists(atPath: marker.path) { return nil }

        print("[BrowserUse] first run — installing browser engine (this can take a few minutes)")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: uvx)
        process.arguments = ["--from", "browser-use[cli]", "browser-use", "install"]
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = Pipe()

        do {
            try process.run()
        } catch {
            return "could not launch uvx: \(error.localizedDescription)"
        }

        let status: Int32 = await withCheckedContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
        }

        guard status == 0 else {
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let tail = String(data: stderrData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .suffix(300)
            return "install exited \(status). \(tail.map(String.init) ?? "")"
        }

        try? Data().write(to: marker)
        print("[BrowserUse] engine installed")
        return nil
    }
}
