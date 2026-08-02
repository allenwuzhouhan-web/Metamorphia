/*
 * Metamorphia
 * Apple-native tool pack.
 *
 * Tools that reach macOS's own apps and frameworks directly — Maps, Contacts,
 * Reminders, Notes, Mail, Messages, Shortcuts, Spotlight — instead of routing
 * the user through a browser. Everything here runs locally; nothing leaves
 * the machine.
 *
 * Registered by `MetamorphiaBootstrap.configure()`.
 */

import Foundation
import AppKit
import Contacts
import EventKit
import MapKit
import MetamorphiaAgentKit

// MARK: - Shared helpers

private enum NativeAppLauncher {
    /// Open a URL with a SPECIFIC app bundle, bypassing the default handler.
    /// `maps.apple.com` links otherwise land in whatever browser is default —
    /// which is exactly the "opened Apple Maps in Chrome" failure.
    @MainActor
    static func open(_ url: URL, withBundleID bundleID: String) -> Bool {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return NSWorkspace.shared.open(url)
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: config)
        return true
    }

    static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
    }
}

// MARK: - Maps

/// Open turn-by-turn directions in the native Maps app.
public struct MapsDirectionsTool: ToolDefinition {
    public let name = "maps_directions"
    public let description = "Open directions between two places in the native Apple Maps app (NOT a browser). Use whenever the user asks to plan a route, get directions, or navigate somewhere."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "destination": JSONSchema.string(description: "Destination address or place name, e.g. 'Munich, Germany'."),
            "origin": JSONSchema.string(description: "Starting address or place name. Omit to route from the user's current location."),
            "mode": JSONSchema.enumString(
                description: "Travel mode. Defaults to driving.",
                values: ["driving", "walking", "transit"]
            ),
        ], required: ["destination"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let destination = try requiredString("destination", from: args)
        let origin = args["origin"] as? String
        let mode = (args["mode"] as? String) ?? "driving"
        let flag: String
        switch mode {
        case "walking": flag = "w"
        case "transit": flag = "r"
        default: flag = "d"
        }

        var components = "maps://?daddr=\(NativeAppLauncher.encode(destination))&dirflg=\(flag)"
        if let origin, !origin.isEmpty {
            components += "&saddr=\(NativeAppLauncher.encode(origin))"
        }
        guard let url = URL(string: components) else {
            return "Error: could not build a Maps URL for '\(destination)'."
        }

        let opened = await MainActor.run {
            NativeAppLauncher.open(url, withBundleID: "com.apple.Maps")
        }
        guard opened else { return "Error: could not open the Maps app." }
        let from = origin.map { "from \($0) " } ?? ""
        return "Opened \(mode) directions \(from)to \(destination) in Apple Maps."
    }
}

/// Search for places WITHOUT opening an app — returns structured results the
/// agent can reason about (addresses, coordinates, phone numbers).
public struct MapsSearchTool: ToolDefinition {
    public let name = "maps_search"
    public let description = "Search Apple Maps for places (restaurants, shops, landmarks, addresses) and return structured results — name, address, coordinates, phone, category — without opening any app. Optionally bias results near a place."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "query": JSONSchema.string(description: "What to search for, e.g. 'coffee', 'Eiffel Tower', 'pharmacy'."),
            "near": JSONSchema.string(description: "Optional place to search near, e.g. 'Munich, Germany'."),
            "limit": JSONSchema.integer(description: "Maximum results (default 8, max 25)."),
        ], required: ["query"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let query = try requiredString("query", from: args)
        let limit = min(max(optionalInt("limit", from: args) ?? 8, 1), 25)

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query

        // Bias the search region to `near` when supplied.
        if let near = args["near"] as? String, !near.isEmpty,
           let placemark = try? await CLGeocoder().geocodeAddressString(near).first,
           let location = placemark.location {
            request.region = MKCoordinateRegion(
                center: location.coordinate,
                latitudinalMeters: 30_000, longitudinalMeters: 30_000
            )
        }

        let response: MKLocalSearch.Response
        do {
            response = try await MKLocalSearch(request: request).start()
        } catch {
            return "Error: map search failed — \(error.localizedDescription)"
        }

        let lines = response.mapItems.prefix(limit).map { item -> String in
            let placemark = item.placemark
            var parts: [String] = [item.name ?? "Unnamed"]
            let address = [placemark.thoroughfare, placemark.locality, placemark.country]
                .compactMap { $0 }.joined(separator: ", ")
            if !address.isEmpty { parts.append(address) }
            if let phone = item.phoneNumber { parts.append(phone) }
            let coordinate = placemark.coordinate
            parts.append(String(format: "%.4f,%.4f", coordinate.latitude, coordinate.longitude))
            return "• " + parts.joined(separator: " · ")
        }
        return ToolResultScope(
            searched: "Apple Maps for \"\(query)\"" + ((args["near"] as? String).map { " near \($0)" } ?? ""),
            found: response.mapItems.count,
            shown: lines.count
        ).report(lines, empty: "No places found.")
    }
}

// MARK: - Contacts

public struct ContactsSearchTool: ToolDefinition {
    public let name = "contacts_search"
    public let description = "Search the user's Contacts for a person and return their phone numbers, email addresses, and organization. Use before messaging or emailing someone by name."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "name": JSONSchema.string(description: "Full or partial name to look up."),
        ], required: ["name"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let name = try requiredString("name", from: args)

        let store = CNContactStore()
        let status = CNContactStore.authorizationStatus(for: .contacts)
        if status == .notDetermined {
            _ = try? await store.requestAccess(for: .contacts)
        }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
            return "Contacts access is not granted. Allow it in System Settings → Privacy & Security → Contacts, then try again."
        }

        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey, CNContactFamilyNameKey, CNContactOrganizationNameKey,
            CNContactPhoneNumbersKey, CNContactEmailAddressesKey,
        ].map { $0 as CNKeyDescriptor }

        let predicate = CNContact.predicateForContacts(matchingName: name)
        let contacts: [CNContact]
        do {
            contacts = try store.unifiedContacts(matching: predicate, keysToFetch: keys)
        } catch {
            return "Error: contact lookup failed — \(error.localizedDescription)"
        }
        let lines = contacts.prefix(10).map { contact -> String in
            var parts = ["\(contact.givenName) \(contact.familyName)".trimmingCharacters(in: .whitespaces)]
            if !contact.organizationName.isEmpty { parts.append(contact.organizationName) }
            let phones = contact.phoneNumbers.map(\.value.stringValue)
            let emails = contact.emailAddresses.map { String($0.value) }
            if !phones.isEmpty { parts.append("tel: " + phones.joined(separator: ", ")) }
            if !emails.isEmpty { parts.append("email: " + emails.joined(separator: ", ")) }
            return "• " + parts.joined(separator: " · ")
        }
        return ToolResultScope(
            searched: "Contacts for a name matching \"\(name)\"",
            found: contacts.count,
            shown: lines.count
        ).report(lines, empty: "No contacts matched.")
    }
}

// MARK: - Reminders

public struct CreateReminderTool: ToolDefinition {
    public let name = "create_reminder"
    public let description = "Create a reminder in the user's Reminders app, optionally with a due date and time."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "title": JSONSchema.string(description: "What to be reminded about."),
            "due": JSONSchema.string(description: "Optional due date/time, ISO-8601 like '2026-08-16 09:00' or '2026-08-16'."),
            "notes": JSONSchema.string(description: "Optional extra detail."),
        ], required: ["title"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let title = try requiredString("title", from: args)

        let store = EKEventStore()
        if EKEventStore.authorizationStatus(for: .reminder) == .notDetermined {
            _ = try? await store.requestFullAccessToReminders()
        }
        let status = EKEventStore.authorizationStatus(for: .reminder)
        guard status == .fullAccess || status == .authorized else {
            return "Reminders access is not granted. Allow it in System Settings → Privacy & Security → Reminders, then try again."
        }
        guard let list = store.defaultCalendarForNewReminders() else {
            return "Error: no default Reminders list is configured."
        }

        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.calendar = list
        reminder.notes = args["notes"] as? String

        var dueDescription = ""
        if let due = args["due"] as? String, !due.isEmpty {
            if let date = Self.parseDate(due) {
                reminder.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute], from: date
                )
                dueDescription = " due \(due)"
            } else {
                return "Error: could not read '\(due)' as a date. Use YYYY-MM-DD or 'YYYY-MM-DD HH:mm'."
            }
        }

        do {
            try store.save(reminder, commit: true)
        } catch {
            return "Error: could not save the reminder — \(error.localizedDescription)"
        }
        return "Added reminder “\(title)”\(dueDescription) to \(list.title)."
    }

    static func parseDate(_ string: String) -> Date? {
        let formats = ["yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd"]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: string) { return date }
        }
        return nil
    }
}

public struct ListRemindersTool: ToolDefinition {
    public let name = "list_reminders"
    public let description = "List the user's incomplete reminders."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "limit": JSONSchema.integer(description: "Maximum reminders to return (default 20)."),
        ])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = (try? parseArguments(arguments)) ?? [:]
        let limit = min(max(optionalInt("limit", from: args) ?? 20, 1), 100)

        let store = EKEventStore()
        if EKEventStore.authorizationStatus(for: .reminder) == .notDetermined {
            _ = try? await store.requestFullAccessToReminders()
        }
        let status = EKEventStore.authorizationStatus(for: .reminder)
        guard status == .fullAccess || status == .authorized else {
            return "Reminders access is not granted. Allow it in System Settings → Privacy & Security → Reminders."
        }

        let predicate = store.predicateForIncompleteReminders(
            withDueDateStarting: nil, ending: nil, calendars: nil
        )
        let reminders: [EKReminder] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { continuation.resume(returning: $0 ?? []) }
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE MMM d HH:mm"
        let lines = reminders.prefix(limit).map { reminder -> String in
            var line = "• \(reminder.title ?? "Untitled")"
            if let due = reminder.dueDateComponents?.date {
                line += " — due \(formatter.string(from: due))"
            }
            return line
        }
        return ToolResultScope(
            searched: "every reminder list for incomplete reminders",
            found: reminders.count,
            shown: lines.count,
            excluded: "completed reminders"
        ).report(lines, empty: "No incomplete reminders.")
    }
}

// MARK: - Notes / Mail / Messages (native apps via AppleScript)

public struct CreateAppleNoteTool: ToolDefinition {
    public let name = "create_apple_note"
    public let description = "Create a note in Apple Notes with a title and body."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "title": JSONSchema.string(description: "Note title."),
            "body": JSONSchema.string(description: "Note body text."),
        ], required: ["title", "body"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let title = try requiredString("title", from: args)
        let body = try requiredString("body", from: args)
        let script = """
        tell application "Notes"
            tell account 1
                make new note at folder "Notes" with properties {name:"\(AppleScriptEscaping.escape(title))", body:"\(AppleScriptEscaping.escape(body))"}
            end tell
        end tell
        """
        _ = try await AppleScriptHelper.executeVoid(script)
        return "Created the note “\(title)” in Apple Notes."
    }
}

public struct ComposeMailTool: ToolDefinition {
    public let name = "compose_mail"
    public let description = "Open a pre-filled draft email in Apple Mail. Creates a DRAFT for the user to review — it does not send."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "to": JSONSchema.string(description: "Recipient email address."),
            "subject": JSONSchema.string(description: "Subject line."),
            "body": JSONSchema.string(description: "Message body."),
        ], required: ["to", "subject", "body"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let to = try requiredString("to", from: args)
        let subject = try requiredString("subject", from: args)
        let body = try requiredString("body", from: args)
        let script = """
        tell application "Mail"
            set newMessage to make new outgoing message with properties {subject:"\(AppleScriptEscaping.escape(subject))", content:"\(AppleScriptEscaping.escape(body))", visible:true}
            tell newMessage
                make new to recipient at end of to recipients with properties {address:"\(AppleScriptEscaping.escape(to))"}
            end tell
            activate
        end tell
        """
        _ = try await AppleScriptHelper.executeVoid(script)
        return "Opened a draft email to \(to) in Mail. Review it and send when ready."
    }
}

public struct SendMessageTool: ToolDefinition {
    public let name = "send_imessage"
    public let description = "Send an iMessage/SMS via the Messages app to a phone number or Apple ID. This sends immediately — confirm the recipient first."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "recipient": JSONSchema.string(description: "Phone number or Apple ID to send to."),
            "message": JSONSchema.string(description: "Message text."),
        ], required: ["recipient", "message"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let recipient = try requiredString("recipient", from: args)
        let message = try requiredString("message", from: args)
        let script = """
        tell application "Messages"
            set targetService to 1st service whose service type = iMessage
            set targetBuddy to buddy "\(AppleScriptEscaping.escape(recipient))" of targetService
            send "\(AppleScriptEscaping.escape(message))" to targetBuddy
        end tell
        """
        _ = try await AppleScriptHelper.executeVoid(script)
        return "Sent to \(recipient)."
    }
}

// MARK: - Shortcuts

public struct ListAppleShortcutsTool: ToolDefinition {
    public let name = "list_apple_shortcuts"
    public let description = "List the user's Shortcuts (from the Shortcuts app). Each one is an automation the user already built and can be run with run_apple_shortcut."

    public var parameters: [String: Any] { JSONSchema.object(properties: [:]) }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let output = try ShortcutsCLI.run(["list"])
        let names = output.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        let lines = names.prefix(80).map { "• \($0)" }
        return ToolResultScope(
            searched: "the Shortcuts app",
            found: names.count,
            shown: lines.count
        ).report(lines, empty: "No shortcuts found.")
    }
}

public struct RunAppleShortcutTool: ToolDefinition {
    public let name = "run_apple_shortcut"
    public let description = "Run one of the user's Shortcuts by name, optionally passing text input, and return its output. Use list_apple_shortcuts first to see what exists."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "name": JSONSchema.string(description: "Exact shortcut name."),
            "input": JSONSchema.string(description: "Optional text input to pass to the shortcut."),
        ], required: ["name"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let name = try requiredString("name", from: args)
        var argv = ["run", name]
        if let input = args["input"] as? String, !input.isEmpty {
            argv += ["-i", "-"]
            let output = try ShortcutsCLI.run(argv, stdin: input, captureOutput: true)
            return output.isEmpty ? "Ran shortcut “\(name)”." : output
        }
        argv += ["-o", "-"]
        let output = try ShortcutsCLI.run(argv, captureOutput: true)
        return output.isEmpty ? "Ran shortcut “\(name)”." : output
    }
}

private enum ShortcutsCLI {
    @discardableResult
    static func run(_ arguments: [String], stdin: String? = nil, captureOutput: Bool = true) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        if let stdin {
            let inPipe = Pipe()
            process.standardInput = inPipe
            try process.run()
            inPipe.fileHandleForWriting.write(Data(stdin.utf8))
            inPipe.fileHandleForWriting.closeFile()
        } else {
            try process.run()
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let message = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown error"
            throw MetamorphiaError.invalidArguments("shortcuts failed: \(message)")
        }
        return (String(data: data, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Spotlight

public struct SpotlightSearchTool: ToolDefinition {
    public let name = "spotlight_search"
    public let description = "Search the user's files with Spotlight — the same index Cmd-Space uses. Matches file names AND contents, so it finds documents by what's inside them."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "query": JSONSchema.string(description: "Words to search for."),
            "limit": JSONSchema.integer(description: "Maximum files to return (default 15, max 50)."),
        ], required: ["query"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let query = try requiredString("query", from: args)
        let limit = min(max(optionalInt("limit", from: args) ?? 15, 1), 50)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = ["-onlyin", NSHomeDirectory(), query]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let paths = (String(data: data, encoding: .utf8) ?? "")
            .split(separator: "\n").map(String.init)
        let lines = paths.prefix(limit).map { "• \($0)" }
        return ToolResultScope(
            searched: "Spotlight under \(NSHomeDirectory()) for \"\(query)\"",
            found: paths.count,
            shown: lines.count,
            excluded: "anything outside the home folder, and anything Spotlight has not indexed"
        ).report(lines, empty: "Spotlight found nothing.")
    }
}

// MARK: - AppleScript string escaping

enum AppleScriptEscaping {
    /// Escape for embedding inside an AppleScript double-quoted literal.
    static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}

// MARK: - Registration

public enum AppleNativeTools {
    public static let allTools: [(tool: any ToolDefinition, category: ToolCategory)] = [
        (MapsDirectionsTool(), .productivity),
        (MapsSearchTool(), .productivity),
        (ContactsSearchTool(), .messaging),
        (CreateReminderTool(), .scheduler),
        (ListRemindersTool(), .scheduler),
        (CreateAppleNoteTool(), .productivity),
        (ComposeMailTool(), .messaging),
        (SendMessageTool(), .messaging),
        (ListAppleShortcutsTool(), .automation),
        (RunAppleShortcutTool(), .automation),
        (SpotlightSearchTool(), .fileSearch),
    ]

    public static func register(into registry: ToolRegistry) {
        registry.register(allTools)
    }
}
