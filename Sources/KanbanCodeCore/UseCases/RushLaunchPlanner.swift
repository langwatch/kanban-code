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
        case wrappedCLI

        public var reason: String {
            switch self {
            case .unsupportedAssistant: "only Claude Code and Codex cards run on rush"
            case .remote: "remote cards run on tmux"
            case .commandOverride: "a custom command runs on tmux"
            case .notInstalled: "rush is not installed"
            case .wrappedCLI: "a command template or API service runs on tmux on that machine"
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

// MARK: - "Run in" of the New Task dialog

/// What the New Task dialog's "Run in" row offers for a card, and the
/// command its preview shows, from the same rules the launch follows.
public enum RunInPlanner {
    /// Where the card is about to run.
    public enum Target: Equatable, Sendable {
        /// This master. `rushInstalled` is whether rush is on this machine.
        case here(machineDefault: SessionRuntime, rushInstalled: Bool)
        /// An ssh machine this master drives. The runtime comes from this
        /// master's settings; a command template or API service that wraps
        /// the CLI keeps it on tmux there.
        case sshMachine(machineDefault: SessionRuntime, wrapsCLI: Bool)
        /// A machine that runs a master of its own, which decides. Its
        /// default is nil when it did not say.
        case peerMaster(machineDefault: SessionRuntime?)
        /// A remote that only runs tmux: a boxd machine, or a mutagen remote.
        case tmuxOnly(reason: String)
    }

    public struct Plan: Equatable, Sendable {
        /// False when the row has nothing to offer: the assistant never
        /// runs on rush.
        public var visible: Bool
        /// Why the picker is off, or nil when it can be changed.
        public var disabledReason: String?
        /// The target's own runtime for the assistant, nil when unknown.
        public var machineDefault: SessionRuntime?
        /// What the launch will run: `.rush`, `.tmux`, or a fallback to
        /// tmux with its reason. nil when it depends on a machine default
        /// the app does not know.
        public var choice: RushLaunchPlanner.Choice?

        /// The label of the "machine default" entry of the picker.
        public var defaultLabel: String {
            guard let machineDefault else { return "Machine default" }
            return "\(machineDefault.displayName) (machine default)"
        }

        /// True when the command preview shows `rush session start`.
        public var runsOnRush: Bool { choice == .rush }
    }

    public static func plan(
        assistant: CodingAssistant,
        override: SessionRuntime?,
        target: Target,
        commandOverride: String?
    ) -> Plan {
        guard assistant.rushAgent != nil else {
            return Plan(visible: false, disabledReason: nil, machineDefault: .tmux, choice: .tmux)
        }
        let customCommand = commandOverride.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        switch target {
        case .tmuxOnly(let reason):
            return Plan(visible: true, disabledReason: reason, machineDefault: .tmux, choice: .tmux)
        case .here(let machineDefault, let rushInstalled):
            let choice = RushLaunchPlanner.choose(
                assistant: assistant, runtime: override ?? machineDefault, remote: false,
                commandOverride: commandOverride, rushInstalled: rushInstalled)
            return Plan(visible: true,
                        disabledReason: customCommand ? RushLaunchPlanner.Fallback.commandOverride.reason : nil,
                        machineDefault: machineDefault, choice: choice)
        case .sshMachine(let machineDefault, let wrapsCLI):
            var choice = RushLaunchPlanner.choose(
                assistant: assistant, runtime: override ?? machineDefault, remote: false,
                commandOverride: commandOverride, rushInstalled: true)
            if choice == .rush, wrapsCLI { choice = .fallback(.wrappedCLI) }
            return Plan(visible: true,
                        disabledReason: customCommand ? RushLaunchPlanner.Fallback.commandOverride.reason : nil,
                        machineDefault: machineDefault, choice: choice)
        case .peerMaster(let machineDefault):
            if customCommand {
                return Plan(visible: true, disabledReason: RushLaunchPlanner.Fallback.commandOverride.reason,
                            machineDefault: machineDefault, choice: .fallback(.commandOverride))
            }
            guard let runtime = override ?? machineDefault else {
                return Plan(visible: true, disabledReason: nil, machineDefault: nil, choice: nil)
            }
            return Plan(visible: true, disabledReason: nil, machineDefault: machineDefault,
                        choice: runtime == .rush ? .rush : .tmux)
        }
    }

    /// The `rush session start` line a card launch runs, from the same
    /// builders as the launch (`RushLaunchPlanner.request`,
    /// `RushCliAdapter.startArguments`). The prompt goes on stdin and the
    /// card's own environment and meta are left out.
    public static func rushCommandPreview(
        assistant: CodingAssistant,
        cwd: String,
        skipPermissions: Bool,
        model: String?,
        binary: String?
    ) -> String {
        var request = RushLaunchPlanner.request(
            cardId: "", cwd: cwd, sessionId: "<new-session-id>", resume: false, name: nil,
            prompt: nil, imagePaths: [], extraEnv: [:], skipPermissions: skipPermissions,
            model: model, binary: binary, assistant: assistant)
        request.env = [:]
        request.meta = [:]
        var args = RushCliAdapter.startArguments(request, promptFile: "-", rush: true)
        if args.last == "--json" { args.removeLast() }
        var lines = ["rush " + args.prefix(2).joined(separator: " ")]
        var i = 2
        while i < args.count {
            var line = args[i]
            if i + 1 < args.count, !args[i + 1].hasPrefix("--") {
                line += " " + quoted(args[i + 1])
                i += 1
            }
            lines.append(line)
            i += 1
        }
        // Flag pairs on one line each, like the tmux preview.
        return lines.joined(separator: " \\\n  ")
    }

    private static func quoted(_ value: String) -> String {
        let plain = value.allSatisfy { $0.isLetter || $0.isNumber || "-_./~<>:=@+".contains($0) }
        return plain ? value : RushCliAdapter.shellQuote(value)
    }
}
