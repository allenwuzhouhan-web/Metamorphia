import Foundation
import AppKit
import MetamorphiaAgentKit

/// Open a URL in the default browser.
/// The browser Metamorphia opens pages in. Google Chrome is preferred over
/// the system default (which is often Safari) because every browser-facing
/// capability here — CDP DOM reads, click/type dispatch, the automation
/// engine — is strongest on Chrome-family browsers. Falls back to the system
/// default only when Chrome isn't installed.
public enum PreferredBrowser {
    public static let chromeBundleID = "com.google.Chrome"

    public static var chromeURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: chromeBundleID)
    }

    public static var isChromeInstalled: Bool { chromeURL != nil }

    /// Apple domains that have a first-class native app. Forcing these into a
    /// browser is exactly the "planned a route in Apple Maps… via Chrome"
    /// failure: the native app is the better surface, Chrome preference is
    /// about the WEB, not about Apple's own services.
    private static let nativeHandlers: [String: String] = [
        "maps.apple.com": "com.apple.Maps",
        "music.apple.com": "com.apple.Music",
        "podcasts.apple.com": "com.apple.podcasts",
        "tv.apple.com": "com.apple.TV",
    ]

    /// Open `url`, in Chrome when available. Returns the app it landed in.
    @MainActor
    public static func open(_ url: URL) async -> String {
        // Native app wins for Apple's own domains.
        if let host = url.host?.lowercased(),
           let bundleID = nativeHandlers[host],
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            if (try? await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)) != nil {
                return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                    .flatMap { FileManager.default.displayName(atPath: $0.path) } ?? "the native app"
            }
        }
        if let chrome = chromeURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            do {
                _ = try await NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: config)
                return "Google Chrome"
            } catch {
                // Fall through to the system handler below.
            }
        }
        return NSWorkspace.shared.open(url) ? "the default browser" : ""
    }
}

public struct OpenURLTool: ToolDefinition {
    public let name = "open_url"
    public let description = "Open a URL in Google Chrome (Metamorphia's preferred browser; falls back to the system default browser only if Chrome is not installed)."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "url": JSONSchema.string(description: "URL to open (must include scheme like https://)"),
        ], required: ["url"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let raw = try requiredString("url", from: args)
        let candidate = raw.contains("://") ? raw : "https://\(raw)"
        // `open_url` hands off to NSWorkspace — the user's browser performs the
        // actual request, so SSRF isn't a concern the way it is for the HTTP
        // tools. We still enforce scheme to block `file://` and `javascript:`
        // from being opened without a user gesture.
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw MetamorphiaError.invalidArguments("only http(s) URLs may be opened automatically: \(raw)")
        }
        let target = await PreferredBrowser.open(url)
        guard !target.isEmpty else {
            return "Error: could not open \(url.absoluteString) (no browser registered for this URL?)"
        }
        return "Opened \(url.absoluteString) in \(target)"
    }
}

/// Fetch a URL's HTML and return the body text. Lightweight — for full browser
/// automation (clicking, forms, multi-step tasks) use the
/// `mcp__browseruse__browser_*` tools instead.
public struct FetchURLContentTool: ToolDefinition {
    public let name = "fetch_url_content"
    public let description = "Fetch a URL and return its HTML/text content (capped at 64KB). Use for reading articles, docs, or API responses."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "url": JSONSchema.string(description: "URL to fetch"),
        ], required: ["url"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let raw = try requiredString("url", from: args)
        let candidate = raw.contains("://") ? raw : "https://\(raw)"
        let url: URL
        do {
            url = try await URLSafetyValidator.validate(candidate)
        } catch let error as URLSafetyValidator.ValidationError {
            return "Error: \(error.localizedDescription)"
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MetamorphiaError.apiError("invalid response")
        }
        guard (200...299).contains(http.statusCode) else {
            return "Error: HTTP \(http.statusCode) for \(url.absoluteString)"
        }

        let text = String(data: data, encoding: .utf8) ?? "<binary>"
        let body: String
        if text.count > 64_000 {
            body = String(text.prefix(64_000)) + "\n\n[...truncated, total \(text.count) chars]"
        } else {
            body = text
        }
        return ExternalContentFraming.wrap(body, source: url.absoluteString)
    }
}

/// Quick web search with automatic failover across independent engines.
///
/// A single scraped engine is why search "sometimes just stops working":
/// DuckDuckGo intermittently serves an HTTP 202 bot-challenge page with no
/// result anchors, which the old single-backend tool reported as "No
/// results". Three backends on two independent operators close that hole:
///
///   1. DuckDuckGo HTML — best titles/snippets when unchallenged.
///   2. Bing RSS (`format=rss`) — a *feed*, not a scrape: stable XML that
///      survives Bing's per-locale HTML redesigns, run by a different
///      operator so DDG challenges don't correlate.
///   3. DuckDuckGo Lite — separate endpoint and markup from (1); often
///      still served when the main HTML endpoint is challenging.
///
/// The first backend that yields results wins. Only when all three come
/// back empty/erroring does the tool report failure — and then says so
/// honestly instead of pretending the query had no matches.
public struct SearchWebTool: ToolDefinition {
    public let name = "search_web"
    public let description = "Search the web and return the top results as titles + URLs + snippets. Tries several independent search engines automatically, so a single engine being unavailable does not matter. Use to find current information not in your training data."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "query": JSONSchema.string(description: "Search query"),
            "max_results": JSONSchema.integer(description: "Max results (default 5)", minimum: 1, maximum: 20),
        ], required: ["query"])
    }

    public init() {}

    private struct Hit {
        let title: String
        let url: String
        let snippet: String?
    }

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let query = try requiredString("query", from: args)
        let max = optionalInt("max_results", from: args) ?? 5

        var failures: [String] = []
        let backends: [(label: String, run: (String, Int) async throws -> [Hit])] = [
            ("duckduckgo.com", searchDuckDuckGoHTML),
            ("bing.com (RSS)", searchBingRSS),
            ("duckduckgo.com (lite)", searchDuckDuckGoLite),
        ]

        for backend in backends {
            do {
                let hits = try await backend.run(query, max)
                if !hits.isEmpty {
                    return format(hits: hits, source: backend.label, query: query)
                }
                failures.append("\(backend.label): no parseable results (likely a bot challenge)")
            } catch {
                failures.append("\(backend.label): \(error.localizedDescription)")
            }
        }

        return """
        Web search failed on every backend for '\(query)':
        \(failures.map { "- \($0)" }.joined(separator: "\n"))
        The network may be down or all engines are rate-limiting. As a fallback, \
        use open_url / the browser tools to search interactively.
        """
    }

    // MARK: - Backends

    private func searchDuckDuckGoHTML(query: String, max: Int) async throws -> [Hit] {
        let html = try await fetchText("https://html.duckduckgo.com/html/?q=\(encode(query))")
        var hits = matches(
            in: html,
            pattern: #"<a[^>]+class="result__a"[^>]+href="([^"]+)"[^>]*>(.*?)</a>"#,
            max: max
        ) { url, title in
            Hit(title: stripHTML(title), url: unwrapDDG(url: url), snippet: nil)
        }
        // Snippets pair positionally with result anchors on this page.
        let snippets = matches(
            in: html,
            pattern: #"class="result__snippet"[^>]*>(.*?)</a>"#,
            max: max
        ) { snippet, _ in Hit(title: "", url: "", snippet: stripHTML(snippet)) }
        if snippets.count == hits.count {
            hits = zip(hits, snippets).map { Hit(title: $0.title, url: $0.url, snippet: $1.snippet) }
        }
        return hits
    }

    private func searchBingRSS(query: String, max: Int) async throws -> [Hit] {
        let xml = try await fetchText("https://www.bing.com/search?q=\(encode(query))&format=rss&count=\(max)")
        guard let regex = try? NSRegularExpression(
            pattern: #"<item><title>(.*?)</title><link>(.*?)</link><description>(.*?)</description>"#,
            options: [.dotMatchesLineSeparators]
        ) else { return [] }
        let range = NSRange(xml.startIndex..., in: xml)
        var hits: [Hit] = []
        regex.enumerateMatches(in: xml, options: [], range: range) { match, _, stop in
            guard let m = match,
                  let titleRange = Range(m.range(at: 1), in: xml),
                  let linkRange = Range(m.range(at: 2), in: xml),
                  let descRange = Range(m.range(at: 3), in: xml) else { return }
            hits.append(Hit(
                title: stripHTML(String(xml[titleRange])),
                url: stripHTML(String(xml[linkRange])),
                snippet: stripHTML(String(xml[descRange]))
            ))
            if hits.count >= max { stop.pointee = true }
        }
        return hits
    }

    private func searchDuckDuckGoLite(query: String, max: Int) async throws -> [Hit] {
        let html = try await fetchText("https://lite.duckduckgo.com/lite/?q=\(encode(query))")
        return matches(
            in: html,
            pattern: #"<a[^>]+class="result-link"[^>]+href="([^"]+)"[^>]*>(.*?)</a>"#,
            max: max
        ) { url, title in
            Hit(title: stripHTML(title), url: unwrapDDG(url: url), snippet: nil)
        }
    }

    // MARK: - Shared plumbing

    private func encode(_ query: String) -> String {
        query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
    }

    private func fetchText(_ urlString: String) async throws -> String {
        guard let url = URL(string: urlString) else {
            throw MetamorphiaError.invalidArguments("could not build search URL")
        }
        var request = URLRequest(url: url)
        // Short per-backend budget: the chain as a whole must stay well
        // inside the agent's tool timeout even if every backend stalls.
        request.timeoutInterval = 8
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            // DDG's bot challenge arrives as 202 — surface it as a failure
            // so the chain moves on instead of parsing an empty page.
            throw MetamorphiaError.apiError("HTTP \(http.statusCode)")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func matches(
        in text: String,
        pattern: String,
        max: Int,
        build: (String, String) -> Hit
    ) -> [Hit] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            return []
        }
        let range = NSRange(text.startIndex..., in: text)
        var hits: [Hit] = []
        regex.enumerateMatches(in: text, options: [], range: range) { match, _, stop in
            guard let m = match, let firstRange = Range(m.range(at: 1), in: text) else { return }
            let second = m.numberOfRanges > 2
                ? Range(m.range(at: 2), in: text).map { String(text[$0]) } ?? ""
                : ""
            hits.append(build(String(text[firstRange]), second))
            if hits.count >= max { stop.pointee = true }
        }
        return hits
    }

    private func format(hits: [Hit], source: String, query: String) -> String {
        let body = hits.enumerated().map { idx, hit in
            var lines = "\(idx + 1). **\(hit.title)**\n   \(hit.url)"
            if let snippet = hit.snippet, !snippet.isEmpty {
                lines += "\n   \(snippet)"
            }
            return lines
        }.joined(separator: "\n\n")
        return ExternalContentFraming.wrap(body, source: "\(source) (search: \(query))")
    }

    private func stripHTML(_ s: String) -> String {
        s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
         .replacingOccurrences(of: "&amp;", with: "&")
         .replacingOccurrences(of: "&quot;", with: "\"")
         .replacingOccurrences(of: "&#x27;", with: "'")
         .replacingOccurrences(of: "&#39;", with: "'")
         .replacingOccurrences(of: "&lt;", with: "<")
         .replacingOccurrences(of: "&gt;", with: ">")
         .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// DuckDuckGo wraps results in a `/l/?uddg=...` redirect. Unwrap it.
    private func unwrapDDG(url: String) -> String {
        guard url.contains("uddg=") else { return url }
        let parts = url.components(separatedBy: "uddg=")
        guard parts.count > 1 else { return url }
        let encoded = parts[1].components(separatedBy: "&").first ?? parts[1]
        return encoded.removingPercentEncoding ?? url
    }
}
