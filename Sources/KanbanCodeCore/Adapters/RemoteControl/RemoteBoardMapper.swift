import Foundation
import KanbanCodeRemoteKit

/// Turns the app's cards into the wire cards of the remote control API.
public enum RemoteBoardMapper {

    public static func board(
        cards: [KanbanCodeCard],
        projects: [Project],
        liveSessions: Set<String>,
        rushQueues: [String: [String]] = [:],
        machine: MachineIdentity? = nil,
        machineNames: [String: String] = [:],
        conversations: [String: [RemoteConversation]] = [:],
        settings: Settings? = nil,
        defaultAssistant: CodingAssistant? = nil,
        generatedAt: Date = Date()
    ) -> RemoteBoard {
        RemoteBoard(
            cards: cards.map {
                card($0, liveSessions: liveSessions, rushQueues: rushQueues, machine: machine, machineNames: machineNames,
                     conversations: conversations[$0.id] ?? [])
            }.sorted(by: order),
            projects: projects.map { RemoteProject(path: $0.path, name: $0.name) },
            generatedAt: generatedAt,
            machine: machine.map { Self.machine($0, settings: settings, defaultAssistant: defaultAssistant) }
        )
    }

    /// The serving master with what a new task there runs with when it
    /// picks nothing: its enabled assistants, its default one and each
    /// rush-capable assistant's runtime. Without settings it is the bare
    /// identity.
    public static func machine(_ identity: MachineIdentity, settings: Settings?,
                               defaultAssistant: CodingAssistant?) -> RemoteMachine {
        guard let settings else { return RemoteMachine(id: identity.id, name: identity.name) }
        var runtimes: [String: String] = [:]
        for assistant in CodingAssistant.allCases where assistant.rushAgent != nil {
            runtimes[assistant.rawValue] = settings.runtime(for: assistant).displayName
        }
        return RemoteMachine(
            id: identity.id,
            name: identity.name,
            assistants: settings.enabledAssistants.map(\.rawValue),
            defaultAssistant: defaultAssistant?.rawValue,
            assistantRuntimes: runtimes
        )
    }

    /// Newest activity first, so clients that show a flat list need no sort.
    static func order(_ a: RemoteCard, _ b: RemoteCard) -> Bool {
        let da = a.lastActivity ?? a.updatedAt
        let db = b.lastActivity ?? b.updatedAt
        if da != db { return da > db }
        return a.id < b.id
    }

    /// `rushQueues` holds the queues of live rush hosts by session name:
    /// a rush card lists its host's queue ahead of any prompt the app
    /// itself holds for it.
    ///
    /// `machine` is the serving master: a card with no `ownerMachine` is
    /// its own. `machineNames` names the other masters by id.
    public static func card(_ card: KanbanCodeCard, liveSessions: Set<String>,
                            rushQueues: [String: [String]] = [:],
                            machine: MachineIdentity? = nil,
                            machineNames: [String: String] = [:],
                            conversations: [RemoteConversation] = []) -> RemoteCard {
        let link = card.link
        let hostQueue = link.tmuxLink.flatMap { rushQueues[$0.sessionName] } ?? []
        let queued = hostQueue.enumerated().map { RemoteQueuedPrompt(id: rushPromptId(index: $0.offset, text: $0.element), text: $0.element) }
            + (link.queuedPrompts ?? []).map {
                RemoteQueuedPrompt(id: $0.id, text: $0.body, imageCount: $0.imagePaths?.count ?? 0)
            }
        let owner = link.ownerMachine ?? machine?.id
        return RemoteCard(
            id: link.id,
            title: card.displayTitle,
            column: RemoteColumn(rawValue: link.column.rawValue) ?? .backlog,
            projectPath: link.projectPath ?? card.session?.projectPath,
            projectName: card.projectName,
            branch: link.worktreeLink?.branch ?? link.discoveredBranches?.first,
            worktreePath: link.worktreeLink?.path,
            assistant: link.effectiveAssistant.rawValue,
            runtime: runtime(of: link),
            isLive: card.owner.map { $0.online && ownerReportsLive(link) } ?? isLive(link, liveSessions: liveSessions),
            isBusy: card.activityState == .activelyWorking || link.isLaunching == true,
            sessionId: link.sessionLink?.sessionId,
            terminals: terminals(of: link),
            prs: link.prLinks.map(pr),
            queuedPromptCount: queued.count,
            queuedPrompts: queued,
            parentCardId: link.parentCardId,
            archived: link.manuallyArchived,
            pinned: link.isPinned,
            pinnedSortOrder: link.isPinned ? link.pinnedSortOrder : nil,
            pinnedAt: link.pinnedAt,
            lastActivity: link.lastActivity,
            updatedAt: link.updatedAt,
            machineId: owner,
            machineName: owner.flatMap { $0 == machine?.id ? machine?.name : machineNames[$0] },
            sessionStatus: card.sessionStatus.remote(for: link),
            conversations: conversations.filter { !$0.archived },
            archivedConversationCount: conversations.count { $0.archived },
            usageLimit: card.activeUsageLimit(),
            origin: link.effectiveOrigin,
            lazeAgent: card.lazeAgent
        )
    }

    /// The id of a message queued in a rush host: its place and a hash of
    /// its text, so it can be found again after the queue moved. The ids
    /// start with "agtop-", the name rush had before it was renamed, since
    /// masters and phones on older builds look for that prefix; "rush-" is
    /// read as well.
    public static func rushPromptId(index: Int, text: String) -> String {
        "agtop-\(index)-\(String(fnv1a(text), radix: 16))"
    }

    /// Whether `id` names a message queued in a rush host.
    public static func isRushPromptId(_ id: String) -> Bool {
        id.hasPrefix("agtop-") || id.hasPrefix("rush-")
    }

    /// The place in `queue` of the message `id` names, preferring the place
    /// it had; nil when it is no longer queued or `id` is not a rush one.
    public static func rushQueueIndex(of id: String, in queue: [String]) -> Int? {
        let parts = id.split(separator: "-")
        guard parts.count == 3, parts[0] == "agtop" || parts[0] == "rush", let index = Int(parts[1]) else { return nil }
        let hash = String(parts[2])
        let matches = { (i: Int) in String(fnv1a(queue[i]), radix: 16) == hash }
        if queue.indices.contains(index), matches(index) { return index }
        return queue.indices.first(where: matches)
    }

    static func fnv1a(_ text: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in text.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return hash
    }

    /// Where the card's main session runs.
    public static func runtime(of link: Link) -> RemoteRuntime {
        guard let tmux = link.tmuxLink, tmux.isShellOnly != true else {
            return link.remote != nil ? .machine : .none
        }
        if RushSessionName.isRush(tmux.sessionName) { return .rush }
        if link.remote != nil { return .machine }
        return .tmux
    }

    /// The assistant session of the card is running (tmux, rush or a machine).
    public static func isLive(_ link: Link, liveSessions: Set<String>) -> Bool {
        guard let tmux = link.tmuxLink, tmux.isShellOnly != true, tmux.isPrimaryDead != true else { return false }
        return liveSessions.contains(tmux.sessionName)
    }

    /// Whether the session of a card another master runs is live. Its tmux
    /// or rush session is on the owner, never among this master's, so the
    /// owner's word decides: the board marks the primary dead when the owner
    /// reports it stopped (`BoardStore.rebuildCards`).
    public static func ownerReportsLive(_ link: Link) -> Bool {
        guard let tmux = link.tmuxLink, tmux.isShellOnly != true else { return false }
        return tmux.isPrimaryDead != true
    }

    /// The session prompts go to, when it is live.
    public static func liveAssistantSession(_ link: Link, liveSessions: Set<String>) -> String? {
        isLive(link, liveSessions: liveSessions) ? link.tmuxLink?.sessionName : nil
    }

    public static func terminals(of link: Link) -> [RemoteTerminal] {
        guard let tmux = link.tmuxLink else { return [] }
        var out: [RemoteTerminal] = []
        if tmux.isPrimaryDead != true {
            let label = tmux.tabNames?[tmux.sessionName]
                ?? (tmux.isShellOnly == true ? "Shell" : link.effectiveAssistant.displayName)
            out.append(RemoteTerminal(sessionName: tmux.sessionName, label: label, isPrimary: true))
        }
        for (i, name) in (tmux.extraSessions ?? []).enumerated() {
            let label = tmux.tabNames?[name] ?? "Shell \(i + 1)"
            out.append(RemoteTerminal(sessionName: name, label: label, isPrimary: false))
        }
        return out
    }

    static func pr(_ pr: PRLink) -> RemotePR {
        let status: String?
        switch pr.status {
        case .merged: status = "merged"
        case .closed: status = "closed"
        case nil: status = nil
        default: status = "open"
        }
        return RemotePR(number: pr.number, url: pr.url, title: pr.title, status: status)
    }

    /// A project by path, then by name (case-insensitive, also the folder name).
    public static func resolveProject(_ reference: String, in projects: [Project]) -> Project? {
        let trimmed = reference.trimmingCharacters(in: .whitespaces)
        let expanded = (trimmed as NSString).expandingTildeInPath
        let normalized = expanded.hasSuffix("/") && expanded.count > 1 ? String(expanded.dropLast()) : expanded
        if let byPath = projects.first(where: { $0.path == normalized }) { return byPath }
        let key = trimmed.lowercased()
        return projects.first { $0.name.lowercased() == key }
            ?? projects.first { ($0.path as NSString).lastPathComponent.lowercased() == key }
    }
}

extension AppState {
    /// This master, once its identity is loaded.
    public var localMachineIdentity: MachineIdentity? {
        localMachineId.isEmpty ? nil : MachineIdentity(id: localMachineId, name: localMachineName, alwaysOn: localMachineAlwaysOn ? true : nil)
    }

    /// The machines a remote task can name: this master first, then the
    /// machines of `machineChoices`.
    public var remoteMachines: [RemoteMachineEntry] {
        var out: [RemoteMachineEntry] = []
        if let local = localMachineIdentity {
            out.append(RemoteMachineEntry(id: local.id, name: local.name, kind: .this, online: true, alwaysOn: local.alwaysOn))
        }
        for choice in machineChoices {
            if let master = choice.master {
                out.append(RemoteMachineEntry(id: master.id, name: choice.name, kind: .master,
                                              online: choice.masterOnline, alwaysOn: master.alwaysOn))
            } else {
                out.append(RemoteMachineEntry(name: choice.name, kind: .ssh))
            }
        }
        return out
    }

    /// Names of the peer masters seen so far, by machine id: what they
    /// report now, else the last name they reported.
    public var peerMachineNames: [String: String] {
        var out = knownMachineNames
        for status in peerStatuses.values {
            if let machine = status.machine { out[machine.id] = machine.name }
        }
        return out
    }
}
