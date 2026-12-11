import Foundation

extension CodingAssistant {
    /// The agent kind rush runs this assistant as (`rush session start
    /// --agent`), or nil when cards of this assistant do not run on rush.
    public var rushAgent: String? {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        default: nil
        }
    }

    /// The `--permission-mode` that lets the assistant run without asking.
    /// rush takes Claude's own mode name for Claude; for Codex it knows
    /// read-only, auto and full-access, and only full-access can write.
    public var rushFullAccessMode: String {
        self == .codex ? "full-access" : "bypassPermissions"
    }
}

/// Decides whether a card's session runs on rush, and builds the
/// `rush session start` request for it.
public enum RushLaunchPlanner {
    /// Why a card set to rush still runs on tmux, or nil when it runs on rush.
    public enum Fallback: Equatable, Sendable {
        case unsupportedAssistant
        case remote
        case commandOverride
        case notInstalled

        public var reason: String {
            switch self {
            case .unsupportedAssistant: "only Claude Code and Codex cards run on rush"
            case .remote: "remote cards run on tmux"
            case .commandOverride: "a custom command runs on tmux"
            case .notInstalled: "rush is not installed"
            }
        }
    }

    public enum Choice: Equatable, Sendable {
        case tmux
        case rush
        /// The card is set to rush but runs on tmux.
        case fallback(Fallback)
    }

    public static func choose(
        assistant: CodingAssistant,
        runtime: SessionRuntime,
        remote: Bool,
        commandOverride: String?,
        rushInstalled: Bool
    ) -> Choice {
        guard runtime == .rush else { return .tmux }
        if assistant.rushAgent == nil { return .fallback(.unsupportedAssistant) }
        if remote { return .fallback(.remote) }
        if let commandOverride, !commandOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .fallback(.commandOverride)
        }
        if !rushInstalled { return .fallback(.notInstalled) }
        return .rush
    }

    /// The command rush runs in place of the assistant's CLI (`claude`,
    /// `codex`), or nil when the plain CLI does. A command template or an
    /// API service launcher wraps the CLI, so rush gets a script that runs
    /// the wrapped command with rush's own arguments appended.
    public static func wrapperCommand(template: String?, service: APIService?,
                                      assistant: CodingAssistant = .claude) -> String? {
        var parts: [String] = []
        if let launcher = service?.launcherPrefix { parts.append(launcher) }
        parts.append(assistant.cliCommand)
        if service?.launcherPrefix != nil { parts.append("--") }
        let bare = parts.joined(separator: " ")
        let wrapped = CodingAssistant.applyCommandTemplate(bare, template: template)
        return wrapped == assistant.cliCommand ? nil : wrapped
    }

    /// What rush runs in place of the assistant's CLI: the wrapper script
    /// when there is one, else the absolute path of the CLI on this machine,
    /// so a host that rush restarts later from a process with a bare PATH
    /// still finds it. Nil when the host runs on another machine or the CLI
    /// is not found here; rush then looks it up on its own PATH.
    public static func binary(
        wrapper: String?,
        remote: Bool,
        assistant: CodingAssistant = .claude,
        findExecutable: (String) -> String?
    ) -> String? {
        if let wrapper { return wrapper }
        guard !remote else { return nil }
        return findExecutable(assistant.cliCommand)
    }

    /// A shell script that runs `command` with the arguments it is given.
    public static func wrapperScript(command: String) -> String {
        "#!/bin/sh\nexec \(command) \"$@\"\n"
    }

    /// Environment the hosted assistant gets. `KANBAN_CARD_ID` tells the
    /// kanban CLI inside the session which card it runs in.
    public static func environment(cardId: String, extraEnv: [String: String]) -> [String: String] {
        var env = extraEnv
        env["KANBAN_CARD_ID"] = cardId
        return env
    }

    public static func request(
        cardId: String,
        cwd: String,
        sessionId: String,
        resume: Bool,
        name: String?,
        prompt: String?,
        imagePaths: [String],
        extraEnv: [String: String],
        skipPermissions: Bool,
        model: String?,
        binary: String?,
        assistant: CodingAssistant = .claude
    ) -> RushStartRequest {
        RushStartRequest(
            agent: assistant.rushAgent ?? "claude",
            cwd: cwd,
            sessionId: sessionId,
            resume: resume,
            name: name,
            prompt: prompt,
            imagePaths: imagePaths,
            env: environment(cardId: cardId, extraEnv: extraEnv),
            model: model,
            permissionMode: skipPermissions ? assistant.rushFullAccessMode : nil,
            binary: binary,
            meta: ["kanban_card": cardId, RushSessionName.metaKey: RushSessionName.name(sessionId: sessionId)]
        )
    }
}
