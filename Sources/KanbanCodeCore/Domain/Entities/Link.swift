import Foundation
import KanbanCodeRemoteKit

// MARK: - Typed Link Sub-Structs

/// Link to a Claude Code session.
public struct SessionLink: Codable, Sendable, Equatable {
    public var sessionId: String
    public var sessionPath: String?
    public var sessionNumber: Int?

    public init(sessionId: String, sessionPath: String? = nil, sessionNumber: Int? = nil) {
        self.sessionId = sessionId
        self.sessionPath = sessionPath
        self.sessionNumber = sessionNumber
    }
}

/// Link to a tmux terminal session.
public struct TmuxLink: Codable, Sendable, Equatable {
    public var sessionName: String          // Primary tmux session
    public var extraSessions: [String]?     // User-created shell terminals
    public var tabNames: [String: String]?  // Custom display names for terminal tabs (sessionName → label)
    public var isShellOnly: Bool?           // true if primary session is a plain shell (not Claude)
    public var isPrimaryDead: Bool?         // true when primary killed but extras survive

    /// All session names (primary + extras).
    public var allSessionNames: [String] {
        var result = [sessionName]
        if let extra = extraSessions { result.append(contentsOf: extra) }
        return result
    }

    /// Total count of terminals.
    public var terminalCount: Int { allSessionNames.count }

    public init(sessionName: String, extraSessions: [String]? = nil, isShellOnly: Bool = false, isPrimaryDead: Bool = false) {
        self.sessionName = sessionName
        self.extraSessions = extraSessions
        self.isShellOnly = isShellOnly ? true : nil // nil when false for compact JSON
        self.isPrimaryDead = isPrimaryDead ? true : nil // nil when false for compact JSON
    }
}

/// Link to a git worktree.
public struct WorktreeLink: Codable, Sendable, Equatable {
    public var path: String
    public var branch: String?

    public init(path: String, branch: String? = nil) {
        self.path = path
        self.branch = branch
    }
}

/// Link to a GitHub pull request.
public struct PRLink: Codable, Sendable, Equatable {
    public var number: Int
    public var url: String?
    public var status: PRStatus?
    public var unresolvedThreads: Int?
    public var title: String?
    public var body: String?
    public var approvalCount: Int?
    public var checkRuns: [CheckRun]?
    public var firstUnresolvedThreadURL: String?
    public var mergeStateStatus: String?

    public init(
        number: Int,
        url: String? = nil,
        status: PRStatus? = nil,
        unresolvedThreads: Int? = nil,
        title: String? = nil,
        body: String? = nil,
        approvalCount: Int? = nil,
        checkRuns: [CheckRun]? = nil,
        firstUnresolvedThreadURL: String? = nil,
        mergeStateStatus: String? = nil
    ) {
        self.number = number
        self.url = url
        self.status = status
        self.unresolvedThreads = unresolvedThreads
        self.title = title
        self.body = body
        self.approvalCount = approvalCount
        self.checkRuns = checkRuns
        self.firstUnresolvedThreadURL = firstUnresolvedThreadURL
        self.mergeStateStatus = mergeStateStatus
    }

    /// The repository this pull request lives in, as "host/owner/name".
    ///
    /// A card carries pull requests from more than one repository: work in
    /// one project often ships a change to a sibling repository too. The
    /// card's own project says nothing about where such a pull request
    /// lives, and only the URL does, so a status refresh has to read it
    /// from here. nil when the card has no URL yet, which leaves the
    /// card's own repository as the only guess available.
    public var repoKey: String? {
        guard let url, let parsed = URL(string: url), let host = parsed.host else { return nil }
        // https://<host>/<owner>/<name>/pull/<number>
        let parts = parsed.path.split(separator: "/").map(String.init)
        guard parts.count >= 4, parts[2] == "pull", !parts[0].isEmpty, !parts[1].isEmpty else {
            return nil
        }
        return "\(host)/\(parts[0])/\(parts[1])"
    }
}

/// Link to a GitHub issue.
public struct IssueLink: Codable, Sendable, Equatable {
    public var number: Int
    public var url: String?
    public var body: String?
    public var title: String?

    public init(number: Int, url: String? = nil, body: String? = nil, title: String? = nil) {
        self.number = number
        self.url = url
        self.body = body
        self.title = title
    }
}

/// A browser tab's persisted state (URL + title). Live WKWebView instances
/// are held separately in BrowserTabCache on the UI side.
public struct BrowserTabInfo: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var url: String
    public var title: String?

    public init(id: String = "browser-\(UUID().uuidString)", url: String, title: String? = nil) {
        self.id = id
        self.url = url
        self.title = title
    }
}

/// A prompt queued to be sent to a Claude session.
public struct QueuedPrompt: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var body: String
    public var sendAutomatically: Bool
    public var imagePaths: [String]?
    /// Set only for prompts created by the self-compact guard. Manual/user
    /// queued prompts keep this nil so stale compact nudges can be removed
    /// without touching unrelated queue items.
    public var selfCompactThresholdTokens: Int?
    /// When the human wrote this prompt himself in a chat composer. Nil for
    /// a prompt an agent, a channel or the app queued.
    public var humanWrittenAt: Date?
    /// The card's conversation the prompt belongs to (docs/conversations.md).
    /// `body` is the text as written; the header goes on when it is sent.
    public var conversation: String?

    public init(
        id: String = KSUID.generate(prefix: "prompt"),
        body: String,
        sendAutomatically: Bool = true,
        imagePaths: [String]? = nil,
        selfCompactThresholdTokens: Int? = nil,
        humanWrittenAt: Date? = nil,
        conversation: String? = nil
    ) {
        self.id = id
        self.body = body
        self.sendAutomatically = sendAutomatically
        self.imagePaths = imagePaths
        self.selfCompactThresholdTokens = selfCompactThresholdTokens
        self.humanWrittenAt = humanWrittenAt
        self.conversation = conversation
    }

    /// Whether the human wrote it himself.
    public var isHuman: Bool { humanWrittenAt != nil }
}

// MARK: - Card Label

/// The primary label shown on a card, derived from which links are present.
public enum CardLabel: String, Sendable {
    case session = "SESSION"
    case worktree = "WORKTREE"
    case issue = "ISSUE"
    case pr = "PR"
    case task = "TASK"
}

// MARK: - Link (Card Entity)

/// The coordination record — a card on the board with independently optional typed links.
/// Stored in ~/.kanban-code/links.json.
public struct Link: Identifiable, Codable, Sendable, Equatable {
    public let id: String

    // Card-level properties
    public var name: String?
    public var projectPath: String?
    public var column: KanbanCodeColumn
    public var createdAt: Date
    public var updatedAt: Date
    public var lastActivity: Date?
    public var lastOpenedAt: Date?
    public var manualOverrides: ManualOverrides
    public var manuallyArchived: Bool
    public var source: LinkSource
    /// Who created the card, recorded when it was created. nil on cards
    /// from before it was recorded: `effectiveOrigin` infers it.
    public var origin: CardOrigin?
    public var promptBody: String?
    public var promptImagePaths: [String]?

    /// The owning card when this card is a first-class subagent.
    public var parentCardId: String?

    /// Optional assistant model selected specifically for this card.
    public var modelOverride: String?

    /// Optional first self-compact nudge threshold selected for this card.
    /// When set, it replaces the global rules and forces `/compact` 200k later.
    public var selfCompactContextThresholdTokens: Int?

    // Typed links — each independently optional
    public var sessionLink: SessionLink?
    public var tmuxLink: TmuxLink?
    public var worktreeLink: WorktreeLink?
    public var prLinks: [PRLink]
    public var issueLink: IssueLink?
    public var queuedPrompts: [QueuedPrompt]?
    public var browserTabs: [BrowserTabInfo]?

    /// Branches discovered by scanning the conversation for `git push` commands.
    /// nil = not yet scanned; empty = scanned but no branches found.
    public var discoveredBranches: [String]?

    /// Repo paths for discovered branches that differ from the card's projectPath.
    /// Key = branch name, value = git repo root path.
    public var discoveredRepos: [String: String]?

    /// Whether this card's project is configured for remote execution.
    public var isRemote: Bool

    /// The remote machine that hosts this card's tmux session. Set when the
    /// card runs on a boxd machine, kept while the session is stopped so a
    /// resume can go back to the same machine.
    public var remote: RemoteLink?

    /// Manual sort order within a column. Cards with sortOrder are sorted by it
    /// (lower first); cards without fall back to time-based sort.
    public var sortOrder: Int?

    /// When set, show this card in the pinned section while preserving its real column.
    /// The timestamp provides a stable newest-pinned-first display order.
    public var pinnedAt: Date?

    /// Manual display order within the pinned section. Kept separate from
    /// `sortOrder` so rearranging a pin never changes its real lane position.
    public var pinnedSortOrder: Int?

    public var isPinned: Bool { pinnedAt != nil }

    /// Which coding assistant this card uses. nil defaults to .claude for backward compat.
    public var assistant: CodingAssistant?

    /// The effective assistant (never nil).
    public var effectiveAssistant: CodingAssistant { assistant ?? .claude }

    /// ID of the `APIService` to use when launching/resuming this card.
    /// nil means use the global default for the card's assistant (or no service).
    public var apiServiceId: String?

    /// Where this card's sessions run (tmux or rush), picked for the card in
    /// the New Task dialog. nil means the setting of the machine that runs
    /// it (`Settings.runtime(for:)`).
    public var runtime: SessionRuntime?

    /// Launch lock — true while an async launch/resume is in progress.
    /// Prevents background reconciliation from overriding card state mid-launch.
    public var isLaunching: Bool?

    /// When the last launch or resume of this card started.
    ///
    /// A card waiting for its session accepts one by project path, and the
    /// session a launch starts is always written after the launch. Without
    /// this stamp any old session of the same project could take the place,
    /// which left the card on a session the user never opened.
    public var launchedAt: Date?

    /// The moment a session must be at or after to belong to this card's
    /// launch. Cards launched before this field existed fall back to
    /// `updatedAt`, which a launch also stamps.
    public var launchAnchor: Date { launchedAt ?? updatedAt }

    /// Whether this card's session came from a headless run (`claude -p`, an
    /// SDK script) that nothing on the board asked for. nil when the session
    /// is interactive or has not been judged; false once the user took the
    /// card onto the board, which keeps it there for good.
    public var headless: Bool?

    // MARK: Peer sync

    /// The machine id of the master that runs this card's heavy state
    /// (session, worktree, terminals). nil means this machine, which is what
    /// every card written before peer sync reads as.
    public var ownerMachine: String?

    /// Version of the shared fields (name, column, order, pin, archive,
    /// prompt...). Stamped on every local change of one of them; the higher
    /// stamp wins a merge.
    public var rev: SyncStamp?

    /// Version of the owner-only fields (session, terminals, worktree,
    /// launch state, queued prompts, machine). Only the owner stamps it.
    public var ownerRev: SyncStamp?

    /// Version of each shared field, keyed by property name. A merge takes
    /// every shared field from the version with the newer stamp for that
    /// field, so edits of different fields on two masters both survive.
    /// Missing (cards written before per-field stamps) means every shared
    /// field is at `rev`.
    public var fieldRevs: [String: SyncStamp]?

    /// Set while the owner hands the card to `ownerMachine`: the release is
    /// written, the adopting machine has not taken it yet.
    public var migrating: Bool?

    /// Set on a tombstone: the card was deleted at this moment. Tombstones
    /// travel between peers so a deletion wins over older edits, and are
    /// pruned after `LinkSync.tombstoneLifetime`.
    public var deletedAt: Date?

    public var isTombstone: Bool { deletedAt != nil }

    /// Who created the card: the recorded origin, else an agent for a card
    /// under a parent card (a subagent), else the human.
    public var effectiveOrigin: CardOrigin {
        if let origin { return origin }
        return parentCardId != nil ? .agent : .human
    }

    /// An agent created the card, so the board can hide it on request.
    public var isAgentCreated: Bool { effectiveOrigin == .agent }

    /// Evidence that the card is more than a discovered transcript: someone
    /// created, launched, named, pinned or placed it, or it carries work
    /// (a worktree, a pull request, an issue, a parent card).
    public var isClaimed: Bool {
        source != .discovered
            || name != nil
            || manualOverrides.name
            || (manualOverrides.column && column != .allSessions)
            || tmuxLink != nil
            || launchedAt != nil
            || parentCardId != nil
            || isPinned
            || remote != nil
            || worktreeLink != nil
            || issueLink != nil
            || !prLinks.isEmpty
    }

    /// A card that exists only because discovery found its transcript or
    /// worktree: nobody created, launched, resumed, named, pinned, moved or
    /// prompted it, and no pull request, issue or parent card ties it to
    /// work. A worktree alone does not count, since discovery attached it.
    public var isDiscoveryOnly: Bool {
        source == .discovered
            && !isTombstone
            && name == nil
            && !manualOverrides.name
            && !(manualOverrides.column && column != .allSessions)
            && tmuxLink == nil
            && launchedAt == nil
            && parentCardId == nil
            && !isPinned
            && remote == nil
            && issueLink == nil
            && prLinks.isEmpty
            && promptBody == nil
            && (queuedPrompts ?? []).isEmpty
    }

    /// A headless session nobody claimed: it lives in All Sessions only.
    public var isUnclaimedHeadless: Bool {
        headless == true && !isClaimed
    }

    // MARK: - Display

    /// Best display title from link data alone: name → promptBody → branch → PR title → session ID.
    public var displayTitle: String {
        if let name, !name.isEmpty { return name }
        if let promptBody {
            let prompt = InjectedPromptText.strip(promptBody)
            if !prompt.isEmpty { return String(prompt.prefix(100)) }
        }
        if let branch = worktreeLink?.branch, !branch.isEmpty { return branch }
        if let prTitle = prLink?.title, !prTitle.isEmpty { return prTitle }
        if let sid = sessionLink?.sessionId { return sid }
        return id
    }

    // MARK: - Multi-PR computed properties

    /// Primary PR (first in array, or nil). Backward-compat shorthand.
    public var prLink: PRLink? { prLinks.first }
    /// The single open PR eligible for merge, or nil if 0 or 2+ open PRs exist.
    public var mergeablePR: PRLink? {
        let open = prLinks.filter { $0.status != .merged && $0.status != .closed }
        return open.count == 1 ? open.first : nil
    }
    /// Worst PR status across all PRs (highest urgency).
    public var worstPRStatus: PRStatus? { prLinks.compactMap(\.status).min() }
    /// True if ALL PRs are merged or closed.
    public var allPRsDone: Bool { !prLinks.isEmpty && prLinks.allSatisfy { $0.status == .merged || $0.status == .closed } }

    // MARK: - Backward-compat computed properties

    /// Claude session UUID. Use `sessionLink?.sessionId` for new code.
    public var sessionId: String? { sessionLink?.sessionId }
    /// Path to .jsonl transcript. Use `sessionLink?.sessionPath` for new code.
    public var sessionPath: String? { sessionLink?.sessionPath }
    /// Tmux session name. Use `tmuxLink?.sessionName` for new code.
    public var tmuxSession: String? { tmuxLink?.sessionName }
    /// Worktree directory path. Use `worktreeLink?.path` for new code.
    public var worktreePath: String? { worktreeLink?.path }
    /// Git branch name. Use `worktreeLink?.branch` for new code.
    public var worktreeBranch: String? { worktreeLink?.branch }
    /// GitHub issue number. Use `issueLink?.number` for new code.
    public var githubIssue: Int? { issueLink?.number }
    /// GitHub PR number. Use `prLinks.first?.number` for new code.
    public var githubPR: Int? { prLinks.first?.number }
    /// Session display number. Use `sessionLink?.sessionNumber` for new code.
    public var sessionNumber: Int? { sessionLink?.sessionNumber }
    /// Issue body or manual prompt. Use `issueLink?.body ?? promptBody` for new code.
    public var issueBody: String? { issueLink?.body ?? promptBody }

    /// The primary label for this card based on which links are present.
    public var cardLabel: CardLabel {
        if sessionLink != nil { return .session }
        if worktreeLink != nil { return .worktree }
        if issueLink != nil { return .issue }
        if !prLinks.isEmpty { return .pr }
        return .task
    }

    // MARK: - Merge Validation

    /// Check if two cards can be merged. Returns nil if allowed, or an error message if not.
    public static func mergeBlocked(source: Link, target: Link) -> String? {
        if source.id == target.id { return "Cannot merge a card with itself" }
        if source.sessionLink != nil && target.sessionLink != nil {
            return "Cannot merge: both cards have sessions"
        }
        if source.tmuxLink != nil && target.tmuxLink != nil {
            return "Cannot merge: both cards have terminals"
        }
        if source.issueLink != nil && target.issueLink != nil
            && source.issueLink != target.issueLink {
            return "Cannot merge: both cards have different issues"
        }
        if source.worktreeLink != nil && target.worktreeLink != nil
            && source.worktreeLink != target.worktreeLink {
            return "Cannot merge: both cards have different worktrees"
        }
        return nil
    }

    // MARK: - Init

    public init(
        id: String = KSUID.generate(prefix: "card"),
        name: String? = nil,
        projectPath: String? = nil,
        column: KanbanCodeColumn = .allSessions,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        lastActivity: Date? = nil,
        lastOpenedAt: Date? = nil,
        manualOverrides: ManualOverrides = ManualOverrides(),
        manuallyArchived: Bool = false,
        source: LinkSource = .discovered,
        origin: CardOrigin? = nil,
        promptBody: String? = nil,
        promptImagePaths: [String]? = nil,
        parentCardId: String? = nil,
        modelOverride: String? = nil,
        selfCompactContextThresholdTokens: Int? = nil,
        sessionLink: SessionLink? = nil,
        tmuxLink: TmuxLink? = nil,
        worktreeLink: WorktreeLink? = nil,
        prLinks: [PRLink] = [],
        issueLink: IssueLink? = nil,
        queuedPrompts: [QueuedPrompt]? = nil,
        browserTabs: [BrowserTabInfo]? = nil,
        assistant: CodingAssistant? = nil,
        isRemote: Bool = false,
        remote: RemoteLink? = nil,
        isLaunching: Bool? = nil,
        launchedAt: Date? = nil,
        sortOrder: Int? = nil,
        pinnedAt: Date? = nil,
        pinnedSortOrder: Int? = nil,
        discoveredBranches: [String]? = nil,
        discoveredRepos: [String: String]? = nil,
        headless: Bool? = nil,
        ownerMachine: String? = nil,
        rev: SyncStamp? = nil,
        ownerRev: SyncStamp? = nil,
        fieldRevs: [String: SyncStamp]? = nil,
        migrating: Bool? = nil,
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.projectPath = projectPath
        self.column = column
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastActivity = lastActivity
        self.lastOpenedAt = lastOpenedAt
        self.manualOverrides = manualOverrides
        self.manuallyArchived = manuallyArchived
        self.source = source
        self.origin = origin
        self.promptBody = promptBody
        self.promptImagePaths = promptImagePaths
        self.parentCardId = parentCardId
        self.modelOverride = modelOverride
        self.selfCompactContextThresholdTokens = selfCompactContextThresholdTokens
        self.sessionLink = sessionLink
        self.tmuxLink = tmuxLink
        self.worktreeLink = worktreeLink
        self.prLinks = prLinks
        self.issueLink = issueLink
        self.queuedPrompts = queuedPrompts
        self.browserTabs = browserTabs
        self.assistant = assistant
        self.isRemote = isRemote
        self.remote = remote
        self.isLaunching = isLaunching
        self.launchedAt = launchedAt
        self.sortOrder = sortOrder
        self.pinnedAt = pinnedAt
        self.pinnedSortOrder = pinnedSortOrder
        self.discoveredBranches = discoveredBranches
        self.discoveredRepos = discoveredRepos
        self.headless = headless
        self.ownerMachine = ownerMachine
        self.rev = rev
        self.ownerRev = ownerRev
        self.fieldRevs = fieldRevs
        self.migrating = migrating
        self.deletedAt = deletedAt
    }

    // MARK: - Backward-compatible Codable

    private enum CodingKeys: String, CodingKey {
        // Card-level
        case id, name, projectPath, column, createdAt, updatedAt, lastActivity, lastOpenedAt
        case manualOverrides, manuallyArchived, source, origin, promptBody, promptImagePaths, parentCardId, modelOverride
        case selfCompactContextThresholdTokens
        case isRemote, remote, isLaunching, launchedAt, sortOrder, pinnedAt, pinnedSortOrder
        case discoveredBranches, discoveredRepos, assistant, apiServiceId, runtime, headless
        case ownerMachine, rev, ownerRev, fieldRevs, migrating, deletedAt
        // Typed links (new nested format)
        case sessionLink, tmuxLink, worktreeLink, prLinks, issueLink, queuedPrompts, browserTabs
        // Old format keys (for reading legacy format)
        case prLink
        case sessionId, sessionPath, worktreePath, worktreeBranch
        case tmuxSession, githubIssue, githubPR, sessionNumber, issueBody
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)

        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        projectPath = try c.decodeIfPresent(String.self, forKey: .projectPath)
        column = try c.decodeIfPresent(KanbanCodeColumn.self, forKey: .column) ?? .allSessions
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .now
        lastActivity = try c.decodeIfPresent(Date.self, forKey: .lastActivity)
        lastOpenedAt = try c.decodeIfPresent(Date.self, forKey: .lastOpenedAt)
        manualOverrides = try c.decodeIfPresent(ManualOverrides.self, forKey: .manualOverrides) ?? ManualOverrides()
        manuallyArchived = try c.decodeIfPresent(Bool.self, forKey: .manuallyArchived) ?? false
        source = try c.decodeIfPresent(LinkSource.self, forKey: .source) ?? .discovered
        origin = try? c.decodeIfPresent(CardOrigin.self, forKey: .origin)
        promptBody = try c.decodeIfPresent(String.self, forKey: .promptBody)
        promptImagePaths = try c.decodeIfPresent([String].self, forKey: .promptImagePaths)
        parentCardId = try c.decodeIfPresent(String.self, forKey: .parentCardId)
        modelOverride = try c.decodeIfPresent(String.self, forKey: .modelOverride)
        selfCompactContextThresholdTokens = try c.decodeIfPresent(Int.self, forKey: .selfCompactContextThresholdTokens)
        isRemote = try c.decodeIfPresent(Bool.self, forKey: .isRemote) ?? false
        remote = try? c.decodeIfPresent(RemoteLink.self, forKey: .remote)
        isLaunching = try c.decodeIfPresent(Bool.self, forKey: .isLaunching)
        launchedAt = try c.decodeIfPresent(Date.self, forKey: .launchedAt)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder)
        pinnedAt = try c.decodeIfPresent(Date.self, forKey: .pinnedAt)
        pinnedSortOrder = try c.decodeIfPresent(Int.self, forKey: .pinnedSortOrder)
        discoveredBranches = try c.decodeIfPresent([String].self, forKey: .discoveredBranches)
        discoveredRepos = try c.decodeIfPresent([String: String].self, forKey: .discoveredRepos)
        assistant = try c.decodeIfPresent(CodingAssistant.self, forKey: .assistant)
        apiServiceId = try c.decodeIfPresent(String.self, forKey: .apiServiceId)
        runtime = (try? c.decodeIfPresent(String.self, forKey: .runtime)).flatMap { $0.flatMap(SessionRuntime.init(stored:)) }
        headless = try c.decodeIfPresent(Bool.self, forKey: .headless)
        ownerMachine = try? c.decodeIfPresent(String.self, forKey: .ownerMachine)
        rev = try? c.decodeIfPresent(SyncStamp.self, forKey: .rev)
        ownerRev = try? c.decodeIfPresent(SyncStamp.self, forKey: .ownerRev)
        fieldRevs = try? c.decodeIfPresent([String: SyncStamp].self, forKey: .fieldRevs)
        migrating = try? c.decodeIfPresent(Bool.self, forKey: .migrating)
        deletedAt = try? c.decodeIfPresent(Date.self, forKey: .deletedAt)

        // Session link: try nested first, fallback to flat
        if let sl = try c.decodeIfPresent(SessionLink.self, forKey: .sessionLink) {
            sessionLink = sl
        } else {
            let sid = try c.decodeIfPresent(String.self, forKey: .sessionId)
            let sp = try c.decodeIfPresent(String.self, forKey: .sessionPath)
            let sn = try c.decodeIfPresent(Int.self, forKey: .sessionNumber)
            sessionLink = sid.map { SessionLink(sessionId: $0, sessionPath: sp, sessionNumber: sn) }
        }

        // Tmux link
        if let tl = try c.decodeIfPresent(TmuxLink.self, forKey: .tmuxLink) {
            tmuxLink = tl
        } else if let ts = try c.decodeIfPresent(String.self, forKey: .tmuxSession) {
            tmuxLink = TmuxLink(sessionName: ts)
        } else {
            tmuxLink = nil
        }

        // Worktree link
        if let wl = try c.decodeIfPresent(WorktreeLink.self, forKey: .worktreeLink) {
            worktreeLink = wl
        } else {
            let wp = try c.decodeIfPresent(String.self, forKey: .worktreePath)
            let wb = try c.decodeIfPresent(String.self, forKey: .worktreeBranch)
            if let wp {
                worktreeLink = WorktreeLink(path: wp, branch: wb)
            } else if let wb {
                worktreeLink = WorktreeLink(path: "", branch: wb)
            } else {
                worktreeLink = nil
            }
        }

        // PR links: try array first, fallback to singular prLink, fallback to legacy githubPR
        if let pls = try c.decodeIfPresent([PRLink].self, forKey: .prLinks) {
            prLinks = pls
        } else if let pl = try c.decodeIfPresent(PRLink.self, forKey: .prLink) {
            prLinks = [pl]
        } else if let pn = try c.decodeIfPresent(Int.self, forKey: .githubPR) {
            prLinks = [PRLink(number: pn)]
        } else {
            prLinks = []
        }

        // Issue link
        if let il = try c.decodeIfPresent(IssueLink.self, forKey: .issueLink) {
            issueLink = il
        } else if let issueNum = try c.decodeIfPresent(Int.self, forKey: .githubIssue) {
            let body = try c.decodeIfPresent(String.self, forKey: .issueBody)
            issueLink = IssueLink(number: issueNum, body: body)
        } else {
            issueLink = nil
            // Migrate issueBody to promptBody for manual tasks
            if promptBody == nil {
                promptBody = try c.decodeIfPresent(String.self, forKey: .issueBody)
            }
        }

        queuedPrompts = try c.decodeIfPresent([QueuedPrompt].self, forKey: .queuedPrompts)
        browserTabs = try c.decodeIfPresent([BrowserTabInfo].self, forKey: .browserTabs)

        // A card whose session holds the prompt keeps a preview of it.
        let trimmed = PromptPreview.trimmedBody(of: self)
        if trimmed != promptBody {
            promptBody = trimmed
            (decoder.userInfo[PromptTrimReport.userInfoKey] as? PromptTrimReport)?.record()
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)

        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(projectPath, forKey: .projectPath)
        try c.encode(column, forKey: .column)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(lastActivity, forKey: .lastActivity)
        try c.encodeIfPresent(lastOpenedAt, forKey: .lastOpenedAt)
        try c.encode(manualOverrides, forKey: .manualOverrides)
        try c.encode(manuallyArchived, forKey: .manuallyArchived)
        try c.encode(source, forKey: .source)
        try c.encodeIfPresent(origin, forKey: .origin)
        try c.encodeIfPresent(promptBody, forKey: .promptBody)
        try c.encodeIfPresent(promptImagePaths, forKey: .promptImagePaths)
        try c.encodeIfPresent(parentCardId, forKey: .parentCardId)
        try c.encodeIfPresent(modelOverride, forKey: .modelOverride)
        try c.encodeIfPresent(selfCompactContextThresholdTokens, forKey: .selfCompactContextThresholdTokens)
        try c.encode(isRemote, forKey: .isRemote)
        try c.encodeIfPresent(remote, forKey: .remote)
        try c.encodeIfPresent(isLaunching, forKey: .isLaunching)
        try c.encodeIfPresent(launchedAt, forKey: .launchedAt)
        try c.encodeIfPresent(sortOrder, forKey: .sortOrder)
        try c.encodeIfPresent(pinnedAt, forKey: .pinnedAt)
        try c.encodeIfPresent(pinnedSortOrder, forKey: .pinnedSortOrder)
        try c.encodeIfPresent(discoveredBranches, forKey: .discoveredBranches)
        try c.encodeIfPresent(discoveredRepos, forKey: .discoveredRepos)
        try c.encodeIfPresent(assistant, forKey: .assistant)
        try c.encodeIfPresent(apiServiceId, forKey: .apiServiceId)
        try c.encodeIfPresent(runtime, forKey: .runtime)
        try c.encodeIfPresent(headless, forKey: .headless)
        try c.encodeIfPresent(ownerMachine, forKey: .ownerMachine)
        try c.encodeIfPresent(rev, forKey: .rev)
        try c.encodeIfPresent(ownerRev, forKey: .ownerRev)
        try c.encodeIfPresent(fieldRevs, forKey: .fieldRevs)
        try c.encodeIfPresent(migrating, forKey: .migrating)
        try c.encodeIfPresent(deletedAt, forKey: .deletedAt)

        // Always write new nested format
        try c.encodeIfPresent(sessionLink, forKey: .sessionLink)
        try c.encodeIfPresent(tmuxLink, forKey: .tmuxLink)
        try c.encodeIfPresent(worktreeLink, forKey: .worktreeLink)
        if !prLinks.isEmpty {
            try c.encode(prLinks, forKey: .prLinks)
        }
        try c.encodeIfPresent(issueLink, forKey: .issueLink)
        try c.encodeIfPresent(queuedPrompts, forKey: .queuedPrompts)
        try c.encodeIfPresent(browserTabs, forKey: .browserTabs)
    }
}

/// Tracks which fields have been manually set by the user.
public struct ManualOverrides: Codable, Sendable, Equatable {
    public var worktreePath: Bool
    public var tmuxSession: Bool
    public var name: Bool
    public var column: Bool
    public var prLink: Bool
    public var issueLink: Bool

    /// PR numbers the user explicitly dismissed. Prevents re-discovery of specific PRs
    /// while allowing other PRs to still be attached.
    public var dismissedPRs: [Int]?

    /// Byte offset into the session JSONL. Data before this point is ignored for branch discovery.
    /// Advances as incremental scanning processes new bytes.
    /// nil = no watermark (default). "Discover Branches" clears it.
    public var branchWatermark: Int?

    /// Whether auto-discovered branch data should be ignored for this card.
    /// True when branchWatermark is set or legacy worktreePath is true.
    public var isBranchDiscoveryBlocked: Bool {
        branchWatermark != nil || worktreePath
    }

    /// Whether a specific PR number has been dismissed by the user.
    public func isPRDismissed(_ number: Int) -> Bool {
        // Legacy: prLink == true means all PRs were dismissed (old format)
        if prLink { return true }
        return dismissedPRs?.contains(number) == true
    }

    public init(
        worktreePath: Bool = false,
        tmuxSession: Bool = false,
        name: Bool = false,
        column: Bool = false,
        prLink: Bool = false,
        issueLink: Bool = false,
        dismissedPRs: [Int]? = nil,
        branchWatermark: Int? = nil
    ) {
        self.worktreePath = worktreePath
        self.tmuxSession = tmuxSession
        self.name = name
        self.column = column
        self.prLink = prLink
        self.issueLink = issueLink
        self.dismissedPRs = dismissedPRs
        self.branchWatermark = branchWatermark
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        worktreePath = try c.decodeIfPresent(Bool.self, forKey: .worktreePath) ?? false
        tmuxSession = try c.decodeIfPresent(Bool.self, forKey: .tmuxSession) ?? false
        name = try c.decodeIfPresent(Bool.self, forKey: .name) ?? false
        column = try c.decodeIfPresent(Bool.self, forKey: .column) ?? false
        prLink = try c.decodeIfPresent(Bool.self, forKey: .prLink) ?? false
        issueLink = try c.decodeIfPresent(Bool.self, forKey: .issueLink) ?? false
        dismissedPRs = try c.decodeIfPresent([Int].self, forKey: .dismissedPRs)
        branchWatermark = try c.decodeIfPresent(Int.self, forKey: .branchWatermark)
    }
}

/// How a link was created.
public enum LinkSource: String, Codable, Sendable {
    case discovered // Found via session scanning
    case hook // Created via Claude hook event
    case githubIssue = "github_issue" // Created from a GitHub issue
    case manual // User-created task
}

/// Option in an AskUserQuestion prompt.
public struct AskQuestionOption: Sendable, Equatable {
    public let label: String
    public let description: String?

    public init(label: String, description: String? = nil) {
        self.label = label
        self.description = description
    }
}

/// A single question in an AskUserQuestion prompt.
public struct AskQuestion: Sendable, Equatable {
    public let header: String?
    public let question: String
    public let options: [AskQuestionOption]
    public let multiSelect: Bool

    public init(header: String? = nil, question: String, options: [AskQuestionOption] = [], multiSelect: Bool = false) {
        self.header = header
        self.question = question
        self.options = options
        self.multiSelect = multiSelect
    }
}

/// A single content block within a conversation turn.
public struct ContentBlock: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case text
        case toolUse(name: String, input: [String: String], id: String? = nil)
        case toolResult(toolName: String?, toolUseId: String? = nil)
        case thinking
        // Special tool types with rich rendering
        case planModeEnter
        case planModeExit(plan: String)
        case askUserQuestion(questions: [AskQuestion], id: String?)
        case agentCall(description: String, subagentType: String?, id: String?)
    }

    public let kind: Kind
    public let text: String
    public let rawInputJSON: Data?
    public let isBackground: Bool

    public init(kind: Kind, text: String, rawInputJSON: Data? = nil, isBackground: Bool = false) {
        self.kind = kind
        self.text = text
        self.rawInputJSON = rawInputJSON
        self.isBackground = isBackground
    }
}

/// A conversation turn for history display and checkpoint operations.
public struct ConversationTurn: Sendable, Equatable {
    public let index: Int
    public let lineNumber: Int
    /// Byte offset of the last transcript record merged into this turn. A
    /// turn drawn as one bubble is often several records (thinking, then the
    /// text); a checkpoint keeps the file through this record, not only
    /// through the first.
    public let endLineNumber: Int
    public let role: String // "user" or "assistant"
    public let textPreview: String
    public let timestamp: String?
    public let contentBlocks: [ContentBlock]
    public let imageCount: Int
    /// Model that produced this assistant turn (from the source transcript).
    /// Claude Code's interactive resume requires `message.model` on assistant
    /// lines, so migration writers persist this (or a fallback marker).
    public let modelName: String?
    /// A prompt waiting in Claude Code's queue (a `queue-operation` record),
    /// not yet a message of the conversation.
    public let isQueued: Bool

    public init(index: Int, lineNumber: Int, role: String, textPreview: String, timestamp: String? = nil, contentBlocks: [ContentBlock] = [], imageCount: Int = 0, modelName: String? = nil, endLineNumber: Int? = nil, isQueued: Bool = false) {
        self.index = index
        self.lineNumber = lineNumber
        self.endLineNumber = max(lineNumber, endLineNumber ?? lineNumber)
        self.role = role
        self.textPreview = textPreview
        self.timestamp = timestamp
        self.contentBlocks = contentBlocks
        self.imageCount = imageCount
        self.modelName = modelName
        self.isQueued = isQueued
    }
}

// MARK: - Remote machine

/// Why a boxd machine was paused. Shown on the card so the user knows
/// what to expect from a resume.
public enum RemotePausedReason: String, Codable, Sendable, Equatable {
    case sessionStopped
    /// The machine was stopped, not put in standby: the work on the card is
    /// over, so nothing of it has to stay in memory.
    case stopped
    case inactivity
    case appQuit
    case systemSleep
    case manual
}

/// The remote execution target of a card.
public struct RemoteLink: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable {
        case boxd
        case mutagen
    }

    public var mode: Mode
    /// The boxd machine name, for example `kanban-langwatch-3iet4jym`.
    public var machineName: String
    public var machineId: String?
    /// The repository checkout on the machine, for example `/home/boxd/langwatch`.
    public var remoteProjectPath: String?
    /// The working directory of the session on the machine (the worktree when
    /// the card has one, else the project path).
    public var remoteCwd: String?
    /// The home directory on the machine, `/home/boxd` on boxd.
    public var remoteHome: String?
    public var pausedReason: RemotePausedReason?
    public var pausedAt: Date?
    /// Last machine status reported by boxd (`running`, `standby`, ...).
    public var lastStatus: String?

    public init(
        mode: Mode = .boxd,
        machineName: String,
        machineId: String? = nil,
        remoteProjectPath: String? = nil,
        remoteCwd: String? = nil,
        remoteHome: String? = nil,
        pausedReason: RemotePausedReason? = nil,
        pausedAt: Date? = nil,
        lastStatus: String? = nil
    ) {
        self.mode = mode
        self.machineName = machineName
        self.machineId = machineId
        self.remoteProjectPath = remoteProjectPath
        self.remoteCwd = remoteCwd
        self.remoteHome = remoteHome
        self.pausedReason = pausedReason
        self.pausedAt = pausedAt
        self.lastStatus = lastStatus
    }

    private enum CodingKeys: String, CodingKey {
        case mode, machineName, machineId, remoteProjectPath, remoteCwd, remoteHome
        case pausedReason, pausedAt, lastStatus
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? .boxd
        machineName = try c.decode(String.self, forKey: .machineName)
        machineId = try? c.decodeIfPresent(String.self, forKey: .machineId)
        remoteProjectPath = try? c.decodeIfPresent(String.self, forKey: .remoteProjectPath)
        remoteCwd = try? c.decodeIfPresent(String.self, forKey: .remoteCwd)
        remoteHome = try? c.decodeIfPresent(String.self, forKey: .remoteHome)
        pausedReason = try? c.decodeIfPresent(RemotePausedReason.self, forKey: .pausedReason)
        pausedAt = try? c.decodeIfPresent(Date.self, forKey: .pausedAt)
        lastStatus = try? c.decodeIfPresent(String.self, forKey: .lastStatus)
    }
}
