import Foundation
import KanbanCodeRemoteKit

/// A tmux session discovered via `tmux list-sessions`.
public struct TmuxSession: Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let path: String // session_path
    public let attached: Bool
    /// A rush host's queued messages; nil for tmux sessions.
    public let rushQueue: [String]?
    /// What a blocked rush host waits on (see `RushSessionInfo.needs`).
    public let rushNeeds: String?
    /// The usage limit a rush host's assistant stopped on, while it holds.
    public let rushLimit: RemoteUsageLimit?
    /// The error a rush host's last turn ended on, while no turn runs.
    public let rushError: RushTurnError?
    /// The conversation a rush host runs now, for an agent that names its
    /// own (Codex starts a thread of its own id, and its TUI can move on to
    /// a new one). Nil for Claude hosts, which keep the id they started
    /// with, and for tmux sessions.
    public let rushSessionId: String?

    public init(name: String, path: String, attached: Bool = false, rushQueue: [String]? = nil, rushNeeds: String? = nil,
                rushLimit: RemoteUsageLimit? = nil, rushSessionId: String? = nil, rushError: RushTurnError? = nil) {
        self.name = name
        self.path = path
        self.attached = attached
        self.rushQueue = rushQueue
        self.rushNeeds = rushNeeds
        self.rushLimit = rushLimit
        self.rushSessionId = rushSessionId
        self.rushError = rushError
    }
}
