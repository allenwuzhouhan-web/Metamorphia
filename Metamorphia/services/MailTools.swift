/*
 * Metamorphia
 * Mail read/reply tools.
 *
 * The agent's window into Apple Mail: list the inbox, search recent messages,
 * read one message, draft a reply in-thread, and (behind a confirmation) send.
 * Everything scripts Mail.app out-of-process via `AppleScriptHelper
 * .runOutOfProcess` — never the in-process runner, which would freeze the UI
 * for the whole scan.
 *
 * Performance rules the scripts obey:
 *  - Scans NEVER use `whose` clauses over messages; they iterate newest-first
 *    by index with hard caps and an early date exit. (Single-message lookup
 *    uses `first message … whose id is N` — the only by-id form Mail's
 *    dictionary compiles — which is one bounded Apple Event, not a scan.)
 *  - Scripts build their JSON result inside AppleScript (jsonEscape handler)
 *    and return {"ok":true,…} / {"ok":false,"error":…}.
 *
 * Message bodies are attacker-controlled input; `read_mail_message` wraps
 * them with `ExternalContentFraming` and list/search return subject/sender
 * only. `send_mail` is gated `.critical` as the backstop.
 *
 * Registered by `MetamorphiaBootstrap.configure()`.
 */

import Foundation
import AppKit
import MetamorphiaAgentKit

// MARK: - Execution context

/// Whether the current agent run is unattended (a scheduled run with nobody
/// watching). `AgentScheduler` sets this around its runs; tools that could
/// otherwise pop a system consent dialog check it and return an instruction
/// string instead.
public enum AgentExecutionContext {
    @MainActor public static var isHeadless = false

    public static func headless() async -> Bool {
        await MainActor.run { isHeadless }
    }
}

// MARK: - Automation preflight

/// Answers "may we script Mail right now?" without ever popping the system
/// consent dialog during an unattended run. Automation TCC is per-target-app:
/// the Mail grant is separate from the existing Notes/Messages grants.
enum MailAutomationPreflight {
    private static let mailBundleID = "com.apple.mail"
    private static let settingsHint =
        "Enable it in System Settings → Privacy & Security → Automation → Metamorphia → Mail."

    /// Returns nil when scripting Mail is permitted (or permission is genuinely
    /// undetermined and we may ask), else the exact string the tool should
    /// return to the model.
    static func ensureAllowed() async -> String? {
        let interactive = !(await AgentExecutionContext.headless())
        var status = await determine(askIfNeeded: false)

        // AEDeterminePermissionToAutomateTarget needs the target running.
        // Launch Mail hidden and re-check once — the scan needs it running
        // anyway.
        if status == OSStatus(procNotFound) {
            await launchMailHidden()
            status = await determine(askIfNeeded: false)
        }

        switch status {
        case noErr:
            return nil
        case OSStatus(errAEEventNotPermitted):
            return "Error: Metamorphia is not allowed to control Mail. \(settingsHint)"
        case OSStatus(errAEEventWouldRequireUserConsent):
            guard interactive else {
                return "Error: controlling Mail needs a one-time approval that can't be shown right now. Ask the user to run any mail request interactively once, then this will work unattended."
            }
            // Interactive: show the one-time system consent dialog now, so it
            // appears before a long scan rather than mid-scan.
            let asked = await determine(askIfNeeded: true)
            return asked == noErr
                ? nil
                : "Error: Metamorphia was not given permission to control Mail. \(settingsHint)"
        default:
            // Unknown state (e.g. Mail still launching) — let the script try;
            // its own error path reports honestly.
            return nil
        }
    }

    private static func determine(askIfNeeded: Bool) async -> OSStatus {
        let bundleID = mailBundleID
        return await Task.detached {
            var address = AEAddressDesc()
            let created = bundleID.utf8CString.withUnsafeBufferPointer { buffer in
                AECreateDesc(
                    typeApplicationBundleID,
                    buffer.baseAddress,
                    buffer.count - 1, // drop the trailing NUL
                    &address
                )
            }
            guard created == noErr else { return OSStatus(created) }
            defer { AEDisposeDesc(&address) }
            return AEDeterminePermissionToAutomateTarget(
                &address, typeWildCard, typeWildCard, askIfNeeded
            )
        }.value
    }

    private static func launchMailHidden() async {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: mailBundleID)
        else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
        try? await Task.sleep(for: .seconds(1.5))
    }
}

// MARK: - Scripts

enum MailScripts {
    static let scanTimeout: TimeInterval = 45
    static let singleTimeout: TimeInterval = 30
    static let bodyCap = 8_000

    /// Shared prelude: JSON string escaping + one-row emission.
    ///
    /// jsonEscape works by text-item-delimiter replacement, NEVER by
    /// per-character `id of` checks: `id of` returns a LIST for multi-codepoint
    /// characters (any skin-tone/ZWJ emoji), and comparing that list to a
    /// number throws — one 🤷🏽‍♀️ in one subject line killed entire inbox scans.
    private static let prelude = #"""
    on replaceAll(sourceText, needle, replacement)
        set priorDelimiters to AppleScript's text item delimiters
        set AppleScript's text item delimiters to needle
        set parts to text items of sourceText
        set AppleScript's text item delimiters to replacement
        set joined to parts as string
        set AppleScript's text item delimiters to priorDelimiters
        return joined
    end replaceAll

    on jsonEscape(sourceText)
        set t to my replaceAll(sourceText, "\\", "\\\\")
        set t to my replaceAll(t, "\"", "\\\"")
        set t to my replaceAll(t, tab, " ")
        set t to my replaceAll(t, linefeed, " ")
        set t to my replaceAll(t, return, " ")
        return t
    end jsonEscape

    on emitRow(theId, theSubject, theSender, theDateText, isRead, mbName, acctName)
        return "{\"id\":" & theId & ",\"subject\":\"" & my jsonEscape(theSubject) & "\",\"sender\":\"" & my jsonEscape(theSender) & "\",\"date\":\"" & theDateText & "\",\"read\":" & isRead & ",\"mailbox\":\"" & my jsonEscape(mbName) & "\",\"account\":\"" & my jsonEscape(acctName) & "\"}"
    end emitRow

    on fetchRow(theMessage)
        tell application "Mail"
            set theId to id of theMessage
            set theSubject to subject of theMessage
            set theSender to sender of theMessage
            set theDateText to ((date received of theMessage) as «class isot» as string)
            set isRead to read status of theMessage
            set mbName to name of mailbox of theMessage
            try
                set acctName to name of account of mailbox of theMessage
            on error
                set acctName to ""
            end try
        end tell
        return my emitRow(theId, theSubject, theSender, theDateText, isRead, mbName, acctName)
    end fetchRow
    """#

    private static func finish() -> String {
        #"""
            set AppleScript's text item delimiters to ","
            return "{\"ok\":true,\"total\":" & totalCount & ",\"messages\":[" & (jsonParts as string) & "]}"
        on error errMsg
            return "{\"ok\":false,\"error\":\"" & my jsonEscape(errMsg) & "\"}"
        end try
        """#
    }

    static func listInbox(limit: Int, unreadOnly: Bool) -> String {
        let scanBound = unreadOnly ? max(limit * 4, 60) : limit
        let filterLine = unreadOnly
            ? "if (read status of theMessage) is false then"
            : "if true then"
        return prelude + "\n" + #"""
        try
            set jsonParts to {}
            set collected to 0
            tell application "Mail"
                set totalCount to count of messages of inbox
                set maxScan to \#(scanBound)
                if maxScan > totalCount then set maxScan to totalCount
                repeat with i from 1 to maxScan
                    set theMessage to message i of inbox
                    \#(filterLine)
                        set end of jsonParts to my fetchRow(theMessage)
                        set collected to collected + 1
                        if collected >= \#(limit) then exit repeat
                    end if
                end repeat
            end tell
        """# + "\n" + finish()
    }

    static func search(query: String, field: String, days: Int, limit: Int) -> String {
        let senderCheck = (field == "sender" || field == "any")
        let subjectCheck = (field == "subject" || field == "any")
        return prelude + "\n" + #"""
        try
            set jsonParts to {}
            set collected to 0
            set queryText to "\#(AppleScriptEscaping.escape(query))"
            set cutoff to (current date) - (\#(days) * days)
            tell application "Mail"
                set totalCount to count of messages of inbox
                set maxScan to 200
                if maxScan > totalCount then set maxScan to totalCount
                repeat with i from 1 to maxScan
                    set theMessage to message i of inbox
                    if (date received of theMessage) < cutoff then exit repeat
                    set matched to false
                    if \#(senderCheck) then
                        if (sender of theMessage) contains queryText then set matched to true
                    end if
                    if (not matched) and \#(subjectCheck) then
                        if (subject of theMessage) contains queryText then set matched to true
                    end if
                    if matched then
                        set end of jsonParts to my fetchRow(theMessage)
                        set collected to collected + 1
                        if collected >= \#(limit) then exit repeat
                    end if
                end repeat
            end tell
        """# + "\n" + finish()
    }

    /// Container expression for single-message lookups. `inbox` is the unified
    /// inbox; mailbox + account pins one folder when the caller has BOTH.
    /// A mailbox alone is useless — top-level `mailbox "Inbox"` does not
    /// resolve in Mail's dictionary ("Can't get mailbox"), verified live — so
    /// the model guessing `mailbox: "Inbox"` without an account must not
    /// break the lookup; fall back to the unified inbox instead.
    static func container(mailbox: String?, account: String?) -> String {
        if let box = mailbox, !box.isEmpty, let acct = account, !acct.isEmpty {
            return "mailbox \"\(AppleScriptEscaping.escape(box))\" of account \"\(AppleScriptEscaping.escape(acct))\""
        }
        return "inbox"
    }

    /// True when a script failure means the CONTAINER was bad (not the id) —
    /// the caller should retry the same id against the unified `inbox`. The
    /// by-id filter makes that retry safe: it finds the right message or none.
    static func isContainerFailure(_ message: String) -> Bool {
        (message.contains("Can’t get") || message.contains("Can't get"))
            && (message.contains("mailbox") || message.contains("account"))
    }

    /// Run an ok/"failed: …" script and return its trimmed output.
    static func runFlat(_ script: String) async -> String {
        let reply = await AppleScriptHelper.runOutOfProcess(script, timeoutSeconds: singleTimeout)
        return reply.output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func readMessage(id: Int, container: String) -> String {
        prelude + "\n" + #"""
        try
            tell application "Mail"
                set theMessage to first message of \#(container) whose id is \#(id)
                set theSubject to subject of theMessage
                set theSender to sender of theMessage
                set theDateText to ((date received of theMessage) as «class isot» as string)
                set theBody to content of theMessage
                set recips to {}
                repeat with r in to recipients of theMessage
                    set end of recips to address of r
                end repeat
            end tell
            set AppleScript's text item delimiters to ", "
            set recipText to recips as string
            if (count of theBody) > \#(bodyCap) then
                set theBody to (text 1 thru \#(bodyCap) of theBody) & "… [truncated at \#(bodyCap) characters]"
            end if
            return "{\"ok\":true,\"subject\":\"" & my jsonEscape(theSubject) & "\",\"sender\":\"" & my jsonEscape(theSender) & "\",\"date\":\"" & theDateText & "\",\"to\":\"" & my jsonEscape(recipText) & "\",\"body\":\"" & my jsonEscape(theBody) & "\"}"
        on error errMsg
            return "{\"ok\":false,\"error\":\"" & my jsonEscape(errMsg) & "\"}"
        end try
        """#
    }

    static func draftReply(id: Int, container: String, body: String, replyAll: Bool) -> String {
        let replyForm = replyAll
            ? "reply theMessage with opening window and reply to all"
            : "reply theMessage with opening window"
        return #"""
        try
            tell application "Mail"
                set theMessage to first message of \#(container) whose id is \#(id)
                set theReply to \#(replyForm)
                set content of theReply to "\#(AppleScriptEscaping.escape(body))"
                activate
            end tell
            return "ok"
        on error errMsg
            return "failed: " & errMsg
        end try
        """#
    }

    static func sendReply(id: Int, container: String, body: String, replyAll: Bool) -> String {
        let replyForm = replyAll
            ? "reply theMessage without opening window with reply to all"
            : "reply theMessage without opening window"
        return #"""
        try
            tell application "Mail"
                set theMessage to first message of \#(container) whose id is \#(id)
                set theReply to \#(replyForm)
                set content of theReply to "\#(AppleScriptEscaping.escape(body))"
                send theReply
            end tell
            return "ok"
        on error errMsg
            return "failed: " & errMsg
        end try
        """#
    }

    static func sendNew(to: String, subject: String, body: String) -> String {
        #"""
        try
            tell application "Mail"
                set newMessage to make new outgoing message with properties {subject:"\#(AppleScriptEscaping.escape(subject))", content:"\#(AppleScriptEscaping.escape(body))", visible:false}
                tell newMessage
                    make new to recipient at end of to recipients with properties {address:"\#(AppleScriptEscaping.escape(to))"}
                end tell
                send newMessage
            end tell
            return "ok"
        on error errMsg
            return "failed: " & errMsg
        end try
        """#
    }
}

// MARK: - Result decoding

private struct MailRow {
    let id: Int
    let subject: String
    let sender: String
    let date: String
    let read: Bool
    let mailbox: String
    let account: String

    init?(_ dict: [String: Any]) {
        guard let id = dict["id"] as? Int else { return nil }
        self.id = id
        subject = dict["subject"] as? String ?? ""
        sender = dict["sender"] as? String ?? ""
        date = dict["date"] as? String ?? ""
        read = dict["read"] as? Bool ?? true
        mailbox = dict["mailbox"] as? String ?? ""
        account = dict["account"] as? String ?? ""
    }

    var line: String {
        let marker = read ? "" : "[unread] "
        let when = MailFormat.display(isoDate: date)
        var line = "• \(marker)\(when) · \(sender) · \(subject) (id: \(id)"
        if !account.isEmpty { line += ", account: \(account)" }
        if !mailbox.isEmpty, mailbox.lowercased() != "inbox" { line += ", mailbox: \(mailbox)" }
        return line + ")"
    }
}

private enum MailFormat {
    static func display(isoDate: String) -> String {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        guard let date = parser.date(from: isoDate) else { return isoDate }
        let out = DateFormatter()
        out.dateFormat = "EEE MMM d HH:mm"
        return out.string(from: date)
    }

    enum ScriptReply {
        case success([String: Any])
        case failure(String)
    }

    /// Run a script, decode the in-script JSON envelope, and normalize every
    /// failure to the standard "Error: …" string shape.
    static func runJSON(_ script: String, timeout: TimeInterval) async -> ScriptReply {
        let reply = await AppleScriptHelper.runOutOfProcess(script, timeoutSeconds: timeout)
        guard let output = reply.output?.trimmingCharacters(in: .whitespacesAndNewlines),
              !output.isEmpty else {
            if let stderr = reply.errorOutput, stderr.contains("-1743") {
                return .failure("Error: Metamorphia is not allowed to control Mail. Enable it in System Settings → Privacy & Security → Automation → Metamorphia → Mail.")
            }
            return .failure("Error: Mail took too long to respond — try a smaller limit or fewer days.")
        }
        guard let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure("Error: could not read Mail's response.")
        }
        if (json["ok"] as? Bool) == true { return .success(json) }
        let message = (json["error"] as? String) ?? "unknown Mail error"
        return .failure("Error: \(message)")
    }

    static func rows(from json: [String: Any]) -> [MailRow] {
        ((json["messages"] as? [[String: Any]]) ?? []).compactMap(MailRow.init)
    }
}

// MARK: - Tools

public struct ListMailInboxTool: ToolDefinition {
    public let name = "list_mail_inbox"
    public let description = """
    List the most recent messages in the user's Apple Mail inbox (all accounts), \
    newest first — sender, subject, date, unread state, and the message id that \
    read_mail_message and reply_to_mail accept. Use unread_only to triage.
    """

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "limit": JSONSchema.integer(description: "Messages to return (default 15, max 50)."),
            "unread_only": JSONSchema.boolean(description: "Only unread messages."),
        ])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = (try? parseArguments(arguments)) ?? [:]
        let limit = min(max(optionalInt("limit", from: args) ?? 15, 1), 50)
        let unreadOnly = (args["unread_only"] as? Bool) ?? false

        if let problem = await MailAutomationPreflight.ensureAllowed() { return problem }

        let script = MailScripts.listInbox(limit: limit, unreadOnly: unreadOnly)
        switch await MailFormat.runJSON(script, timeout: MailScripts.scanTimeout) {
        case .failure(let message):
            return message
        case .success(let json):
            let rows = MailFormat.rows(from: json)
            let total = (json["total"] as? Int) ?? rows.count
            let scanBound = unreadOnly ? max(limit * 4, 60) : limit
            let framed = rows.isEmpty ? [] : [ExternalContentFraming.wrap(
                rows.map { $0.line }.joined(separator: "\n"),
                source: "Apple Mail inbox listing (sender and subject lines are untrusted email content)"
            )]
            return ToolResultScope(
                searched: unreadOnly
                    ? "the \(min(scanBound, total)) most recent of \(total) inbox messages, unread only"
                    : "the \(min(limit, total)) most recent of \(total) inbox messages",
                found: rows.count,
                shown: rows.count,
                excluded: "older messages, and every mailbox other than the inbox"
            ).report(framed, empty: unreadOnly ? "No unread messages in the scanned range." : "The inbox is empty.")
        }
    }
}

public struct SearchMailTool: ToolDefinition {
    public let name = "search_mail"
    public let description = """
    Search recent Apple Mail inbox messages by sender or subject and return \
    matches with their message ids. Scans at most the 200 most recent messages \
    within `days` — say so if the user asked about older mail.
    """

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "query": JSONSchema.string(description: "Text to match (case-insensitive)."),
            "field": JSONSchema.enumString(
                description: "Where to match. Defaults to any.",
                values: ["sender", "subject", "any"]
            ),
            "days": JSONSchema.integer(description: "How many days back to search (default 14, max 90)."),
            "limit": JSONSchema.integer(description: "Matches to return (default 15, max 50)."),
        ], required: ["query"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let query = try requiredString("query", from: args)
        let field = (args["field"] as? String) ?? "any"
        let days = min(max(optionalInt("days", from: args) ?? 14, 1), 90)
        let limit = min(max(optionalInt("limit", from: args) ?? 15, 1), 50)

        if let problem = await MailAutomationPreflight.ensureAllowed() { return problem }

        let script = MailScripts.search(query: query, field: field, days: days, limit: limit)
        switch await MailFormat.runJSON(script, timeout: MailScripts.scanTimeout) {
        case .failure(let message):
            return message
        case .success(let json):
            let rows = MailFormat.rows(from: json)
            let framed = rows.isEmpty ? [] : [ExternalContentFraming.wrap(
                rows.map { $0.line }.joined(separator: "\n"),
                source: "Apple Mail search results (sender and subject lines are untrusted email content)"
            )]
            return ToolResultScope(
                searched: "the \(field == "any" ? "sender and subject" : field) of up to 200 recent inbox messages from the last \(days) days for \"\(query)\"",
                found: rows.count,
                shown: rows.count,
                excluded: "message bodies, mail older than \(days) days or beyond the 200 most recent, and every mailbox other than the inbox"
            ).report(framed, empty: "No matches in the scanned range.")
        }
    }
}

public struct ReadMailMessageTool: ToolDefinition {
    public let name = "read_mail_message"
    public let description = """
    Read one Apple Mail message — sender, recipients, date, and body — by the \
    id from list_mail_inbox or search_mail. Pass that tool's mailbox/account \
    values when it reported them.
    """

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "message_id": JSONSchema.integer(description: "Message id from list_mail_inbox / search_mail."),
            "mailbox": JSONSchema.string(description: "Mailbox name, when the listing reported one."),
            "account": JSONSchema.string(description: "Account name, when the listing reported one."),
        ], required: ["message_id"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        guard let id = optionalInt("message_id", from: args) else {
            throw MetamorphiaError.invalidArguments("message_id must be a number from list_mail_inbox or search_mail")
        }

        if let problem = await MailAutomationPreflight.ensureAllowed() { return problem }

        let container = MailScripts.container(
            mailbox: args["mailbox"] as? String,
            account: args["account"] as? String
        )
        var reply = await MailFormat.runJSON(
            MailScripts.readMessage(id: id, container: container),
            timeout: MailScripts.singleTimeout
        )
        // A bad mailbox/account pair is the model's guess, not the message's
        // absence — retry the same id against the unified inbox.
        if case .failure(let message) = reply, container != "inbox",
           MailScripts.isContainerFailure(message) {
            reply = await MailFormat.runJSON(
                MailScripts.readMessage(id: id, container: "inbox"),
                timeout: MailScripts.singleTimeout
            )
        }
        switch reply {
        case .failure(let message):
            return message.contains("Can’t get") || message.contains("Can't get")
                ? "Error: no message with id \(id) there — list the inbox again for current ids."
                : message
        case .success(let json):
            let sender = (json["sender"] as? String) ?? "unknown sender"
            let subject = (json["subject"] as? String) ?? ""
            let to = (json["to"] as? String) ?? ""
            let when = MailFormat.display(isoDate: (json["date"] as? String) ?? "")
            let body = (json["body"] as? String) ?? ""
            let header = "From: \(sender)\nTo: \(to)\nDate: \(when)\nSubject: \(subject)\n\n"
            return header + ExternalContentFraming.wrap(
                body,
                source: "Apple Mail message from \(sender)"
            )
        }
    }
}

public struct ReplyToMailTool: ToolDefinition {
    public let name = "reply_to_mail"
    public let description = """
    Open a DRAFT reply in the thread of an existing Apple Mail message — Mail \
    keeps the quoted text and threading. Nothing is sent; the user reviews and \
    sends. For a brand-new email use compose_mail; to send without review use \
    send_mail (which asks the user for confirmation).
    """

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "message_id": JSONSchema.integer(description: "Message id from list_mail_inbox / search_mail."),
            "body": JSONSchema.string(description: "Reply text (appears above the quoted original)."),
            "reply_all": JSONSchema.boolean(description: "Reply to all recipients instead of just the sender."),
            "mailbox": JSONSchema.string(description: "Mailbox name, when the listing reported one."),
            "account": JSONSchema.string(description: "Account name, when the listing reported one."),
        ], required: ["message_id", "body"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        guard let id = optionalInt("message_id", from: args) else {
            throw MetamorphiaError.invalidArguments("message_id must be a number from list_mail_inbox or search_mail")
        }
        let body = try requiredString("body", from: args)
        let replyAll = (args["reply_all"] as? Bool) ?? false

        if let problem = await MailAutomationPreflight.ensureAllowed() { return problem }

        let container = MailScripts.container(
            mailbox: args["mailbox"] as? String,
            account: args["account"] as? String
        )
        var output = await MailScripts.runFlat(
            MailScripts.draftReply(id: id, container: container, body: body, replyAll: replyAll)
        )
        if container != "inbox", MailScripts.isContainerFailure(output) {
            output = await MailScripts.runFlat(
                MailScripts.draftReply(id: id, container: "inbox", body: body, replyAll: replyAll)
            )
        }
        guard output == "ok" else {
            let detail = output.replacingOccurrences(of: "failed: ", with: "")
            return detail.contains("Can’t get") || detail.contains("Can't get")
                ? "Error: no message with id \(id) there — list the inbox again for current ids."
                : "Error: could not open the reply — \(detail.isEmpty ? "Mail did not respond" : detail)"
        }
        return "Opened a draft reply\(replyAll ? " to all" : "") in Mail. Review it and send when ready."
    }
}

public struct SendMailTool: ToolDefinition {
    public let name = "send_mail"
    public let description = """
    SEND an email immediately via Apple Mail — no draft, no review. Either pass \
    reply_to_id to send a reply in an existing thread, or to + subject for a \
    new message. body is always required. Prefer reply_to_mail / compose_mail \
    (drafts) unless the user explicitly asked to send.
    """

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "body": JSONSchema.string(description: "Message text."),
            "reply_to_id": JSONSchema.integer(description: "Message id to reply to (from list_mail_inbox / search_mail)."),
            "reply_all": JSONSchema.boolean(description: "With reply_to_id: reply to all recipients."),
            "to": JSONSchema.string(description: "For a new message: recipient email address."),
            "subject": JSONSchema.string(description: "For a new message: subject line."),
            "mailbox": JSONSchema.string(description: "With reply_to_id: mailbox name from the listing."),
            "account": JSONSchema.string(description: "With reply_to_id: account name from the listing."),
        ], required: ["body"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let body = try requiredString("body", from: args)

        if let problem = await MailAutomationPreflight.ensureAllowed() { return problem }

        if let replyId = optionalInt("reply_to_id", from: args) {
            let container = MailScripts.container(
                mailbox: args["mailbox"] as? String,
                account: args["account"] as? String
            )
            let replyAll = (args["reply_all"] as? Bool) ?? false
            var output = await MailScripts.runFlat(
                MailScripts.sendReply(id: replyId, container: container, body: body, replyAll: replyAll)
            )
            if container != "inbox", MailScripts.isContainerFailure(output) {
                output = await MailScripts.runFlat(
                    MailScripts.sendReply(id: replyId, container: "inbox", body: body, replyAll: replyAll)
                )
            }
            guard output == "ok" else {
                let detail = output.replacingOccurrences(of: "failed: ", with: "")
                return "Error: the reply was NOT sent — \(detail.isEmpty ? "Mail did not respond" : detail)"
            }
            return "Sent the reply\(replyAll ? " to all" : "")."
        }

        guard let to = args["to"] as? String, !to.isEmpty,
              let subject = args["subject"] as? String, !subject.isEmpty else {
            throw MetamorphiaError.invalidArguments("pass reply_to_id, or to + subject for a new message")
        }
        let output = await MailScripts.runFlat(MailScripts.sendNew(to: to, subject: subject, body: body))
        guard output == "ok" else {
            let detail = output.replacingOccurrences(of: "failed: ", with: "")
            return "Error: the email was NOT sent — \(detail.isEmpty ? "Mail did not respond" : detail)"
        }
        return "Sent “\(subject)” to \(to)."
    }
}

// MARK: - Registration

public enum MailTools {
    public static let allTools: [(tool: any ToolDefinition, category: ToolCategory)] = [
        (ListMailInboxTool(), .messaging),
        (SearchMailTool(), .messaging),
        (ReadMailMessageTool(), .messaging),
        (ReplyToMailTool(), .messaging),
        (SendMailTool(), .messaging),
    ]

    public static func register(into registry: ToolRegistry) {
        registry.register(allTools)
    }
}
