import Foundation

/// The one date vocabulary agent tools accept. Tool descriptions tell the
/// model to resolve relative phrases ("tomorrow morning", "in 2 hours") to one
/// of these absolute local forms before calling.
public enum AgentDateParsing {
    public static func parse(_ string: String) -> Date? {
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

    /// True when the string carried a time-of-day component (not date-only).
    public static func includesTime(_ string: String) -> Bool {
        string.contains(":")
    }
}

/// Decides how a finished background run reaches the user. Pure so the truth
/// table is testable; the app wires the inputs (DND, live-run state, idle,
/// attention).
public enum BackgroundDeliveryPolicy {
    public enum Decision: Equatable {
        /// A user run is streaming — touch nothing, keep the result queued.
        case hold
        /// User is present but protected (DND / deep in flow): transcript +
        /// pulse chip only, no card. The card stays queued.
        case deliverQuiet
        /// Free to show everything, including the notch card.
        case deliverAll
    }

    /// `flowAttentionFloor` is deliberately above ProposalLoop's speculative
    /// band — these are results the user asked for, so only clear deep-focus
    /// suppresses the card.
    public static func decide(
        dndActive: Bool,
        isUserRunInFlight: Bool,
        idleSeconds: TimeInterval,
        attentionScore: Double,
        flowIdleCeiling: TimeInterval = 20,
        flowAttentionFloor: Double = 0.85
    ) -> Decision {
        if isUserRunInFlight { return .hold }
        if dndActive { return .deliverQuiet }
        if idleSeconds < flowIdleCeiling && attentionScore >= flowAttentionFloor {
            return .deliverQuiet
        }
        return .deliverAll
    }
}
