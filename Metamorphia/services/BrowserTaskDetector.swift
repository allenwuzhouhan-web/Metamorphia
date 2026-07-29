import Foundation

/// Decides whether a prompt should be routed to the browser engine (and so
/// earn the Watch / Background choice card).
///
/// The old rule demanded a lookup keyword AND a site token AND a complexity
/// indicator, and explicitly REJECTED anything starting with "go to ",
/// "open ", or "navigate to " — which is how most browsing requests are
/// actually phrased. In practice almost nothing matched and the card never
/// appeared. The rule is now simply: does the prompt name somewhere on the
/// web, and does it ask for something to be done there?
enum BrowserTaskDetector {

    /// Words that name a place on the web when no bare domain is present.
    static let webTargetWords: [String] = [
        "website", "web site", "webpage", "web page", "homepage", "home page",
        "landing page", "pricing page", "the site", "their site", "online",
        "in the browser", "using the browser", "browser",
    ]

    /// Asking for something to be DONE (as opposed to a pure knowledge
    /// question that `search_web` answers more cheaply).
    static let actionVerbs: [String] = [
        "go to", "navigate to", "browse to", "browse", "visit", "open",
        "log in", "login", "sign in", "sign up", "register",
        "fill", "submit", "apply", "book", "order", "buy", "purchase",
        "checkout", "check out", "add to cart", "download", "upload",
        "scrape", "extract", "collect", "gather", "pull",
        "research", "look up", "check", "compare", "find", "read",
        "tell me what", "see what", "grab",
    ]

    /// Bare domain like `example.com` or `news.ycombinator.com`, and full URLs.
    private static let domainPattern = try? NSRegularExpression(
        pattern: #"(https?://|\bwww\.)|\b[a-z0-9][a-z0-9-]*\.(com|org|net|io|co|ai|dev|app|edu|gov|uk|de|jp|cn|tv|me|xyz)\b"#,
        options: [.caseInsensitive]
    )

    static func mentionsWebTarget(_ lower: String) -> Bool {
        if webTargetWords.contains(where: { lower.contains($0) }) { return true }
        guard let regex = domainPattern else { return false }
        let range = NSRange(lower.startIndex..., in: lower)
        return regex.firstMatch(in: lower, range: range) != nil
    }

    static func matches(_ prompt: String) -> Bool {
        let lower = prompt.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return false }

        // Explicit request for the browser always qualifies.
        if lower.contains("in the browser") || lower.contains("using the browser")
            || lower.contains("browse to") {
            return true
        }

        guard mentionsWebTarget(lower) else { return false }
        return actionVerbs.contains { lower.contains($0) }
    }
}
