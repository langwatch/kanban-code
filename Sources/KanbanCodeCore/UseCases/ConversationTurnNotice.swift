import Foundation
import KanbanCodeRemoteKit

/// The notice Kanban writes into a conversation when the agent's turn ended
/// on an error before it answered there (docs/conversations.md), so the
/// human does not wait on a reply that is not coming.
public enum ConversationTurnNotice {
    /// Why the agent could not answer.
    public enum Failure: Equatable, Sendable {
        /// The turn ended on this error, as rush words it.
        case failed(String)
        /// The assistant stopped on its plan's usage limit.
        case usageLimit(RemoteUsageLimit)
        /// The session ended before it answered.
        case stopped
    }

    /// How long a delivered message gets before a failure counts for it:
    /// rush takes a moment to deliver it and clear the last turn's error.
    public static let grace: TimeInterval = 5
    /// Older messages get no notice: a failure found long after is news
    /// to no one, and a first run would otherwise flag old conversations.
    public static let maxAge: TimeInterval = 24 * 60 * 60
    /// How much of the error a notice keeps.
    public static let errorLimit = 240

    /// The id of the notice that answers human message `messageId`, so it
    /// is written once however many passes find it.
    public static func id(answering messageId: String) -> String {
        "notice-\(messageId)"
    }

    /// Why the agent will not answer `message`, the human's last message
    /// of a conversation, or nil while an answer may still come.
    ///
    /// - error: the error the session's last turn ended on, with when rush
    ///   last changed the session. It counts only from after the message,
    ///   since rush clears it when it delivers one.
    /// - limit: the usage limit the session stopped on, while it holds.
    /// - stopped: the session ended after the message was delivered.
    public static func failure(for message: RemoteConversationMessage, error: RushTurnError?,
                               limit: RemoteUsageLimit?, stopped: Bool, now: Date = .now) -> Failure? {
        guard message.role == .human else { return nil }
        let age = now.timeIntervalSince(message.at)
        guard age >= grace, age <= maxAge else { return nil }
        if let error, let at = error.at, at >= message.at {
            return .failed(error.text)
        }
        if let limit, limit.isActive(at: now) { return .usageLimit(limit) }
        if stopped { return .stopped }
        return nil
    }

    /// The notice, e.g. "Claude Code could not answer: its login expired.
    /// Your message was not answered."
    public static func text(_ failure: Failure, assistant: String = "The agent", now: Date = .now,
                            timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        let why: String
        switch failure {
        case .failed(let error):
            why = reason(error)
        case .usageLimit(let limit):
            let reached = [limit.windowName, "usage limit reached"].compactMap { $0 }.joined(separator: " ")
            if let resetsAt = limit.resetsAt {
                why = "\(reached), resets \(RemoteUsageLimit.resetText(resetsAt, now: now, timeZone: timeZone, locale: locale))"
            } else {
                why = reached
            }
        case .stopped:
            why = "its session stopped before it replied"
        }
        return "\(assistant) could not answer: \(why). Your message was not answered."
    }

    /// The error in a few words: the known ones said plainly, the rest
    /// as rush gave them, on one line and cut to `errorLimit`.
    public static func reason(_ error: String) -> String {
        var text = error.split(whereSeparator: \.isNewline).first.map(String.init) ?? error
        text = text.trimmingCharacters(in: .whitespaces)
        let lower = text.lowercased()
        if lower.contains("past due") || lower.contains("can't use your claude subscription")
            || lower.contains("cannot use your claude subscription") {
            return "Claude Code can't use your Claude subscription (payment past due)"
        }
        if lower.contains("access token has expired") || lower.contains("oauth token has expired") {
            return "its login expired, sign in again"
        }
        for prefix in ["log in to continue: ", "API Error: "] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        if lower.hasPrefix("not signed in") || lower.hasPrefix("not logged in") {
            return "it is not signed in"
        }
        if lower.contains("invalid api key") || lower.contains("failed to authenticate") || lower.hasPrefix("log in to continue") {
            return "it is not signed in (\(clip(text)))"
        }
        if lower.contains("rate limit") || lower.contains("429") || lower.contains("overloaded") {
            return "the model provider is rate limiting it (\(clip(text)))"
        }
        return clip(text)
    }

    private static func clip(_ text: String) -> String {
        var text = text.trimmingCharacters(in: .whitespaces)
        while let last = text.last, last == "." { text.removeLast() }
        guard text.count > errorLimit else { return text }
        return String(text.prefix(errorLimit - 1)) + "…"
    }
}
